// Steamworks tvOS compatibility for Unity IL2CPP games.
// This keeps Steam's desktop relaunch path away from tvOS and stores
// SteamRemoteStorage byte arrays in the app's Application Support directory.
// It does not fabricate Steam login, ownership, or subscription responses.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <libkern/OSCacheControl.h>
#import <sys/stat.h>
#import <unistd.h>
#import <limits.h>
#import <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

struct SteamCompatInterposeTuple { const void *replacement; const void *replacee; };

#define STEAM_COMPAT_JOIN2(a, b) a##b
#define STEAM_COMPAT_JOIN(a, b) STEAM_COMPAT_JOIN2(a, b)
#define STEAM_COMPAT_INTERPOSE(replacement, replacee) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static const struct SteamCompatInterposeTuple STEAM_COMPAT_JOIN(gSteamInterpose_, __COUNTER__) = { \
        (const void *)(uintptr_t)&replacement, (const void *)(uintptr_t)&replacee \
    }

extern bool SteamAPI_RestartAppIfNecessary(uint32_t appID) __attribute__((weak_import));
static bool SteamCompatDoNotRelaunch(uint32_t appID) { return false; }
STEAM_COMPAT_INTERPOSE(SteamCompatDoNotRelaunch, SteamAPI_RestartAppIfNecessary);

typedef void *(*SteamIl2CppDomainGet)(void);
typedef const void **(*SteamIl2CppDomainAssemblies)(void *, size_t *);
typedef void *(*SteamIl2CppAssemblyImage)(const void *);
typedef void *(*SteamIl2CppDomainAssemblyOpen)(void *, const char *);
typedef size_t (*SteamIl2CppImageClassCount)(const void *);
typedef void *(*SteamIl2CppImageClass)(const void *, size_t);
typedef const char *(*SteamIl2CppClassName)(void *);
typedef void *(*SteamIl2CppClassMethod)(void *, const char *, int);
typedef void *(*SteamIl2CppStringNew)(const char *);
typedef void *(*SteamIl2CppClassFromName)(const void *, const char *, const char *);
typedef void *(*SteamIl2CppCorlib)(void);
typedef uint32_t (*SteamIl2CppArrayHeaderSize)(void);
typedef uint32_t (*SteamIl2CppArrayByteLength)(void *);
typedef void *(*SteamIl2CppArrayNew)(void *, uintptr_t);
typedef int32_t (*SteamIl2CppStringLength)(void *);
typedef const unichar *(*SteamIl2CppStringChars)(void *);
typedef struct { void *methodPointer; } SteamIl2CppMethodPrefix;

static SteamIl2CppStringNew gSteamStringNew;
static SteamIl2CppStringLength gSteamManagedStringLength;
static SteamIl2CppStringChars gSteamManagedStringChars;
static SteamIl2CppArrayByteLength gSteamArrayByteLength;
static SteamIl2CppArrayNew gSteamArrayNew;
static void *gSteamByteClass;
static uint32_t gSteamArrayHeaderSize;
static NSString *gSteamStoreRoot;
static int (*gSteamIl2CppInit)(const char *);
static void *gSteamIl2CppHandle;
static void *(*gSteamOriginalDlsym)(void *, const char *);

static NSString *SteamResolveStoreRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *configured = NSBundle.mainBundle.infoDictionary[@"SHIMSteamSaveDirectory"];
        if ([configured isKindOfClass:NSString.class] && configured.isAbsolutePath &&
            ![configured isEqualToString:@"/"]) {
            root = configured;
        } else {
            NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(
                NSApplicationSupportDirectory, NSUserDomainMask, YES);
            NSString *base = paths.firstObject;
            NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"unknown-app";
            if (!base) base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
            root = [[base stringByAppendingPathComponent:@"ios2tvos"]
                    stringByAppendingPathComponent:[bundleID stringByAppendingPathComponent:@"SteamRemoteStorage"]];
        }

        NSError *error = nil;
        BOOL created = [NSFileManager.defaultManager createDirectoryAtPath:root
                                               withIntermediateDirectories:YES
                                                                attributes:@{NSFilePosixPermissions:@0700}
                                                                     error:&error];
        struct stat st;
        BOOL safe = created && lstat(root.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode) &&
                    access(root.fileSystemRepresentation, R_OK | W_OK | X_OK) == 0;
        NSLog(@"ios2tvos Steam storage root=%@ ready=%d error=%@", root, safe, error ?: @"");
        if (!safe) root = nil;
    });
    return root;
}

static BOOL SteamValidRelativeName(NSString *name, NSArray<NSString *> **partsOut) {
    if (!name.length || name.isAbsolutePath || [name containsString:@"\\"] ||
        [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > PATH_MAX) return NO;
    NSArray<NSString *> *parts = [name componentsSeparatedByString:@"/"];
    for (NSString *part in parts) {
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."] ||
            [part lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > NAME_MAX) return NO;
        for (NSUInteger i = 0; i < part.length; i++) {
            unichar c = [part characterAtIndex:i];
            if (c < 32 || c == 127) return NO;
        }
    }
    if (partsOut) *partsOut = parts;
    return YES;
}

static NSString *SteamPathForName(void *managedName, BOOL createParents) {
    if (!managedName || !gSteamStoreRoot) return nil;
    // The string APIs are initialized by SteamPrepareStorage before methods
    // are redirected. This also avoids depending on IL2CPP object layouts.
    if (!gSteamManagedStringLength || !gSteamManagedStringChars) return nil;
    int32_t length = gSteamManagedStringLength(managedName);
    if (length <= 0 || length > PATH_MAX) return nil;
    const unichar *characters = gSteamManagedStringChars(managedName);
    if (!characters) return nil;
    NSString *name = [[NSString alloc] initWithCharacters:characters length:(NSUInteger)length];
    NSArray<NSString *> *parts = nil;
    if (!SteamValidRelativeName(name, &parts)) return nil;

    NSString *current = gSteamStoreRoot;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        current = [current stringByAppendingPathComponent:parts[i]];
        struct stat st;
        if (lstat(current.fileSystemRepresentation, &st) != 0) {
            if (!createParents || errno != ENOENT) return nil;
            NSError *error = nil;
            if (![NSFileManager.defaultManager createDirectoryAtPath:current
                                         withIntermediateDirectories:NO
                                                          attributes:@{NSFilePosixPermissions:@0700}
                                                               error:&error] &&
                lstat(current.fileSystemRepresentation, &st) != 0) return nil;
            if (lstat(current.fileSystemRepresentation, &st) != 0) return nil;
        }
        if (!S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode)) return nil;
    }
    return [current stringByAppendingPathComponent:parts.lastObject];
}

static int32_t SteamLocalFileSize(NSString *path) {
    struct stat st;
    if (!path || lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_size < 0 || st.st_size > INT32_MAX) return -1;
    return (int32_t)st.st_size;
}

static uint8_t SteamRemoteFileExists(void *filename, const void *method) {
    @autoreleasepool { return SteamLocalFileSize(SteamPathForName(filename, NO)) >= 0; }
}

static int32_t SteamRemoteFileSize(void *filename, const void *method) {
    @autoreleasepool {
        int32_t size = SteamLocalFileSize(SteamPathForName(filename, NO));
        return size >= 0 ? size : 0;
    }
}

static uint8_t SteamRemoteFileWrite(void *filename, void *managedBytes, const void *method) {
    @autoreleasepool {
        NSString *path = SteamPathForName(filename, YES);
        if (!path || !managedBytes || !gSteamArrayByteLength) return 0;
        uint32_t length = gSteamArrayByteLength(managedBytes);
        if (length > INT32_MAX) return 0;
        NSData *bytes = [NSData dataWithBytes:(const uint8_t *)managedBytes + gSteamArrayHeaderSize
                                       length:length];
        @synchronized (gSteamStoreRoot) {
            struct stat st;
            if (lstat(path.fileSystemRepresentation, &st) == 0 && !S_ISREG(st.st_mode)) return 0;
            NSError *error = nil;
            BOOL ok = [bytes writeToFile:path options:NSDataWritingAtomic error:&error];
            NSLog(@"ios2tvos Steam save write %@ bytes=%u ok=%d error=%@",
                  path.lastPathComponent, length, ok, error ?: @"");
            return ok;
        }
    }
}

static uint8_t SteamRemoteFileWriteSized(void *filename, void *managedBytes, int32_t requested,
                                         const void *method) {
    @autoreleasepool {
        if (requested < 0 || !managedBytes || !gSteamArrayByteLength) return 0;
        uint32_t available = gSteamArrayByteLength(managedBytes);
        if ((uint32_t)requested > available) return 0;
        NSString *path = SteamPathForName(filename, YES);
        if (!path) return 0;
        NSData *bytes = [NSData dataWithBytes:(const uint8_t *)managedBytes + gSteamArrayHeaderSize
                                       length:(NSUInteger)requested];
        @synchronized (gSteamStoreRoot) {
            struct stat st;
            if (lstat(path.fileSystemRepresentation, &st) == 0 && !S_ISREG(st.st_mode)) return 0;
            NSError *error = nil;
            BOOL ok = [bytes writeToFile:path options:NSDataWritingAtomic error:&error];
            NSLog(@"ios2tvos Steam save write %@ bytes=%d ok=%d error=%@",
                  path.lastPathComponent, requested, ok, error ?: @"");
            return ok;
        }
    }
}

static void *SteamRemoteFileRead(void *filename, const void *method) {
    @autoreleasepool {
        NSString *path = SteamPathForName(filename, NO);
        if (!path || !gSteamArrayNew || !gSteamByteClass || !gSteamArrayByteLength) return NULL;
        NSData *bytes = nil;
        @synchronized (gSteamStoreRoot) {
            int32_t expected = SteamLocalFileSize(path);
            if (expected < 0) return NULL;
            NSError *error = nil;
            bytes = [NSData dataWithContentsOfFile:path options:0 error:&error];
            if (!bytes || bytes.length != (NSUInteger)expected) {
                NSLog(@"ios2tvos Steam save read failed %@ error=%@", path.lastPathComponent, error ?: @"");
                return NULL;
            }
        }
        void *array = gSteamArrayNew(gSteamByteClass, bytes.length);
        if (!array) return NULL;
        if (bytes.length) memcpy((uint8_t *)array + gSteamArrayHeaderSize, bytes.bytes, bytes.length);
        return array;
    }
}

static int32_t SteamRemoteFileReadInto(void *filename, void *managedBytes, int32_t requested,
                                       const void *method) {
    @autoreleasepool {
        if (requested < 0 || !managedBytes || !gSteamArrayByteLength) return 0;
        uint32_t capacity = gSteamArrayByteLength(managedBytes);
        if ((uint32_t)requested > capacity) return 0;
        NSString *path = SteamPathForName(filename, NO);
        if (!path) return 0;
        NSData *bytes = nil;
        @synchronized (gSteamStoreRoot) {
            int32_t expected = SteamLocalFileSize(path);
            if (expected < 0) return 0;
            NSError *error = nil;
            bytes = [NSData dataWithContentsOfFile:path options:0 error:&error];
            if (!bytes || bytes.length != (NSUInteger)expected) {
                NSLog(@"ios2tvos Steam save read failed %@ error=%@", path.lastPathComponent, error ?: @"");
                return 0;
            }
        }
        NSUInteger count = MIN((NSUInteger)requested, bytes.length);
        if (count) memcpy((uint8_t *)managedBytes + gSteamArrayHeaderSize, bytes.bytes, count);
        return (int32_t)count;
    }
}

static int32_t SteamRemoteFileReadIntoArray(void *filename, void *managedBytes, const void *method) {
    uint32_t capacity = managedBytes && gSteamArrayByteLength ? gSteamArrayByteLength(managedBytes) : 0;
    return SteamRemoteFileReadInto(filename, managedBytes, (int32_t)MIN(capacity, INT32_MAX), method);
}

static uint8_t SteamRemoteFileDelete(void *filename, const void *method) {
    @autoreleasepool {
        NSString *path = SteamPathForName(filename, NO);
        if (!path) return 0;
        @synchronized (gSteamStoreRoot) {
            if (SteamLocalFileSize(path) < 0) return 0;
            return unlink(path.fileSystemRepresentation) == 0;
        }
    }
}

static void SteamManagedNoop(void *self, const void *method) {}
static uint8_t SteamManagedOfflinePresence(void *key, void *value, const void *method) { return 0; }
static void *SteamManagedEmptyString(const void *method) {
    return gSteamStringNew ? gSteamStringNew("") : NULL;
}

static BOOL SteamRedirectCode(void *entry, void *replacement, NSString *label) {
#if defined(__arm64__)
    intptr_t displacement = (intptr_t)replacement - (intptr_t)entry;
    if (!entry || !replacement || (displacement & 3) || displacement < -(1 << 27) || displacement >= (1 << 27)) {
        NSLog(@"ios2tvos Steam patch %@ direct redirect unavailable", label);
        return NO;
    }
    vm_address_t region = (vm_address_t)entry;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &infoCount, &object);
    if (kr != KERN_SUCCESS) return NO;
    size_t pageSize = (size_t)getpagesize();
    vm_address_t page = (vm_address_t)entry & ~((vm_address_t)pageSize - 1);
    kr = vm_protect(mach_task_self(), page, pageSize, false, info.protection | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) return NO;
    uint32_t branch = 0x14000000u | (((uint32_t)(displacement >> 2)) & 0x03ffffffu);
    *(volatile uint32_t *)entry = branch;
    sys_icache_invalidate(entry, sizeof(branch));
    kern_return_t restore = vm_protect(mach_task_self(), page, pageSize, false, info.protection);
    NSLog(@"ios2tvos Steam patch %@ direct=%d restore=%d", label, YES, restore);
    return YES;
#else
    return NO;
#endif
}

static BOOL SteamReplaceMethod(void *method, void *replacement, NSString *label) {
    if (!method) return NO;
    SteamIl2CppMethodPrefix *prefix = method;
    void *old = prefix->methodPointer;
    BOOL direct = SteamRedirectCode(old, replacement, label);
    vm_address_t region = (vm_address_t)method;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64,
                     (vm_region_info_t)&info, &infoCount, &object) != KERN_SUCCESS) return direct;
    size_t pageSize = (size_t)getpagesize();
    vm_address_t page = (vm_address_t)method & ~((vm_address_t)pageSize - 1);
    if (vm_protect(mach_task_self(), page, pageSize, false, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS)
        return direct;
    prefix->methodPointer = replacement;
    kern_return_t restore = vm_protect(mach_task_self(), page, pageSize, false, info.protection);
    NSLog(@"ios2tvos Steam patched %@ direct=%d restore=%d", label, direct, restore);
    return YES;
}

static BOOL SteamPrepareStorage(void *handle) {
    SteamIl2CppCorlib corlib = dlsym(handle, "il2cpp_get_corlib");
    SteamIl2CppClassFromName classFromName = dlsym(handle, "il2cpp_class_from_name");
    SteamIl2CppArrayHeaderSize headerSize = dlsym(handle, "il2cpp_array_object_header_size");
    gSteamManagedStringLength = dlsym(handle, "il2cpp_string_length");
    gSteamManagedStringChars = dlsym(handle, "il2cpp_string_chars");
    gSteamArrayByteLength = dlsym(handle, "il2cpp_array_get_byte_length");
    gSteamArrayNew = dlsym(handle, "il2cpp_array_new");
    gSteamStringNew = dlsym(handle, "il2cpp_string_new");
    gSteamArrayHeaderSize = headerSize ? headerSize() : 0;
    void *corlibImage = corlib ? corlib() : NULL;
    gSteamByteClass = corlibImage && classFromName ? classFromName(corlibImage, "System", "Byte") : NULL;
    gSteamStoreRoot = SteamResolveStoreRoot();
    BOOL ready = gSteamStoreRoot && gSteamManagedStringLength && gSteamManagedStringChars &&
                 gSteamArrayByteLength && gSteamArrayNew && gSteamByteClass &&
                 gSteamArrayHeaderSize == 4 * sizeof(void *);
    NSLog(@"ios2tvos Steam byte storage ready=%d", ready);
    return ready;
}

static BOOL gSteamManagedPatchApplied;
static void SteamApplyManagedPatches(void *handle) {
    if (gSteamManagedPatchApplied) return;
    SteamIl2CppDomainGet domainGet = dlsym(handle, "il2cpp_domain_get");
    SteamIl2CppDomainAssemblies assembliesGet = dlsym(handle, "il2cpp_domain_get_assemblies");
    SteamIl2CppAssemblyImage imageGet = dlsym(handle, "il2cpp_assembly_get_image");
    SteamIl2CppDomainAssemblyOpen assemblyOpen = dlsym(handle, "il2cpp_domain_assembly_open");
    SteamIl2CppImageClassCount classCount = dlsym(handle, "il2cpp_image_get_class_count");
    SteamIl2CppImageClass classAt = dlsym(handle, "il2cpp_image_get_class");
    SteamIl2CppClassName className = dlsym(handle, "il2cpp_class_get_name");
    SteamIl2CppClassMethod methodGet = dlsym(handle, "il2cpp_class_get_method_from_name");
    if (!domainGet || !assembliesGet || !imageGet || !assemblyOpen || !classCount || !classAt || !className || !methodGet) {
        NSLog(@"ios2tvos Steam IL2CPP reflection exports missing");
        return;
    }
    void *domain = domainGet();
    if (!domain) return;
    BOOL storageReady = SteamPrepareStorage(handle);
    const char *assembliesToOpen[] = {
        "Assembly-CSharp.dll", "Assembly-CSharp-firstpass.dll", "Steamworks.NET.dll", "Steamworks.dll"
    };
    for (size_t i = 0; i < sizeof(assembliesToOpen) / sizeof(assembliesToOpen[0]); i++)
        assemblyOpen(domain, assembliesToOpen[i]);

    struct {
        const char *klass;
        const char *method;
        int args;
        void *replacement;
        BOOL done;
        BOOL requiresStorage;
    } targets[] = {
        {"SteamManager", "Awake", 0, (void *)SteamManagedNoop, NO, NO},
        {"SteamFriends", "SetRichPresence", 2, (void *)SteamManagedOfflinePresence, NO, NO},
        {"SteamRemoteStorage", "FileExists", 1, (void *)SteamRemoteFileExists, NO, YES},
        {"SteamRemoteStorage", "FileSize", 1, (void *)SteamRemoteFileSize, NO, YES},
        {"SteamRemoteStorage", "FileWrite", 2, (void *)SteamRemoteFileWrite, NO, YES},
        {"SteamRemoteStorage", "FileWrite", 3, (void *)SteamRemoteFileWriteSized, NO, YES},
        {"SteamRemoteStorage", "FileRead", 1, (void *)SteamRemoteFileRead, NO, YES},
        {"SteamRemoteStorage", "FileRead", 2, (void *)SteamRemoteFileReadIntoArray, NO, YES},
        {"SteamRemoteStorage", "FileRead", 3, (void *)SteamRemoteFileReadInto, NO, YES},
        {"SteamRemoteStorage", "FileDelete", 1, (void *)SteamRemoteFileDelete, NO, YES},
        {"SteamApps", "get_CurrentBetaName", 0, (void *)SteamManagedEmptyString, NO, NO},
    };

    size_t assemblyCount = 0;
    const void **assemblies = assembliesGet(domain, &assemblyCount);
    unsigned patched = 0;
    for (size_t ai = 0; assemblies && ai < assemblyCount; ai++) {
        void *image = imageGet(assemblies[ai]);
        size_t count = image ? classCount(image) : 0;
        for (size_t ci = 0; image && ci < count; ci++) {
            void *klass = classAt(image, ci);
            const char *name = klass ? className(klass) : NULL;
            if (!name) continue;
            for (size_t ti = 0; ti < sizeof(targets) / sizeof(targets[0]); ti++) {
                if (targets[ti].done || strcmp(name, targets[ti].klass) ||
                    (targets[ti].requiresStorage && !storageReady)) continue;
                void *method = methodGet(klass, targets[ti].method, targets[ti].args);
                NSString *label = [NSString stringWithFormat:@"%s.%s", targets[ti].klass, targets[ti].method];
                if (method && SteamReplaceMethod(method, targets[ti].replacement, label)) {
                    targets[ti].done = YES;
                    patched++;
                }
            }
        }
    }
    for (size_t ti = 0; ti < sizeof(targets) / sizeof(targets[0]); ti++) {
        if (!targets[ti].done)
            NSLog(@"ios2tvos Steam method unavailable: %s.%s/%d", targets[ti].klass,
                  targets[ti].method, targets[ti].args);
    }
    gSteamManagedPatchApplied = YES;
    NSLog(@"ios2tvos Steam IL2CPP patches complete: %u/%lu", patched,
          (unsigned long)(sizeof(targets) / sizeof(targets[0])));
}

typedef int (*SteamIl2CppInitFunction)(const char *);
static int SteamCompatIl2CppInit(const char *domainName) {
    int result = gSteamIl2CppInit ? gSteamIl2CppInit(domainName) : 0;
    if (result) SteamApplyManagedPatches(gSteamIl2CppHandle);
    return result;
}

static void *SteamCompatDlsym(void *handle, const char *symbol) {
    void *result = gSteamOriginalDlsym ? gSteamOriginalDlsym(handle, symbol) : NULL;
    if (symbol && !strcmp(symbol, "SteamAPI_RestartAppIfNecessary"))
        return (void *)SteamCompatDoNotRelaunch;
    if (result && symbol && !strcmp(symbol, "il2cpp_init")) {
        gSteamIl2CppInit = (SteamIl2CppInitFunction)result;
        gSteamIl2CppHandle = handle;
        return (void *)SteamCompatIl2CppInit;
    }
    return result;
}

STEAM_COMPAT_INTERPOSE(SteamCompatDlsym, dlsym);

__attribute__((constructor)) static void SteamCompatInit(void) {
    gSteamOriginalDlsym = dlsym;
    NSLog(@"ios2tvos Steam compatibility loaded; relaunch is disabled and IL2CPP save hooks are armed");
}

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <sys/mount.h>
#import <sys/param.h>
#import <sys/statvfs.h>
#import <sys/ucontext.h>
#import <unistd.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
  __attribute__((used)) static struct { const void* replacement; const void* replacee; } \
  _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
    (const void*)(unsigned long)&_replacement, \
    (const void*)(unsigned long)&_replacee \
  };

NSString *const NSURLVolumeAvailableCapacityForImportantUsageKey = @"NSURLVolumeAvailableCapacityForImportantUsageKey";
NSString *const NSURLVolumeAvailableCapacityForOpportunisticUsageKey = @"NSURLVolumeAvailableCapacityForOpportunisticUsageKey";

static char g_logPath[1024] = {0};

static void logMsg(const char *fmt, ...) {
  if (!g_logPath[0]) return;
  FILE *f = fopen(g_logPath, "a");
  if (!f) return;
  va_list ap;
  va_start(ap, fmt);
  vfprintf(f, fmt, ap);
  va_end(ap);
  fclose(f);
}

// --- Keychain Fallback (supports generic passwords + SecClassKey / SecKeyRef / persistent refs) ---

static NSMutableDictionary<NSString *, NSData *> *g_keychainFallback = nil;
static NSMutableDictionary<NSString *, id> *g_keychainMemObjects = nil;

static NSString *kcAttrStr(id v) {
  if (!v) return @"";
  if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
  if ([v isKindOfClass:[NSData class]]) return [(NSData *)v base64EncodedStringWithOptions:0];
  return [v description] ?: @"";
}

static NSString *kcKeyForQuery(NSDictionary *q) {
  NSString *cls = kcAttrStr(q[(__bridge id)kSecClass]);
  NSString *svc = kcAttrStr(q[(__bridge id)kSecAttrService]);
  NSString *acct = kcAttrStr(q[(__bridge id)kSecAttrAccount]);
  NSString *tag = kcAttrStr(q[(__bridge id)kSecAttrApplicationTag]);
  NSString *lbl = kcAttrStr(q[(__bridge id)kSecAttrApplicationLabel]);
  NSString *label = kcAttrStr(q[(__bridge id)kSecAttrLabel]);
  return [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@", cls, svc, acct, tag, lbl, label];
}

static SecKeyRef kcCreateSecKeyFromAttrs(NSDictionary *d, NSData *val) {
  if (!val) return NULL;
  NSMutableDictionary *keyAttrs = [NSMutableDictionary dictionary];
  keyAttrs[(__bridge id)kSecAttrKeyType] = d[(__bridge id)kSecAttrKeyType] ?: (__bridge id)kSecAttrKeyTypeRSA;
  keyAttrs[(__bridge id)kSecAttrKeyClass] = d[(__bridge id)kSecAttrKeyClass] ?: (__bridge id)kSecAttrKeyClassPublic;
  if (d[(__bridge id)kSecAttrKeySizeInBits]) keyAttrs[(__bridge id)kSecAttrKeySizeInBits] = d[(__bridge id)kSecAttrKeySizeInBits];
  CFErrorRef err = NULL;
  SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)val, (__bridge CFDictionaryRef)keyAttrs, &err);
  if (err) CFRelease(err);
  return key;
}

static void kcEnsureInit(void) {
  if (!g_keychainFallback) {
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"__ios2tvos_kc"];
    g_keychainFallback = saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
  }
  if (!g_keychainMemObjects) {
    g_keychainMemObjects = [NSMutableDictionary dictionary];
  }
}

static OSStatus my_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
  if (!attributes || ![(__bridge id)attributes isKindOfClass:[NSDictionary class]]) return errSecParam;
  OSStatus st = SecItemAdd(attributes, result);
  if (st == errSecMissingEntitlement || st == errSecNotAvailable) {
    NSDictionary *d = (__bridge NSDictionary *)attributes;
    @synchronized([NSObject class]) {
      kcEnsureInit();
      NSString *k = kcKeyForQuery(d);
      NSData *val = d[(__bridge id)kSecValueData];
      id vref = d[(__bridge id)kSecValueRef];
      BOOL isKey = [d[(__bridge id)kSecClass] isEqual:(__bridge id)kSecClassKey];
      id outObj = nil;
      if (isKey) {
        SecKeyRef key = vref ? (SecKeyRef)CFRetain((__bridge CFTypeRef)vref) : kcCreateSecKeyFromAttrs(d, val);
        if (key) {
          g_keychainMemObjects[k] = (__bridge_transfer id)key;
          if ([d[(__bridge id)kSecReturnRef] boolValue]) outObj = g_keychainMemObjects[k];
          else if ([d[(__bridge id)kSecReturnPersistentRef] boolValue]) outObj = [k dataUsingEncoding:NSUTF8StringEncoding];
          else if ([d[(__bridge id)kSecReturnData] boolValue] && val) outObj = val;
        }
      }
      if (val) {
        g_keychainFallback[k] = val;
        [[NSUserDefaults standardUserDefaults] setObject:g_keychainFallback forKey:@"__ios2tvos_kc"];
        if (!outObj) outObj = val;
      }
      if (result && outObj) *result = CFRetain((__bridge CFTypeRef)outObj);
    }
    return errSecSuccess;
  }
  return st;
}
DYLD_INTERPOSE(my_SecItemAdd, SecItemAdd)

static OSStatus my_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
  if (!query || ![(__bridge id)query isKindOfClass:[NSDictionary class]]) return errSecParam;
  OSStatus st = SecItemCopyMatching(query, result);
  if (st == errSecMissingEntitlement || st == errSecNotAvailable) {
    NSDictionary *d = (__bridge NSDictionary *)query;
    @synchronized([NSObject class]) {
      kcEnsureInit();
      NSData *persRef = d[(__bridge id)kSecValuePersistentRef];
      NSString *k = persRef ? [[NSString alloc] initWithData:persRef encoding:NSUTF8StringEncoding] : kcKeyForQuery(d);
      if (!k) k = kcKeyForQuery(d);
      NSData *val = g_keychainFallback[k];
      id memObj = g_keychainMemObjects[k];
      BOOL isKey = [d[(__bridge id)kSecClass] isEqual:(__bridge id)kSecClassKey];
      if (!val && !memObj) return errSecItemNotFound;

      id outObj = nil;
      if ((isKey || memObj) && [d[(__bridge id)kSecReturnRef] boolValue]) {
        if (!memObj && val) {
          SecKeyRef key = kcCreateSecKeyFromAttrs(d, val);
          if (key) memObj = g_keychainMemObjects[k] = (__bridge_transfer id)key;
        }
        outObj = memObj;
      } else if ([d[(__bridge id)kSecReturnAttributes] boolValue]) {
        NSMutableDictionary *ret = [NSMutableDictionary dictionary];
        if (d[(__bridge id)kSecAttrAccount]) ret[(__bridge id)kSecAttrAccount] = d[(__bridge id)kSecAttrAccount];
        if (d[(__bridge id)kSecAttrService]) ret[(__bridge id)kSecAttrService] = d[(__bridge id)kSecAttrService];
        if ([d[(__bridge id)kSecReturnData] boolValue] && val) ret[(__bridge id)kSecValueData] = val;
        if ([d[(__bridge id)kSecReturnRef] boolValue] && memObj) ret[(__bridge id)kSecValueRef] = memObj;
        outObj = ret;
      } else if ([d[(__bridge id)kSecReturnPersistentRef] boolValue]) {
        outObj = [k dataUsingEncoding:NSUTF8StringEncoding];
      } else {
        outObj = val ?: memObj;
      }
      if (!outObj) return errSecItemNotFound;
      if (result) *result = CFRetain((__bridge CFTypeRef)outObj);
    }
    return errSecSuccess;
  }
  return st;
}
DYLD_INTERPOSE(my_SecItemCopyMatching, SecItemCopyMatching)

static OSStatus my_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attrsToUpdate) {
  if (!query || ![(__bridge id)query isKindOfClass:[NSDictionary class]]) return errSecParam;
  OSStatus st = SecItemUpdate(query, attrsToUpdate);
  if (st == errSecMissingEntitlement || st == errSecNotAvailable) {
    @synchronized([NSObject class]) {
      kcEnsureInit();
      NSDictionary *u = (__bridge NSDictionary *)attrsToUpdate;
      NSData *val = u[(__bridge id)kSecValueData];
      if (val) {
        NSString *k = kcKeyForQuery((__bridge NSDictionary *)query);
        g_keychainFallback[k] = val;
        [g_keychainMemObjects removeObjectForKey:k];
        [[NSUserDefaults standardUserDefaults] setObject:g_keychainFallback forKey:@"__ios2tvos_kc"];
      }
    }
    return errSecSuccess;
  }
  return st;
}
DYLD_INTERPOSE(my_SecItemUpdate, SecItemUpdate)

static OSStatus my_SecItemDelete(CFDictionaryRef query) {
  if (!query || ![(__bridge id)query isKindOfClass:[NSDictionary class]]) return errSecParam;
  OSStatus st = SecItemDelete(query);
  if (st == errSecMissingEntitlement || st == errSecNotAvailable) {
    NSDictionary *d = (__bridge NSDictionary *)query;
    BOOL removed = NO;
    @synchronized([NSObject class]) {
      kcEnsureInit();
      NSData *persRef = d[(__bridge id)kSecValuePersistentRef];
      if (persRef) {
        NSString *k = [[NSString alloc] initWithData:persRef encoding:NSUTF8StringEncoding];
        if (k && (g_keychainFallback[k] || g_keychainMemObjects[k])) {
          [g_keychainFallback removeObjectForKey:k];
          [g_keychainMemObjects removeObjectForKey:k];
          removed = YES;
        }
      } else if (!d[(__bridge id)kSecAttrService] && !d[(__bridge id)kSecAttrAccount] &&
                 !d[(__bridge id)kSecAttrApplicationTag] && !d[(__bridge id)kSecAttrApplicationLabel] &&
                 !d[(__bridge id)kSecAttrLabel]) {
        NSString *clsPrefix = [kcAttrStr(d[(__bridge id)kSecClass]) stringByAppendingString:@"|"];
        for (NSString *k in [g_keychainFallback allKeys]) {
          if ([k hasPrefix:clsPrefix]) { [g_keychainFallback removeObjectForKey:k]; removed = YES; }
        }
        for (NSString *k in [g_keychainMemObjects allKeys]) {
          if ([k hasPrefix:clsPrefix]) { [g_keychainMemObjects removeObjectForKey:k]; removed = YES; }
        }
      } else {
        NSString *k = kcKeyForQuery(d);
        if (g_keychainFallback[k] || g_keychainMemObjects[k]) {
          [g_keychainFallback removeObjectForKey:k];
          [g_keychainMemObjects removeObjectForKey:k];
          removed = YES;
        }
      }
      if (removed) {
        [[NSUserDefaults standardUserDefaults] setObject:g_keychainFallback forKey:@"__ios2tvos_kc"];
      }
    }
    return removed ? errSecSuccess : errSecItemNotFound;
  }
  return st;
}
DYLD_INTERPOSE(my_SecItemDelete, SecItemDelete)

// --- Storage Space Shims ---

static IMP g_origGetResourceValue = NULL;
static BOOL hook_getResourceValue(NSURL *self, SEL _cmd, id *value, NSURLResourceKey key, NSError **error) {
  if ([key isEqualToString:@"NSURLVolumeAvailableCapacityForImportantUsageKey"] ||
      [key isEqualToString:@"NSURLVolumeAvailableCapacityForOpportunisticUsageKey"] ||
      [key isEqualToString:NSURLVolumeAvailableCapacityKey]) {
    if (value) *value = @(10ULL * 1024 * 1024 * 1024);
    if (error) *error = nil;
    return YES;
  }
  if (g_origGetResourceValue) {
    return ((BOOL (*)(id, SEL, id *, id, NSError **))g_origGetResourceValue)(self, _cmd, value, key, error);
  }
  return NO;
}

static IMP g_origResourceValuesForKeys = NULL;
static NSDictionary<NSURLResourceKey, id> *hook_resourceValuesForKeys(NSURL *self, SEL _cmd, NSArray<NSURLResourceKey> *keys, NSError **error) {
  NSDictionary *d = g_origResourceValuesForKeys ? ((id (*)(id, SEL, id, NSError **))g_origResourceValuesForKeys)(self, _cmd, keys, error) : nil;
  NSMutableDictionary *m = d ? [d mutableCopy] : [NSMutableDictionary dictionary];
  for (NSString *k in keys) {
    if ([k isEqualToString:@"NSURLVolumeAvailableCapacityForImportantUsageKey"] ||
        [k isEqualToString:@"NSURLVolumeAvailableCapacityForOpportunisticUsageKey"] ||
        [k isEqualToString:NSURLVolumeAvailableCapacityKey]) {
      m[k] = @(10ULL * 1024 * 1024 * 1024);
    }
  }
  return m;
}

static IMP g_origAttrsOfFS = NULL;
static NSDictionary *hook_attrsOfFS(id self, SEL _cmd, NSString *path, NSError **error) {
  NSDictionary *d = g_origAttrsOfFS ? ((id (*)(id, SEL, id, NSError **))g_origAttrsOfFS)(self, _cmd, path, error) : nil;
  NSMutableDictionary *m = d ? [d mutableCopy] : [NSMutableDictionary dictionary];
  m[NSFileSystemFreeSize] = @(10ULL * 1024 * 1024 * 1024);
  m[NSFileSystemSize] = @(32ULL * 1024 * 1024 * 1024);
  return m;
}

static int hook_statfs(const char *path, struct statfs *buf) {
  int r = statfs(path, buf);
  if (r == 0 && buf && buf->f_bsize > 0) {
    uint64_t minBlocks = (10ULL * 1024 * 1024 * 1024) / buf->f_bsize;
    if (buf->f_bavail < minBlocks) buf->f_bavail = minBlocks;
    if (buf->f_bfree < minBlocks) buf->f_bfree = minBlocks;
  }
  return r;
}
DYLD_INTERPOSE(hook_statfs, statfs)

static int hook_statvfs(const char *path, struct statvfs *buf) {
  int r = statvfs(path, buf);
  if (r == 0 && buf && buf->f_frsize > 0) {
    fsblkcnt_t minBlocks = (10ULL * 1024 * 1024 * 1024) / buf->f_frsize;
    if (buf->f_bavail < minBlocks) buf->f_bavail = minBlocks;
    if (buf->f_bfree < minBlocks) buf->f_bfree = minBlocks;
  }
  return r;
}
DYLD_INTERPOSE(hook_statvfs, statvfs)

// --- Crash / Exception Logging ---

static void onUncaughtException(NSException *ex) {
  NSLog(@"[ios2tvos] Uncaught NSException: %@ reason=%@ stack=%@", ex.name, ex.reason, ex.callStackSymbols);
  logMsg("[ios2tvos] Uncaught NSException: %s reason=%s\n%s\n",
         ex.name.UTF8String, ex.reason.UTF8String, ex.callStackSymbols.description.UTF8String);
}

static NSUncaughtExceptionHandler *g_appExHandler = NULL;
static void wrappedExHandler(NSException *ex) {
  onUncaughtException(ex);
  if (g_appExHandler && g_appExHandler != &wrappedExHandler) {
    g_appExHandler(ex);
  }
}
static void my_NSSetUncaughtExceptionHandler(NSUncaughtExceptionHandler *handler) {
  g_appExHandler = handler;
  NSSetUncaughtExceptionHandler(&wrappedExHandler);
}
DYLD_INTERPOSE(my_NSSetUncaughtExceptionHandler, NSSetUncaughtExceptionHandler)

// --- Menu Button Guard + UIKit iOS-to-tvOS Shims ---

static IMP g_origPressesBegan = NULL;
static IMP g_origPressesEnded = NULL;
static IMP g_origPressesCancelled = NULL;

static BOOL containsMenuPress(NSSet<UIPress *> *presses) {
  for (UIPress *p in presses) {
    if (p.type == UIPressTypeMenu) return YES;
  }
  return NO;
}

static BOOL shouldAllowMenuPress(id self) {
  Class authCls = objc_getClass("TVWebAuthViewController");
  if (authCls && [authCls respondsToSelector:@selector(isActive)]) {
    if (((BOOL (*)(id, SEL))objc_msgSend)((id)authCls, @selector(isActive))) return YES;
  }
  Class kbCls = objc_getClass("TVKeyboardInputViewController");
  if (kbCls && [kbCls respondsToSelector:@selector(isActive)]) {
    if (((BOOL (*)(id, SEL))objc_msgSend)((id)kbCls, @selector(isActive))) return YES;
  }
  if ([self isKindOfClass:[UIAlertController class]]) return YES;
  if ([self isKindOfClass:[UIView class]]) {
    UIResponder *r = self;
    while (r) {
      if ([r isKindOfClass:[UIAlertController class]]) return YES;
      if (authCls && [r isKindOfClass:authCls]) return YES;
      if (kbCls && [r isKindOfClass:kbCls]) return YES;
      r = [r nextResponder];
    }
  }
  return NO;
}

static void hook_pressesBegan(id self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
  if (containsMenuPress(presses) && !shouldAllowMenuPress(self)) return;
  if (g_origPressesBegan) ((void (*)(id, SEL, id, id))g_origPressesBegan)(self, _cmd, presses, event);
}

static void hook_pressesEnded(id self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
  if (containsMenuPress(presses) && !shouldAllowMenuPress(self)) return;
  if (g_origPressesEnded) ((void (*)(id, SEL, id, id))g_origPressesEnded)(self, _cmd, presses, event);
}

static void hook_pressesCancelled(id self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
  if (containsMenuPress(presses) && !shouldAllowMenuPress(self)) return;
  if (g_origPressesCancelled) ((void (*)(id, SEL, id, id))g_origPressesCancelled)(self, _cmd, presses, event);
}

static void addMethodIfMissing(Class cls, SEL sel, IMP imp, const char *types) {
  if (cls && !class_getInstanceMethod(cls, sel)) {
    class_addMethod(cls, sel, imp, types);
  }
}

static void addClassMethodIfMissing(Class cls, SEL sel, IMP imp, const char *types) {
  if (!cls) return;
  Class meta = object_getClass(cls);
  if (meta && !class_getInstanceMethod(meta, sel)) {
    class_addMethod(meta, sel, imp, types);
  }
}

static NSInteger retLandscape(id self, SEL _cmd) { return 3; }
static NSUInteger retLandscapeMask(id self, SEL _cmd) { return (1 << 3) | (1 << 4); }
static BOOL retYES(id self, SEL _cmd) { return YES; }
static BOOL retNO(id self, SEL _cmd) { return NO; }
static void retVoid(id self, SEL _cmd, ...) {}
static CGFloat retScreenScale(id self, SEL _cmd) { return [(UIScreen *)self scale]; }
static CGRect retScreenBounds(id self, SEL _cmd) { return [(UIScreen *)self bounds]; }

static NSString *g_pasteboardString = nil;
static id pbGeneral(id self, SEL _cmd) {
  static id inst = nil;
  if (!inst) inst = [[self alloc] init];
  return inst;
}
static NSString *pbGetString(id self, SEL _cmd) { return g_pasteboardString; }
static void pbSetString(id self, SEL _cmd, NSString *s) { g_pasteboardString = [s copy]; }

static IMP g_origAddInteraction = NULL;
static void safe_addInteraction(id self, SEL _cmd, id interaction) {
  if (!interaction) return;
  if (g_origAddInteraction) ((void (*)(id, SEL, id))g_origAddInteraction)(self, _cmd, interaction);
}

static IMP g_origScreenDL = NULL;
static id hook_screenDL(id self, SEL _cmd, id target, SEL sel) {
  id dl = g_origScreenDL ? ((id (*)(id, SEL, id, SEL))g_origScreenDL)(self, _cmd, target, sel) : nil;
  if (dl && strcmp(sel_getName(sel), "drawFrame") == 0) {
    [(CADisplayLink *)dl setPaused:NO];
  }
  return dl;
}

__attribute__((constructor))
static void installTvosUiShims(void) {
  NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  if (docs) {
    NSString *p = [docs stringByAppendingPathComponent:@"ios2tvos_shim.log"];
    strlcpy(g_logPath, p.UTF8String, sizeof(g_logPath));
  }

  NSSetUncaughtExceptionHandler(&wrappedExHandler);

  Class appCls = [UIApplication class];
  addMethodIfMissing(appCls, @selector(statusBarOrientation), (IMP)retLandscape, "q@:");
  addMethodIfMissing(appCls, @selector(isStatusBarHidden), (IMP)retYES, "B@:");
  addMethodIfMissing(appCls, @selector(setStatusBarHidden:withAnimation:), (IMP)retVoid, "v@:Bq");
  addMethodIfMissing(appCls, @selector(setStatusBarHidden:animated:), (IMP)retVoid, "v@:BB");
  addMethodIfMissing(appCls, @selector(setStatusBarOrientation:animated:), (IMP)retVoid, "v@:qB");
  addMethodIfMissing(appCls, @selector(supportedInterfaceOrientationsForWindow:), (IMP)retLandscapeMask, "Q@:@");

  Class scrCls = [UIScreen class];
  addMethodIfMissing(scrCls, @selector(nativeScale), (IMP)retScreenScale, "d@:");
  addMethodIfMissing(scrCls, @selector(nativeBounds), (IMP)retScreenBounds, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
  Method scrDL = class_getInstanceMethod(scrCls, @selector(displayLinkWithTarget:selector:));
  if (scrDL) g_origScreenDL = method_setImplementation(scrDL, (IMP)hook_screenDL);

  Class urlCls = [NSURL class];
  Method grvM = class_getInstanceMethod(urlCls, @selector(getResourceValue:forKey:error:));
  if (grvM) g_origGetResourceValue = method_setImplementation(grvM, (IMP)hook_getResourceValue);
  Method rvkM = class_getInstanceMethod(urlCls, @selector(resourceValuesForKeys:error:));
  if (rvkM) g_origResourceValuesForKeys = method_setImplementation(rvkM, (IMP)hook_resourceValuesForKeys);

  Class fmCls = [NSFileManager class];
  Method afsM = class_getInstanceMethod(fmCls, @selector(attributesOfFileSystemForPath:error:));
  if (afsM) g_origAttrsOfFS = method_setImplementation(afsM, (IMP)hook_attrsOfFS);

  Class respCls = [UIResponder class];
  Method pbM = class_getInstanceMethod(respCls, @selector(pressesBegan:withEvent:));
  if (pbM) g_origPressesBegan = method_setImplementation(pbM, (IMP)hook_pressesBegan);
  Method peM = class_getInstanceMethod(respCls, @selector(pressesEnded:withEvent:));
  if (peM) g_origPressesEnded = method_setImplementation(peM, (IMP)hook_pressesEnded);
  Method pcM = class_getInstanceMethod(respCls, @selector(pressesCancelled:withEvent:));
  if (pcM) g_origPressesCancelled = method_setImplementation(pcM, (IMP)hook_pressesCancelled);

  Class vcCls = [UIViewController class];
  addMethodIfMissing(vcCls, @selector(prefersStatusBarHidden), (IMP)retYES, "B@:");
  addMethodIfMissing(vcCls, @selector(preferredStatusBarStyle), (IMP)retNO, "q@:");
  addMethodIfMissing(vcCls, @selector(supportedInterfaceOrientations), (IMP)retLandscapeMask, "Q@:");
  addMethodIfMissing(vcCls, @selector(shouldAutorotate), (IMP)retNO, "B@:");
  addMethodIfMissing(vcCls, @selector(setNeedsStatusBarAppearanceUpdate), (IMP)retVoid, "v@:");
  addMethodIfMissing(vcCls, @selector(setNeedsUpdateOfHomeIndicatorAutoHidden), (IMP)retVoid, "v@:");
  addMethodIfMissing(vcCls, @selector(prefersHomeIndicatorAutoHidden), (IMP)retYES, "B@:");
  addMethodIfMissing(vcCls, @selector(setNeedsUpdateOfScreenEdgesDeferringSystemGestures), (IMP)retVoid, "v@:");
  addMethodIfMissing(vcCls, @selector(preferredScreenEdgesDeferringSystemGestures), (IMP)retLandscapeMask, "Q@:");

  Class viewCls = [UIView class];
  addMethodIfMissing(viewCls, @selector(isMultipleTouchEnabled), (IMP)retYES, "B@:");
  addMethodIfMissing(viewCls, @selector(setMultipleTouchEnabled:), (IMP)retVoid, "v@:B");
  Method addIntM = class_getInstanceMethod(viewCls, NSSelectorFromString(@"addInteraction:"));
  if (addIntM) {
    g_origAddInteraction = method_setImplementation(addIntM, (IMP)safe_addInteraction);
  } else {
    addMethodIfMissing(viewCls, NSSelectorFromString(@"addInteraction:"), (IMP)retVoid, "v@:@");
  }

  Class devCls = [UIDevice class];
  addMethodIfMissing(devCls, @selector(orientation), (IMP)retLandscape, "q@:");
  addMethodIfMissing(devCls, @selector(beginGeneratingDeviceOrientationNotifications), (IMP)retVoid, "v@:");
  addMethodIfMissing(devCls, @selector(endGeneratingDeviceOrientationNotifications), (IMP)retVoid, "v@:");

  Class pbCls = NSClassFromString(@"UIPasteboard");
  if (!pbCls) {
    pbCls = objc_allocateClassPair([NSObject class], "UIPasteboard", 0);
    objc_registerClassPair(pbCls);
  }
  addClassMethodIfMissing(pbCls, @selector(generalPasteboard), (IMP)pbGeneral, "@@:");
  addMethodIfMissing(pbCls, @selector(string), (IMP)pbGetString, "@@:");
  addMethodIfMissing(pbCls, @selector(setString:), (IMP)pbSetString, "v@:@");
}

__attribute__((constructor)) static void _logMenuDebug(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        [@"RESIGN_ACTIVE\n" writeToFile:@"/tmp/roblox_menu_debug.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }];
}

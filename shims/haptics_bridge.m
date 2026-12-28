#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdarg.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
  __attribute__((used)) static struct { const void* replacement; const void* replacee; } \
  _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
    (const void*)(unsigned long)&_replacement, \
    (const void*)(unsigned long)&_replacee \
  };

static void hapLog(const char *fmt, ...) {
  static int s_logCount = 0;
  if (s_logCount >= 200) return;
  s_logCount++;

  char msg[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);

  FILE *f = fopen("/tmp/mc_haptics.log", "a");
  if (f) {
    fprintf(f, "[HAP] %s\n", msg);
    fclose(f);
  }
  NSLog(@"[ios2tvos-haptics] %s", msg);
}

static BOOL g_inCreateControllerEngine = NO;
static id g_cachedController = nil;
static id g_cachedEngine = nil;
static BOOL g_cachedEngineStarted = NO;

static NSString *const kDefaultLocality = @"GCHapticsLocalityDefault";

static NSString *resolveDefaultLocality(void) {
  static NSString *s_loc = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    NSString *__strong *sym = (NSString *__strong *)dlsym(RTLD_DEFAULT, "GCHapticsLocalityDefault");
    s_loc = (sym && *sym) ? *sym : @"Default";
  });
  return s_loc;
}

static NSString *resolveCoreHapticsConst(const char *symName, NSString *fallback) {
  NSString *__strong *sym = (NSString *__strong *)dlsym(RTLD_DEFAULT, symName);
  return (sym && *sym) ? *sym : fallback;
}

static id findHapticController(void) {
  Class gcCls = objc_getClass("GCController");
  if (!gcCls) return nil;

  id current = nil;
  if ([gcCls respondsToSelector:sel_registerName("current")]) {
    @try {
      current = ((id (*)(id, SEL))objc_msgSend)((id)gcCls, sel_registerName("current"));
    } @catch (__unused NSException *e) {}
  }
  if (current) {
    @try {
      if ([current valueForKey:@"haptics"]) return current;
    } @catch (__unused NSException *e) {}
  }

  if ([gcCls respondsToSelector:sel_registerName("controllers")]) {
    NSArray *ctrls = ((id (*)(id, SEL))objc_msgSend)((id)gcCls, sel_registerName("controllers"));
    for (id c in ctrls) {
      @try {
        if ([c valueForKey:@"haptics"]) return c;
      } @catch (__unused NSException *e) {}
    }
  }
  return nil;
}

static id createControllerHapticEngine(id controller) {
  if (!controller || g_inCreateControllerEngine) return nil;
  id haptics = nil;
  @try { haptics = [controller valueForKey:@"haptics"]; } @catch (__unused NSException *e) {}
  if (!haptics) return nil;

  SEL createSel = sel_registerName("createEngineWithLocality:");
  if (![haptics respondsToSelector:createSel]) return nil;

  NSString *loc = resolveDefaultLocality();
  g_inCreateControllerEngine = YES;
  id engine = nil;
  @try {
    engine = ((id (*)(id, SEL, id))objc_msgSend)(haptics, createSel, loc);
  } @catch (NSException *ex) {
    hapLog("createEngineWithLocality exception: %s", ex.reason.UTF8String);
  }
  g_inCreateControllerEngine = NO;
  if (engine) {
    hapLog("Created GCController CHHapticEngine %p for %s (locality=%s)",
           engine, [[controller valueForKey:@"vendorName"] description].UTF8String ?: "controller",
           loc.UTF8String);
  }
  return engine;
}

static id sharedControllerEngine(void) {
  @synchronized([NSObject class]) {
    id ctrl = findHapticController();
    if (!ctrl) {
      g_cachedController = nil;
      g_cachedEngine = nil;
      g_cachedEngineStarted = NO;
      return nil;
    }
    if (ctrl == g_cachedController && g_cachedEngine) {
      return g_cachedEngine;
    }
    id eng = createControllerHapticEngine(ctrl);
    if (!eng) return nil;

    g_cachedController = ctrl;
    g_cachedEngine = eng;
    g_cachedEngineStarted = NO;

    @try {
      [eng setValue:^{
        @synchronized([NSObject class]) { g_cachedEngineStarted = NO; }
      } forKey:@"resetHandler"];
      [eng setValue:^(NSInteger reason) {
        @synchronized([NSObject class]) { g_cachedEngineStarted = NO; }
        hapLog("Shared engine stopped reason=%ld", (long)reason);
      } forKey:@"stoppedHandler"];
    } @catch (__unused NSException *e) {}

    return eng;
  }
}

static BOOL ensureEngineStarted(id engine) {
  if (!engine) return NO;
  NSError *err = nil;
  SEL startSyncSel = sel_registerName("startAndReturnError:");
  if ([engine respondsToSelector:startSyncSel]) {
    BOOL ok = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(engine, startSyncSel, &err);
    if (ok) {
      @synchronized([NSObject class]) {
        if (engine == g_cachedEngine) g_cachedEngineStarted = YES;
      }
      return YES;
    }
    hapLog("startAndReturnError failed: %s", err.localizedDescription.UTF8String ?: "unknown");
  }
  return NO;
}

static void playControllerPatternEvents(NSArray *events) {
  if (!events.count) return;
  id engine = sharedControllerEngine();
  if (!engine) return;

  Class patCls = objc_getClass("CHHapticPattern");
  if (!patCls) return;

  NSError *err = nil;
  id pat = ((id (*)(id, SEL, id, id, NSError **))objc_msgSend)(
      ((id (*)(id, SEL))objc_msgSend)((id)patCls, sel_registerName("alloc")),
      sel_registerName("initWithEvents:parameters:error:"),
      events, @[], &err);
  if (!pat || err) return;

  BOOL started = NO;
  @synchronized([NSObject class]) { started = g_cachedEngineStarted; }
  if (!started) ensureEngineStarted(engine);

  id player = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
      engine, sel_registerName("createPlayerWithPattern:error:"), pat, &err);
  if (!player || err) {
    if (ensureEngineStarted(engine)) {
      err = nil;
      player = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
          engine, sel_registerName("createPlayerWithPattern:error:"), pat, &err);
    }
  }
  if (!player) return;

  err = nil;
  ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(
      player, sel_registerName("startAtTime:error:"), 0.0, &err);
}

static id makeHapticEvent(BOOL continuous, float intensity, float sharpness, double relativeTime, double duration) {
  Class evCls = objc_getClass("CHHapticEvent");
  Class paramCls = objc_getClass("CHHapticEventParameter");
  if (!evCls || !paramCls) return nil;

  NSString *evType = continuous
      ? resolveCoreHapticsConst("CHHapticEventTypeHapticContinuous", @"HapticContinuous")
      : resolveCoreHapticsConst("CHHapticEventTypeHapticTransient", @"HapticTransient");
  NSString *idInt = resolveCoreHapticsConst("CHHapticEventParameterIDHapticIntensity", @"HapticIntensity");
  NSString *idShp = resolveCoreHapticsConst("CHHapticEventParameterIDHapticSharpness", @"HapticSharpness");

  id pInt = ((id (*)(id, SEL, id, float))objc_msgSend)(
      ((id (*)(id, SEL))objc_msgSend)((id)paramCls, sel_registerName("alloc")),
      sel_registerName("initWithParameterID:value:"), idInt, intensity);
  id pShp = ((id (*)(id, SEL, id, float))objc_msgSend)(
      ((id (*)(id, SEL))objc_msgSend)((id)paramCls, sel_registerName("alloc")),
      sel_registerName("initWithParameterID:value:"), idShp, sharpness);

  if (continuous) {
    return ((id (*)(id, SEL, id, id, double, double))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)((id)evCls, sel_registerName("alloc")),
        sel_registerName("initWithEventType:parameters:relativeTime:duration:"),
        evType, @[pInt, pShp], relativeTime, MAX(duration, 0.02));
  }
  return ((id (*)(id, SEL, id, id, double))objc_msgSend)(
      ((id (*)(id, SEL))objc_msgSend)((id)evCls, sel_registerName("alloc")),
      sel_registerName("initWithEventType:parameters:relativeTime:"),
      evType, @[pInt, pShp], relativeTime);
}

static void playSimpleRumble(float intensity, float sharpness, double duration) {
  id ev = makeHapticEvent(duration > 0.0, intensity, sharpness, 0.0, duration);
  if (ev) playControllerPatternEvents(@[ev]);
}

// ============================================================================
// TVHapticDeviceCapabilityProxy: Tells apps supportsHaptics == YES when a
// GCController with rumble/haptics is available.
// ============================================================================

@interface TVHapticDeviceCapabilityProxy : NSObject
@property (nonatomic, strong) id realCaps;
@end

@implementation TVHapticDeviceCapabilityProxy
- (BOOL)supportsHaptics {
  if (findHapticController()) return YES;
  if (self.realCaps && [self.realCaps respondsToSelector:@selector(supportsHaptics)]) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(self.realCaps, @selector(supportsHaptics));
  }
  return NO;
}
- (BOOL)supportsAudio {
  if (self.realCaps && [self.realCaps respondsToSelector:@selector(supportsAudio)]) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(self.realCaps, @selector(supportsAudio));
  }
  return YES;
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
  return self.realCaps;
}
@end

// ============================================================================
// TVHapticEngineProxy: Safe CHHapticEngine stand-in that binds lazily to
// whatever GCController is connected and replays CoreHaptics patterns on it.
// ============================================================================

@interface TVHapticEngineProxy : NSObject
@property (nonatomic, strong) id backingEngine;
@property (nonatomic, strong) id backingController;
@property (nonatomic, copy) void (^savedStoppedHandler)(NSInteger reason);
@property (nonatomic, copy) void (^savedResetHandler)(void);
@property (nonatomic, assign) BOOL playsHapticsOnly;
@property (nonatomic, assign) BOOL isMutedForAudio;
@property (nonatomic, assign) BOOL isMutedForHaptics;
@property (nonatomic, assign) BOOL autoShutdownEnabled;
@property (nonatomic, assign) BOOL wantStarted;
@end

@implementation TVHapticEngineProxy

- (id)ensureBackingEngine {
  id ctrl = findHapticController();
  if (!ctrl) return self.backingEngine;
  if (ctrl != self.backingController || !self.backingEngine) {
    id eng = createControllerHapticEngine(ctrl);
    if (eng) {
      self.backingController = ctrl;
      self.backingEngine = eng;
      @try {
        [eng setValue:@(self.playsHapticsOnly) forKey:@"playsHapticsOnly"];
        [eng setValue:@(self.autoShutdownEnabled) forKey:@"autoShutdownEnabled"];
        if (self.savedStoppedHandler) [eng setValue:self.savedStoppedHandler forKey:@"stoppedHandler"];
        if (self.savedResetHandler) [eng setValue:self.savedResetHandler forKey:@"resetHandler"];
      } @catch (__unused NSException *e) {}
      if (self.wantStarted) {
        ensureEngineStarted(eng);
      }
    }
  }
  return self.backingEngine;
}

- (double)currentTime {
  id eng = [self ensureBackingEngine];
  if (eng && [eng respondsToSelector:@selector(currentTime)]) {
    return ((double (*)(id, SEL))objc_msgSend)(eng, @selector(currentTime));
  }
  return 0.0;
}

- (void)setStoppedHandler:(void (^)(NSInteger))stoppedHandler {
  _savedStoppedHandler = [stoppedHandler copy];
  if (self.backingEngine) {
    @try { [self.backingEngine setValue:_savedStoppedHandler forKey:@"stoppedHandler"]; } @catch (__unused NSException *e) {}
  }
}

- (void (^)(NSInteger))stoppedHandler {
  return _savedStoppedHandler;
}

- (void)setResetHandler:(void (^)(void))resetHandler {
  _savedResetHandler = [resetHandler copy];
  if (self.backingEngine) {
    @try { [self.backingEngine setValue:_savedResetHandler forKey:@"resetHandler"]; } @catch (__unused NSException *e) {}
  }
}

- (void (^)(void))resetHandler {
  return _savedResetHandler;
}

- (BOOL)startAndReturnError:(NSError **)outError {
  self.wantStarted = YES;
  id eng = [self ensureBackingEngine];
  if (eng) {
    return ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(eng, sel_registerName("startAndReturnError:"), outError);
  }
  return YES;
}

- (void)startWithCompletionHandler:(void (^)(NSError * _Nullable))completionHandler {
  self.wantStarted = YES;
  id eng = [self ensureBackingEngine];
  if (eng) {
    ((void (*)(id, SEL, id))objc_msgSend)(eng, sel_registerName("startWithCompletionHandler:"), completionHandler);
    return;
  }
  if (completionHandler) completionHandler(nil);
}

- (void)stopWithCompletionHandler:(void (^)(NSError * _Nullable))completionHandler {
  self.wantStarted = NO;
  if (self.backingEngine) {
    ((void (*)(id, SEL, id))objc_msgSend)(self.backingEngine, sel_registerName("stopWithCompletionHandler:"), completionHandler);
    return;
  }
  if (completionHandler) completionHandler(nil);
}

- (void)notifyWhenPlayersFinished:(NSInteger (^)(NSError * _Nullable))finishedHandler {
  if (self.backingEngine) {
    ((void (*)(id, SEL, id))objc_msgSend)(self.backingEngine, sel_registerName("notifyWhenPlayersFinished:"), finishedHandler);
  } else if (finishedHandler) {
    finishedHandler(nil);
  }
}

- (id)createPlayerWithPattern:(id)pattern error:(NSError **)outError {
  id eng = [self ensureBackingEngine];
  if (!eng) return nil;
  if (self.wantStarted) ensureEngineStarted(eng);
  id player = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
      eng, sel_registerName("createPlayerWithPattern:error:"), pattern, outError);
  if (player) {
    hapLog("Forwarded CHHapticPattern player -> GCController engine!");
  }
  return player;
}

- (id)createAdvancedPlayerWithPattern:(id)pattern error:(NSError **)outError {
  id eng = [self ensureBackingEngine];
  if (!eng) return nil;
  if (self.wantStarted) ensureEngineStarted(eng);
  return ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
      eng, sel_registerName("createAdvancedPlayerWithPattern:error:"), pattern, outError);
}

- (BOOL)playPatternFromURL:(NSURL *)fileURL error:(NSError **)outError {
  id eng = [self ensureBackingEngine];
  if (!eng) return YES;
  return ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
      eng, sel_registerName("playPatternFromURL:error:"), fileURL, outError);
}

- (BOOL)playPatternFromData:(NSData *)data error:(NSError **)outError {
  id eng = [self ensureBackingEngine];
  if (!eng) return YES;
  return ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
      eng, sel_registerName("playPatternFromData:error:"), data, outError);
}

- (NSUInteger)registerAudioResource:(NSURL *)resourceURL options:(NSDictionary *)options error:(NSError **)outError {
  id eng = [self ensureBackingEngine];
  if (eng) {
    return ((NSUInteger (*)(id, SEL, id, id, NSError **))objc_msgSend)(
        eng, sel_registerName("registerAudioResource:options:error:"), resourceURL, options, outError);
  }
  return 0;
}

- (BOOL)unregisterAudioResource:(NSUInteger)resourceID error:(NSError **)outError {
  if (self.backingEngine) {
    return ((BOOL (*)(id, SEL, NSUInteger, NSError **))objc_msgSend)(
        self.backingEngine, sel_registerName("unregisterAudioResource:error:"), resourceID, outError);
  }
  return YES;
}

- (BOOL)isKindOfClass:(Class)aClass {
  Class chCls = objc_getClass("CHHapticEngine");
  if (chCls && aClass == chCls) return YES;
  return [super isKindOfClass:aClass];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
  return [self ensureBackingEngine];
}

@end

// ============================================================================
// CoreHaptics CHHapticEngine hooks
// ============================================================================

static id (*g_origCapabilities)(id, SEL) = NULL;
static id hook_capabilitiesForHardware(id self, SEL _cmd) {
  id realCaps = g_origCapabilities ? g_origCapabilities(self, _cmd) : nil;
  TVHapticDeviceCapabilityProxy *proxy = [[TVHapticDeviceCapabilityProxy alloc] init];
  proxy.realCaps = realCaps;
  return proxy;
}

static id (*g_origCHInit)(__attribute__((ns_consumed)) id, SEL, NSError **) __attribute__((ns_returns_retained)) = NULL;
static id hook_CHInitAndReturnError(__attribute__((ns_consumed)) id self, SEL _cmd, NSError **outError) __attribute__((ns_returns_retained));
static id hook_CHInitAndReturnError(__attribute__((ns_consumed)) id self, SEL _cmd, NSError **outError) {
  if (g_inCreateControllerEngine) {
    return g_origCHInit ? g_origCHInit(self, _cmd, outError) : nil;
  }
  // Try native init first; if it fails (Apple TV has no internal Taptic Engine), return our GCController proxy!
  NSError *localErr = nil;
  id native = g_origCHInit ? g_origCHInit(self, _cmd, &localErr) : nil;
  if (native) return native;

  hapLog("CHHapticEngine initAndReturnError failed on tvOS (%s) -> bridging to GCController.haptics!",
         localErr.localizedDescription.UTF8String ?: "unsupported");
  if (outError) *outError = nil;
  TVHapticEngineProxy *proxy = [[TVHapticEngineProxy alloc] init];
  [proxy ensureBackingEngine];
  return proxy;
}

static id (*g_origCHInitWithSession)(__attribute__((ns_consumed)) id, SEL, id, NSError **) __attribute__((ns_returns_retained)) = NULL;
static id hook_CHInitWithAudioSession(__attribute__((ns_consumed)) id self, SEL _cmd, id session, NSError **outError) __attribute__((ns_returns_retained));
static id hook_CHInitWithAudioSession(__attribute__((ns_consumed)) id self, SEL _cmd, id session, NSError **outError) {
  if (g_inCreateControllerEngine) {
    return g_origCHInitWithSession ? g_origCHInitWithSession(self, _cmd, session, outError) : nil;
  }
  NSError *localErr = nil;
  id native = g_origCHInitWithSession ? g_origCHInitWithSession(self, _cmd, session, &localErr) : nil;
  if (native) return native;

  hapLog("CHHapticEngine initWithAudioSession failed on tvOS -> bridging to GCController.haptics!");
  if (outError) *outError = nil;
  TVHapticEngineProxy *proxy = [[TVHapticEngineProxy alloc] init];
  [proxy ensureBackingEngine];
  return proxy;
}

// ============================================================================
// UIFeedbackGenerator shims -> GCController rumble
// ============================================================================

@interface _TVFeedbackGenBase : NSObject
- (void)prepare;
@end
@implementation _TVFeedbackGenBase
- (void)prepare { sharedControllerEngine(); }
@end

static id impactInitWithStyle(__attribute__((ns_consumed)) id self, SEL _cmd, NSInteger style) __attribute__((ns_returns_retained));
static id impactInitWithStyle(__attribute__((ns_consumed)) id self, SEL _cmd, NSInteger style) {
  self = [self init];
  if (self) objc_setAssociatedObject(self, "style", @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return self;
}

static void impactOccurredWithIntensity(id self, SEL _cmd, CGFloat intensity) {
  NSInteger style = [objc_getAssociatedObject(self, "style") integerValue];
  float baseSharp = 0.55f;
  switch (style) {
    case 0: baseSharp = 0.70f; break; // Light
    case 1: baseSharp = 0.55f; break; // Medium
    case 2: baseSharp = 0.35f; break; // Heavy
    case 3: baseSharp = 0.25f; break; // Soft
    case 4: baseSharp = 0.90f; break; // Rigid
  }
  float clamped = (float)MIN(MAX(intensity, 0.1), 1.0);
  playSimpleRumble(clamped, baseSharp, 0.0);
}

static void impactOccurred(id self, SEL _cmd) {
  NSInteger style = [objc_getAssociatedObject(self, "style") integerValue];
  float intensity = 0.65f;
  switch (style) {
    case 0: intensity = 0.40f; break;
    case 1: intensity = 0.68f; break;
    case 2: intensity = 0.95f; break;
    case 3: intensity = 0.45f; break;
    case 4: intensity = 0.85f; break;
  }
  impactOccurredWithIntensity(self, _cmd, intensity);
}

static void notificationOccurred(id self, SEL _cmd, NSInteger type) {
  NSMutableArray *ev = [NSMutableArray array];
  if (type == 0) { // Success
    id e1 = makeHapticEvent(NO, 0.55f, 0.75f, 0.0, 0.0);
    id e2 = makeHapticEvent(NO, 0.90f, 0.85f, 0.10, 0.0);
    if (e1) [ev addObject:e1];
    if (e2) [ev addObject:e2];
  } else if (type == 1) { // Warning
    id e1 = makeHapticEvent(NO, 0.80f, 0.55f, 0.0, 0.0);
    id e2 = makeHapticEvent(NO, 0.55f, 0.45f, 0.14, 0.0);
    if (e1) [ev addObject:e1];
    if (e2) [ev addObject:e2];
  } else { // Error
    id e1 = makeHapticEvent(NO, 0.85f, 0.70f, 0.0, 0.0);
    id e2 = makeHapticEvent(NO, 0.85f, 0.70f, 0.10, 0.0);
    id e3 = makeHapticEvent(NO, 1.00f, 0.50f, 0.22, 0.0);
    if (e1) [ev addObject:e1];
    if (e2) [ev addObject:e2];
    if (e3) [ev addObject:e3];
  }
  playControllerPatternEvents(ev);
}

static void selectionChanged(id self, SEL _cmd) {
  playSimpleRumble(0.32f, 0.80f, 0.0);
}

static void registerFeedbackGenerators(void) {
  if (!objc_getClass("UIImpactFeedbackGenerator")) {
    Class c = objc_allocateClassPair([_TVFeedbackGenBase class], "UIImpactFeedbackGenerator", 0);
    class_addMethod(c, sel_registerName("initWithStyle:"), (IMP)impactInitWithStyle, "@@:q");
    class_addMethod(c, sel_registerName("impactOccurred"), (IMP)impactOccurred, "v@:");
    class_addMethod(c, sel_registerName("impactOccurredWithIntensity:"), (IMP)impactOccurredWithIntensity, "v@:d");
    objc_registerClassPair(c);
  }
  if (!objc_getClass("UINotificationFeedbackGenerator")) {
    Class c = objc_allocateClassPair([_TVFeedbackGenBase class], "UINotificationFeedbackGenerator", 0);
    class_addMethod(c, sel_registerName("notificationOccurred:"), (IMP)notificationOccurred, "v@:q");
    objc_registerClassPair(c);
  }
  if (!objc_getClass("UISelectionFeedbackGenerator")) {
    Class c = objc_allocateClassPair([_TVFeedbackGenBase class], "UISelectionFeedbackGenerator", 0);
    class_addMethod(c, sel_registerName("selectionChanged"), (IMP)selectionChanged, "v@:");
    objc_registerClassPair(c);
  }
}

// ============================================================================
// AudioServicesPlaySystemSound / Vibrate interposition -> GCController rumble
// ============================================================================

static BOOL handleHapticSystemSoundID(SystemSoundID soundID) {
  if (soundID == 4095 /* kSystemSoundID_Vibrate */) {
    playSimpleRumble(0.85f, 0.45f, 0.25);
    return YES;
  } else if (soundID == 1519 /* peek */) {
    playSimpleRumble(0.45f, 0.75f, 0.0);
    return YES;
  } else if (soundID == 1520 /* pop */) {
    playSimpleRumble(0.80f, 0.85f, 0.0);
    return YES;
  } else if (soundID == 1521 /* nope */) {
    notificationOccurred(nil, NULL, 2);
    return YES;
  }
  return NO;
}

static void my_AudioServicesPlaySystemSound(SystemSoundID inSystemSoundID) {
  if (handleHapticSystemSoundID(inSystemSoundID)) return;
  AudioServicesPlaySystemSound(inSystemSoundID);
}
DYLD_INTERPOSE(my_AudioServicesPlaySystemSound, AudioServicesPlaySystemSound)

static void my_AudioServicesPlayAlertSound(SystemSoundID inSystemSoundID) {
  if (handleHapticSystemSoundID(inSystemSoundID)) return;
  AudioServicesPlayAlertSound(inSystemSoundID);
}
DYLD_INTERPOSE(my_AudioServicesPlayAlertSound, AudioServicesPlayAlertSound)

__attribute__((constructor))
static void installHapticsBridge(void) {
  dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_NOW);
  dlopen("/System/Library/Frameworks/CoreHaptics.framework/CoreHaptics", RTLD_NOW);

  registerFeedbackGenerators();

  Class chCls = objc_getClass("CHHapticEngine");
  if (chCls) {
    Method capM = class_getClassMethod(chCls, sel_registerName("capabilitiesForHardware"));
    if (capM) g_origCapabilities = (id (*)(id, SEL))method_setImplementation(capM, (IMP)hook_capabilitiesForHardware);

    Method initM = class_getInstanceMethod(chCls, sel_registerName("initAndReturnError:"));
    if (initM) g_origCHInit = (typeof(g_origCHInit))method_setImplementation(initM, (IMP)hook_CHInitAndReturnError);

    Method initSessM = class_getInstanceMethod(chCls, sel_registerName("initWithAudioSession:error:"));
    if (initSessM) g_origCHInitWithSession = (typeof(g_origCHInitWithSession))method_setImplementation(initSessM, (IMP)hook_CHInitWithAudioSession);

    hapLog("Installed CoreHaptics -> GCController.haptics bridge!");
  } else {
    hapLog("CoreHaptics unavailable on this tvOS version (feedback generators registered).");
  }

  [[NSNotificationCenter defaultCenter] addObserverForName:@"GCControllerDidDisconnectNotification"
                                                    object:nil
                                                     queue:nil
                                                usingBlock:^(NSNotification *note) {
    @synchronized([NSObject class]) {
      if (note.object == g_cachedController) {
        g_cachedController = nil;
        g_cachedEngine = nil;
        g_cachedEngineStarted = NO;
      }
    }
  }];
}

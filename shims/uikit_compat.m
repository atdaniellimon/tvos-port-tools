#import <Foundation/Foundation.h>

@interface UIPointerInteraction : NSObject
@property (nonatomic, weak) id view;
- (instancetype)initWithDelegate:(id)delegate;
- (void)willMoveToView:(id)view;
- (void)didMoveToView:(id)view;
- (void)invalidate;
@end
@implementation UIPointerInteraction
- (instancetype)initWithDelegate:(id)delegate { return [super init]; }
- (void)willMoveToView:(id)view {}
- (void)didMoveToView:(id)view { _view = view; }
- (void)invalidate {}
@end

@interface UIPointerStyle : NSObject
@end
@implementation UIPointerStyle
@end

@interface UIPointerRegion : NSObject
@end
@implementation UIPointerRegion
@end

@interface UIPointerShape : NSObject
@end
@implementation UIPointerShape
@end

#import <UIKit/UIKit.h>

@interface UIHoverGestureRecognizer : UIGestureRecognizer @end
@implementation UIHoverGestureRecognizer @end

#import <objc/runtime.h>
static void _noop_appearance(id self, SEL _cmd, id appearance) {}
__attribute__((constructor)) static void _patchNavBarAppearance(void) {
    Class cls = NSClassFromString(@"UINavigationBar");
    if (!cls) return;
    SEL sels[] = {
        @selector(setScrollEdgeAppearance:),
        @selector(setStandardAppearance:),
        @selector(setCompactAppearance:),
        @selector(setCompactScrollEdgeAppearance:),
    };
    for (int i = 0; i < 4; i++) {
        Method m = class_getInstanceMethod(cls, sels[i]);
        if (m) method_setImplementation(m, (IMP)_noop_appearance);
    }
}

static IMP _orig_dnrs = NULL;
static void _log_dnrs(id self, SEL _cmd, SEL aSelector) {
    NSString *msg = [NSString stringWithFormat:@"UNRECOGNIZED: -[%@ %@]\n", NSStringFromClass([self class]), NSStringFromSelector(aSelector)];
    [msg writeToFile:@"/tmp/roblox_unrecognized.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
    ((void(*)(id, SEL, SEL))_orig_dnrs)(self, _cmd, aSelector);
}
__attribute__((constructor)) static void _patchDNRS(void) {
    Method m = class_getInstanceMethod([NSObject class], @selector(doesNotRecognizeSelector:));
    if (m) _orig_dnrs = method_setImplementation(m, (IMP)_log_dnrs);
}

#import <objc/message.h>
static void _as_performRequestsWithOptions(id self, SEL _cmd, NSUInteger options) {
    if ([self respondsToSelector:@selector(performRequests)]) {
        ((void(*)(id, SEL))objc_msgSend)(self, @selector(performRequests));
    }
}
__attribute__((constructor)) static void _patchASAuthController(void) {
    Class cls = NSClassFromString(@"ASAuthorizationController");
    if (cls && !class_respondsToSelector(cls, @selector(performRequestsWithOptions:))) {
        class_addMethod(cls, @selector(performRequestsWithOptions:), (IMP)_as_performRequestsWithOptions, "v@:Q");
    }
}

static void _noop_undefinedKey(id self, SEL _cmd, id value, NSString *key) {
    NSLog(@"[ios2tvos] Ignored setValue:forUndefinedKey: %@ on %@", key, NSStringFromClass([self class]));
}
__attribute__((constructor)) static void _patchUndefinedKey(void) {
    Method m = class_getInstanceMethod([NSObject class], @selector(setValue:forUndefinedKey:));
    if (m) method_setImplementation(m, (IMP)_noop_undefinedKey);
}

static id _nsstring_objectForKey(id self, SEL _cmd, id key) { return nil; }
__attribute__((constructor)) static void _patchNSStringObjectForKey(void) {
    Class cls = [NSString class];
    if (cls && !class_respondsToSelector(cls, @selector(objectForKey:))) {
        class_addMethod(cls, @selector(objectForKey:), (IMP)_nsstring_objectForKey, "@@:@");
    }
}

static void (*g_origMakeKeyAndVisible)(UIWindow *, SEL) = NULL;
static void _hook_makeKeyAndVisible(UIWindow *self, SEL _cmd) {
    if (g_origMakeKeyAndVisible) g_origMakeKeyAndVisible(self, _cmd);
    self.bounds = CGRectMake(0, 0, 1280, 720);
    self.center = CGPointMake(960, 540);
    self.transform = CGAffineTransformMakeScale(1.5, 1.5);
}
__attribute__((constructor)) static void _patchWindowScale(void) {
    Method m = class_getInstanceMethod([UIWindow class], @selector(makeKeyAndVisible));
    if (m) g_origMakeKeyAndVisible = (void *)method_setImplementation(m, (IMP)_hook_makeKeyAndVisible);
}

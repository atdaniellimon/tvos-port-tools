#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdarg.h>

static void kbLog(const char *fmt, ...) {
  char msg[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);

  static char logPath[1024] = {0};
  if (!logPath[0]) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs) {
      strlcpy(logPath, [docs stringByAppendingPathComponent:@"ios2tvos_kb.log"].UTF8String, sizeof(logPath));
    }
  }
  const char *paths[2] = { logPath[0] ? logPath : NULL, "/tmp/mc_kb.log" };
  for (int i = 0; i < 2; i++) {
    if (!paths[i]) continue;
    FILE *f = fopen(paths[i], "a");
    if (f) {
      fprintf(f, "[KB] %s\n", msg);
      fclose(f);
    }
  }
  NSLog(@"[ios2tvos-kb] %s", msg);
}

static const void *kTVOwnTextFieldKey = &kTVOwnTextFieldKey;
static BOOL g_kbModalActive = NO;
static BOOL g_bypassResponderHook = NO;
static __weak UIViewController *g_activeKBVC = nil;

static UIWindow *kbFindKeyWindow(void) {
  UIApplication *app = [UIApplication sharedApplication];
  if ([app respondsToSelector:NSSelectorFromString(@"connectedScenes")]) {
    NSSet *scenes = [app valueForKey:@"connectedScenes"];
    Class wsCls = NSClassFromString(@"UIWindowScene");
    for (id scene in scenes) {
      if (wsCls && [scene isKindOfClass:wsCls]) {
        NSArray<UIWindow *> *wins = [scene valueForKey:@"windows"];
        for (UIWindow *w in wins) {
          if (w.isKeyWindow && w.rootViewController) return w;
        }
        if (wins.firstObject.rootViewController) return wins.firstObject;
      }
    }
  }
  for (UIWindow *w in app.windows) {
    if (w.isKeyWindow && w.rootViewController) return w;
  }
  return app.windows.firstObject;
}

static UIViewController *kbTopViewController(UIViewController *root) {
  UIViewController *vc = root;
  while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
    vc = vc.presentedViewController;
  }
  return vc;
}

// ============================================================================
// TVKeyboardInputViewController: Triggers native full-screen tvOS keyboard
// immediately via a visible focused UITextField becoming first responder.
// ============================================================================

@interface TVKeyboardInputViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, copy) NSString *promptTitle;
@property (nonatomic, copy) NSString *initialText;
@property (nonatomic, assign) BOOL isPassword;
@property (nonatomic, assign) UIKeyboardType kbType;
@property (nonatomic, assign) NSInteger maxLength;
@property (nonatomic, copy) void (^onChange)(NSString *text);
@property (nonatomic, copy) void (^onDone)(NSString *text);
@property (nonatomic, copy) void (^onCancel)(void);

@property (nonatomic, strong) UITextField *textField;
@property (nonatomic, assign) BOOL didTriggerKeyboard;
@property (nonatomic, assign) BOOL didSubmit;
@property (nonatomic, assign) BOOL finished;
@end

@implementation TVKeyboardInputViewController

+ (BOOL)isActive {
  return g_kbModalActive;
}

+ (void)presentWithTitle:(NSString *)title
             initialText:(NSString *)initialText
              isPassword:(BOOL)isPassword
            keyboardType:(UIKeyboardType)keyboardType
               maxLength:(NSInteger)maxLength
                onChange:(void (^)(NSString *text))onChange
                  onDone:(void (^)(NSString *text))onDone
                onCancel:(void (^)(void))onCancel {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (g_kbModalActive && g_activeKBVC) {
      kbLog("Keyboard modal already active, ignoring duplicate request");
      return;
    }
    UIWindow *win = kbFindKeyWindow();
    UIViewController *presenter = win ? kbTopViewController(win.rootViewController) : nil;
    if (!presenter) {
      kbLog("ERROR: No presenter view controller for TVKeyboardInputViewController");
      if (onCancel) onCancel();
      return;
    }
    if ([presenter isKindOfClass:[TVKeyboardInputViewController class]]) return;

    TVKeyboardInputViewController *vc = [[TVKeyboardInputViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    vc.promptTitle = title ?: @"Enter Text";
    vc.initialText = initialText ?: @"";
    vc.isPassword = isPassword;
    vc.kbType = keyboardType;
    vc.maxLength = maxLength;
    vc.onChange = onChange;
    vc.onDone = onDone;
    vc.onCancel = onCancel;

    g_kbModalActive = YES;
    g_activeKBVC = vc;
    kbLog("Presenting native tvOS keyboard: title='%s' password=%d kbType=%ld maxLen=%ld",
          vc.promptTitle.UTF8String, (int)isPassword, (long)keyboardType, (long)maxLength);
    [presenter presentViewController:vc animated:NO completion:nil];
  });
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.65];

  CGFloat W = self.view.bounds.size.width;
  CGFloat H = self.view.bounds.size.height;

  CGFloat fieldW = MIN(W - 240.0, 960.0);
  UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectMake((W - fieldW) * 0.5, H * 0.28 - 64.0, fieldW, 48.0)];
  titleLbl.text = self.promptTitle;
  titleLbl.textColor = [UIColor whiteColor];
  titleLbl.font = [UIFont systemFontOfSize:34 weight:UIFontWeightSemibold];
  titleLbl.textAlignment = NSTextAlignmentCenter;
  titleLbl.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
  [self.view addSubview:titleLbl];

  UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake((W - fieldW) * 0.5, H * 0.28, fieldW, 74.0)];
  objc_setAssociatedObject(tf, kTVOwnTextFieldKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  tf.text = self.initialText;
  tf.placeholder = self.promptTitle;
  tf.secureTextEntry = self.isPassword;
  tf.keyboardType = self.kbType;
  tf.autocorrectionType = UITextAutocorrectionTypeNo;
  tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
  tf.returnKeyType = UIReturnKeyDone;
  tf.borderStyle = UITextBorderStyleRoundedRect;
  tf.font = [UIFont systemFontOfSize:32];
  tf.delegate = self;
  tf.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
  [tf addTarget:self action:@selector(handleTextChanged:) forControlEvents:UIControlEventEditingChanged];
  [self.view addSubview:tf];
  self.textField = tf;
}

- (NSArray<id<UIFocusEnvironment>> *)preferredFocusEnvironments {
  return self.textField ? @[self.textField] : @[];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  if (!self.didTriggerKeyboard && self.textField) {
    self.didTriggerKeyboard = YES;
    // Immediately focus and becomeFirstResponder so tvOS launches its native full-screen keyboard.
    [self setNeedsFocusUpdate];
    [self updateFocusIfNeeded];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self.finished && self.textField) {
        g_bypassResponderHook = YES;
        BOOL ok = [self.textField becomeFirstResponder];
        g_bypassResponderHook = NO;
        kbLog("textField becomeFirstResponder -> %d", (int)ok);
      }
    });
  }
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  if (g_activeKBVC == self) {
    g_activeKBVC = nil;
    g_kbModalActive = NO;
  }
}

- (void)dealloc {
  if (g_activeKBVC == self) {
    g_activeKBVC = nil;
    g_kbModalActive = NO;
  }
}

- (void)finishSubmitted:(BOOL)submitted {
  if (self.finished) return;
  self.finished = YES;

  NSString *finalText = self.textField.text ?: @"";
  void (^doneCb)(NSString *) = self.onDone;
  void (^cancelCb)(void) = self.onCancel;
  self.onChange = nil;
  self.onDone = nil;
  self.onCancel = nil;

  kbLog("Keyboard modal finished submitted=%d len=%lu", (int)submitted, (unsigned long)finalText.length);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (g_activeKBVC == self) {
      g_activeKBVC = nil;
      g_kbModalActive = NO;
    }
    UIViewController *presenting = self.presentingViewController;
    [self dismissViewControllerAnimated:NO completion:^{
      if (submitted) {
        if (doneCb) doneCb(finalText);
      } else {
        if (cancelCb) cancelCb();
      }
    }];
    // If already dismissed by UIKit, still invoke callbacks.
    if (!presenting) {
      if (submitted) {
        if (doneCb) doneCb(finalText);
      } else {
        if (cancelCb) cancelCb();
      }
    }
  });
}

- (void)handleTextChanged:(UITextField *)tf {
  NSString *txt = tf.text ?: @"";
  if (self.maxLength > 0 && (NSInteger)txt.length > self.maxLength) {
    txt = [txt substringToIndex:(NSUInteger)self.maxLength];
    tf.text = txt;
  }
  if (self.onChange) self.onChange(txt);
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
  if (self.maxLength <= 0) return YES;
  NSString *cur = textField.text ?: @"";
  NSString *next = [cur stringByReplacingCharactersInRange:range withString:string ?: @""];
  return (NSInteger)next.length <= self.maxLength;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
  self.didSubmit = YES;
  [textField resignFirstResponder];
  [self finishSubmitted:YES];
  return YES;
}

- (void)textFieldDidEndEditing:(UITextField *)textField reason:(UITextFieldDidEndEditingReason)reason {
  if (!self.finished) {
    // On tvOS, pressing Done/Commit sets reason == UITextFieldDidEndEditingReasonCommitted.
    BOOL committed = self.didSubmit || (reason == UITextFieldDidEndEditingReasonCommitted);
    [self finishSubmitted:committed];
  }
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
  for (UIPress *p in presses) {
    if (p.type == UIPressTypeMenu) {
      [self finishSubmitted:NO];
      return;
    }
  }
  [super pressesBegan:presses withEvent:event];
}

@end

// ============================================================================
// Global UITextView / UITextField becomeFirstResponder hooks for iOS games
// (e.g. Minecraft's ShowKeyboardView UITextView subclass).
// ============================================================================

static BOOL isInsideSystemInputUI(UIView *view) {
  if (!view) return NO;
  if (objc_getAssociatedObject(view, kTVOwnTextFieldKey)) return YES;
  UIResponder *r = view;
  while (r) {
    const char *cname = object_getClassName(r);
    if (cname && (strstr(cname, "UIAlertController") ||
                  strstr(cname, "UISystemInputViewController") ||
                  strstr(cname, "UISystemKeyboard") ||
                  strstr(cname, "TVKeyboardInputViewController") ||
                  strstr(cname, "UIKeyboard"))) {
      return YES;
    }
    r = [r nextResponder];
  }
  return NO;
}

static BOOL shouldInterceptTextInput(UIView *view, BOOL isTextView) {
  if (g_bypassResponderHook || g_kbModalActive) return NO;
  if (isInsideSystemInputUI(view)) return NO;

  // UITextView on tvOS has no native editable soft keyboard support in ported iOS games.
  if (isTextView) return YES;

  // For UITextField, only intercept hidden/offscreen/tiny inputs (common in iOS game engines).
  // Visible, properly sized UITextFields inside tvOS UI work natively via focus.
  if (view.hidden || view.alpha < 0.05 || !view.window) return YES;
  CGRect winRect = [view convertRect:view.bounds toView:view.window];
  if (winRect.size.width < 12.0 || winRect.size.height < 12.0) return YES;
  if (!CGRectIntersectsRect(view.window.bounds, winRect)) return YES;
  return NO;
}

static void syncTextViewUpdate(UITextView *tv, NSString *newText) {
  NSString *oldText = tv.text ?: @"";
  if ([oldText isEqualToString:newText ?: @""]) return;
  id del = tv.delegate;
  if (del && [del respondsToSelector:@selector(textView:shouldChangeTextInRange:replacementText:)]) {
    BOOL allow = ((BOOL (*)(id, SEL, id, NSRange, id))objc_msgSend)(
        del, @selector(textView:shouldChangeTextInRange:replacementText:),
        tv, NSMakeRange(0, oldText.length), newText ?: @"");
    if (!allow) return;
  }
  tv.text = newText ?: @"";
  if (del && [del respondsToSelector:@selector(textViewDidChange:)]) {
    ((void (*)(id, SEL, id))objc_msgSend)(del, @selector(textViewDidChange:), tv);
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextViewTextDidChangeNotification object:tv];
}

static void finishTextViewEditing(UITextView *tv, NSString *finalText, BOOL submitted) {
  if (finalText) syncTextViewUpdate(tv, finalText);
  id del = tv.delegate;
  if (submitted && del && [del respondsToSelector:@selector(textView:shouldChangeTextInRange:replacementText:)]) {
    NSUInteger len = tv.text.length;
    ((BOOL (*)(id, SEL, id, NSRange, id))objc_msgSend)(
        del, @selector(textView:shouldChangeTextInRange:replacementText:),
        tv, NSMakeRange(len, 0), @"\n");
  }
  if (del && [del respondsToSelector:@selector(textViewDidEndEditing:)]) {
    ((void (*)(id, SEL, id))objc_msgSend)(del, @selector(textViewDidEndEditing:), tv);
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextViewTextDidEndEditingNotification object:tv];
  [tv resignFirstResponder];
}

static void syncTextFieldUpdate(UITextField *tf, NSString *newText) {
  NSString *oldText = tf.text ?: @"";
  if ([oldText isEqualToString:newText ?: @""]) return;
  id del = tf.delegate;
  if (del && [del respondsToSelector:@selector(textField:shouldChangeCharactersInRange:replacementString:)]) {
    BOOL allow = ((BOOL (*)(id, SEL, id, NSRange, id))objc_msgSend)(
        del, @selector(textField:shouldChangeCharactersInRange:replacementString:),
        tf, NSMakeRange(0, oldText.length), newText ?: @"");
    if (!allow) return;
  }
  tf.text = newText ?: @"";
  [tf sendActionsForControlEvents:UIControlEventEditingChanged];
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextFieldTextDidChangeNotification object:tf];
}

static void finishTextFieldEditing(UITextField *tf, NSString *finalText, BOOL submitted) {
  if (finalText) syncTextFieldUpdate(tf, finalText);
  id del = tf.delegate;
  if (submitted && del && [del respondsToSelector:@selector(textFieldShouldReturn:)]) {
    ((BOOL (*)(id, SEL, id))objc_msgSend)(del, @selector(textFieldShouldReturn:), tf);
  }
  if (del && [del respondsToSelector:@selector(textFieldDidEndEditing:)]) {
    ((void (*)(id, SEL, id))objc_msgSend)(del, @selector(textFieldDidEndEditing:), tf);
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextFieldTextDidEndEditingNotification object:tf];
  [tf resignFirstResponder];
}

static BOOL (*g_origTVBecomeFR)(id, SEL) = NULL;
static BOOL hook_TVBecomeFR(UITextView *self, SEL _cmd) {
  if (!shouldInterceptTextInput(self, YES)) {
    return g_origTVBecomeFR ? g_origTVBecomeFR(self, _cmd) : NO;
  }
  kbLog("Intercepted UITextView(%s) becomeFirstResponder!", object_getClassName(self));

  __weak UITextView *weakTV = self;
  NSString *initial = self.text ?: @"";
  BOOL isPass = self.isSecureTextEntry;
  UIKeyboardType kbt = self.keyboardType;
  NSInteger maxLen = 0;
  @try {
    id ml = [self valueForKey:@"maxLength"];
    if ([ml respondsToSelector:@selector(integerValue)]) maxLen = [ml integerValue];
  } @catch (__unused NSException *e) {}

  id del = self.delegate;
  if (del && [del respondsToSelector:@selector(textViewDidBeginEditing:)]) {
    ((void (*)(id, SEL, id))objc_msgSend)(del, @selector(textViewDidBeginEditing:), self);
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextViewTextDidBeginEditingNotification object:self];

  [TVKeyboardInputViewController presentWithTitle:@"Enter Text"
                                      initialText:initial
                                       isPassword:isPass
                                     keyboardType:kbt
                                        maxLength:maxLen
                                         onChange:^(NSString *text) {
                                           UITextView *tv = weakTV;
                                           if (tv) syncTextViewUpdate(tv, text);
                                         }
                                           onDone:^(NSString *text) {
                                             UITextView *tv = weakTV;
                                             if (tv) finishTextViewEditing(tv, text, YES);
                                           }
                                         onCancel:^{
                                           UITextView *tv = weakTV;
                                           if (tv) finishTextViewEditing(tv, nil, NO);
                                         }];
  return YES;
}

static BOOL (*g_origTFBecomeFR)(id, SEL) = NULL;
static BOOL hook_TFBecomeFR(UITextField *self, SEL _cmd) {
  if (!shouldInterceptTextInput(self, NO)) {
    return g_origTFBecomeFR ? g_origTFBecomeFR(self, _cmd) : NO;
  }
  kbLog("Intercepted hidden UITextField(%s) becomeFirstResponder!", object_getClassName(self));

  __weak UITextField *weakTF = self;
  NSString *title = self.placeholder.length ? self.placeholder : @"Enter Text";
  NSString *initial = self.text ?: @"";
  BOOL isPass = self.isSecureTextEntry;
  UIKeyboardType kbt = self.keyboardType;

  id del = self.delegate;
  if (del && [del respondsToSelector:@selector(textFieldDidBeginEditing:)]) {
    ((void (*)(id, SEL, id))objc_msgSend)(del, @selector(textFieldDidBeginEditing:), self);
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:UITextFieldTextDidBeginEditingNotification object:self];

  [TVKeyboardInputViewController presentWithTitle:title
                                      initialText:initial
                                       isPassword:isPass
                                     keyboardType:kbt
                                        maxLength:0
                                         onChange:^(NSString *text) {
                                           UITextField *tf = weakTF;
                                           if (tf) syncTextFieldUpdate(tf, text);
                                         }
                                           onDone:^(NSString *text) {
                                             UITextField *tf = weakTF;
                                             if (tf) finishTextFieldEditing(tf, text, YES);
                                           }
                                         onCancel:^{
                                           UITextField *tf = weakTF;
                                           if (tf) finishTextFieldEditing(tf, nil, NO);
                                         }];
  return YES;
}

__attribute__((constructor))
static void installKeyboardCompatShims(void) {
  Class tvCls = [UITextView class];
  Method tvM = class_getInstanceMethod(tvCls, @selector(becomeFirstResponder));
  if (tvM) {
    // Only override on UITextView itself (not UIResponder) so other responders are untouched.
    IMP orig = method_getImplementation(tvM);
    g_origTVBecomeFR = (BOOL (*)(id, SEL))orig;
    class_replaceMethod(tvCls, @selector(becomeFirstResponder), (IMP)hook_TVBecomeFR, method_getTypeEncoding(tvM));
  }

  Class tfCls = [UITextField class];
  Method tfM = class_getInstanceMethod(tfCls, @selector(becomeFirstResponder));
  if (tfM) {
    IMP orig = method_getImplementation(tfM);
    g_origTFBecomeFR = (BOOL (*)(id, SEL))orig;
    class_replaceMethod(tfCls, @selector(becomeFirstResponder), (IMP)hook_TFBecomeFR, method_getTypeEncoding(tfM));
  }
  kbLog("Installed native tvOS keyboard shims (UITextView + hidden UITextField)");
}

static CFAbsoluteTime g_lastUserEventTime = 0;
static void (*g_origSendEvent)(UIApplication *, SEL, UIEvent *) = NULL;
static void hook_sendEvent(UIApplication *self, SEL _cmd, UIEvent *event) {
    if (event.type == UIEventTypePresses) {
        for (UIPress *pr in ((UIPressesEvent *)event).allPresses) {
            if (pr.type == UIPressTypeMenu) return;
        }
    }
    if (event.type == UIEventTypeTouches || event.type == UIEventTypePresses) {
        g_lastUserEventTime = CFAbsoluteTimeGetCurrent();
    }
    if (g_origSendEvent) g_origSendEvent(self, _cmd, event);
}
static BOOL (*g_origTFBecomeFR_gate)(UITextField *, SEL) = NULL;
static BOOL hook_TFBecomeFR_gate(UITextField *self, SEL _cmd) {
    if (CFAbsoluteTimeGetCurrent() - g_lastUserEventTime > 0.5) {
        return NO;
    }
    return g_origTFBecomeFR_gate ? g_origTFBecomeFR_gate(self, _cmd) : NO;
}
__attribute__((constructor)) static void _installUserTapGate(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Method se = class_getInstanceMethod([UIApplication class], @selector(sendEvent:));
        if (se) g_origSendEvent = (void *)method_setImplementation(se, (IMP)hook_sendEvent);
        Method tf = class_getInstanceMethod([UITextField class], @selector(becomeFirstResponder));
        if (tf) g_origTFBecomeFR_gate = (void *)method_setImplementation(tf, (IMP)hook_TFBecomeFR_gate);
    });
}

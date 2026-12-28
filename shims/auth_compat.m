#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdarg.h>

static void authLog(const char *fmt, ...) {
  static char logPath[1024] = {0};
  if (!logPath[0]) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs) {
      strlcpy(logPath, [docs stringByAppendingPathComponent:@"ios2tvos_auth.log"].UTF8String, sizeof(logPath));
    }
  }
  char msg[2048];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);

  const char *paths[2] = { logPath[0] ? logPath : NULL, "/tmp/mc_auth.log" };
  for (int i = 0; i < 2; i++) {
    if (!paths[i]) continue;
    FILE *f = fopen(paths[i], "a");
    if (f) {
      fprintf(f, "[AUTH] %s\n", msg);
      fclose(f);
    }
  }
  NSLog(@"[ios2tvos-auth] %s", msg);
}

static NSString *const kAuthErrorDomain = @"com.apple.AuthenticationServices.WebAuthenticationSession";
static const NSInteger kAuthErrorCanceled = 1;
static const NSInteger kAuthErrorPresentationFailed = 2;

static BOOL g_authModalActive = NO;
static NSInteger g_genericWebOverlayCount = 0;
static __weak UIViewController *g_activeAuthVC = nil;

BOOL ios2tvos_isAuthModalActive(void) {
  return g_authModalActive || (g_genericWebOverlayCount > 0);
}

static UIWindow *authFindKeyWindow(id anchor) {
  if (anchor && [anchor isKindOfClass:[UIWindow class]]) return (UIWindow *)anchor;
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

static UIViewController *authTopViewController(UIViewController *root) {
  UIViewController *vc = root;
  while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
    vc = vc.presentedViewController;
  }
  return vc;
}

static NSString *authDefaultUserAgent(void) {
  return @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
         @"AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";
}

// ============================================================================
// TVAuthFocusSinkView: Sole focusable view so tvOS Focus Engine never steals
// D-pad / Select presses for header buttons or underlying WKWebView views.
// ============================================================================

@interface TVAuthFocusSinkView : UIView
@end

@implementation TVAuthFocusSinkView
- (BOOL)canBecomeFocused {
  return YES;
}
@end

// ============================================================================
// TVWebAuthViewController: Full native hidden-WKWebView OAuth host for tvOS
// ============================================================================

@interface TVWebAuthViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSURL *initialURL;
@property (nonatomic, copy) NSString *callbackURLScheme;
@property (nonatomic, strong) id callbackMatcher; // ASWebAuthenticationSessionCallback on iOS 17.4+
@property (nonatomic, assign) BOOL ephemeral;
@property (nonatomic, copy) void (^completionHandler)(NSURL * _Nullable callbackURL, NSError * _Nullable error);
@property (nonatomic, assign) BOOL finished;

@property (nonatomic, strong) TVAuthFocusSinkView *focusSink;
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *backButton;
@property (nonatomic, strong) UILabel *reloadButton;
@property (nonatomic, strong) UILabel *modeButton;
@property (nonatomic, strong) UILabel *cancelButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *hintLabel;

@property (nonatomic, strong) UIView *webView; // Real WKWebView instance
@property (nonatomic, strong) UIView *cursorView;
@property (nonatomic, assign) CGPoint cursorPos;
@property (nonatomic, assign) BOOL scrollMode;
@property (nonatomic, assign) CGFloat moveDX;
@property (nonatomic, assign) CGFloat moveDY;
@property (nonatomic, strong) NSTimer *moveTimer;
@property (nonatomic, strong) NSTimer *gamepadTimer;
@property (nonatomic, assign) BOOL lastGamepadA;
@property (nonatomic, assign) BOOL lastGamepadB;
@property (nonatomic, assign) NSTimeInterval lastClickTime;
@end

@implementation TVWebAuthViewController

+ (BOOL)isActive {
  return g_authModalActive || (g_genericWebOverlayCount > 0);
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.11 alpha:1.0];
  self.scrollMode = NO;

  CGFloat W = self.view.bounds.size.width;
  CGFloat H = self.view.bounds.size.height;
  CGFloat headerH = 88.0;
  CGFloat hintH = 44.0;

  // --- Sole Focus Sink (prevents tvOS Focus Engine from jumping to buttons) ---
  self.focusSink = [[TVAuthFocusSinkView alloc] initWithFrame:self.view.bounds];
  self.focusSink.backgroundColor = [UIColor clearColor];
  self.focusSink.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:self.focusSink];

  // --- Header Bar (non-focusable UILabel pills driven exclusively by cursor) ---
  self.headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, headerH)];
  self.headerView.backgroundColor = [UIColor colorWithRed:0.12 green:0.14 blue:0.18 alpha:1.0];
  self.headerView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
  self.headerView.userInteractionEnabled = NO;
  [self.view addSubview:self.headerView];

  CGFloat bx = 36.0;
  self.backButton = [self makeHeaderPill:@"◀ Back" frame:CGRectMake(bx, 18, 136, 52)];
  [self.headerView addSubview:self.backButton];
  bx += 150.0;

  self.reloadButton = [self makeHeaderPill:@"↻ Reload" frame:CGRectMake(bx, 18, 152, 52)];
  [self.headerView addSubview:self.reloadButton];
  bx += 166.0;

  self.modeButton = [self makeHeaderPill:@"Pointer" frame:CGRectMake(bx, 18, 152, 52)];
  [self.headerView addSubview:self.modeButton];
  bx += 170.0;

  self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhite];
  self.spinner.color = [UIColor whiteColor];
  self.spinner.frame = CGRectMake(bx, 28, 32, 32);
  self.spinner.hidesWhenStopped = YES;
  [self.headerView addSubview:self.spinner];
  bx += 42.0;

  CGFloat cancelW = 152.0;
  self.cancelButton = [self makeHeaderPill:@"✕ Cancel" frame:CGRectMake(W - cancelW - 36.0, 18, cancelW, 52)];
  self.cancelButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
  [self.headerView addSubview:self.cancelButton];

  self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(bx, 18, W - bx - cancelW - 56.0, 52)];
  self.statusLabel.textColor = [UIColor colorWithWhite:0.88 alpha:1.0];
  self.statusLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightMedium];
  self.statusLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
  self.statusLabel.text = self.initialURL.host ?: @"Microsoft Sign In";
  self.statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
  [self.headerView addSubview:self.statusLabel];

  // --- Bottom Hint Bar ---
  self.hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, H - hintH, W, hintH)];
  self.hintLabel.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:1.0];
  self.hintLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
  self.hintLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightRegular];
  self.hintLabel.textAlignment = NSTextAlignmentCenter;
  self.hintLabel.text = @"D-Pad / Stick: Move   •   Select / A: Click or Type   •   Play/Pause: Scroll Mode   •   Menu / B: Cancel";
  self.hintLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
  [self.view addSubview:self.hintLabel];

  // --- Real hidden tvOS WKWebView ---
  CGRect webFrame = CGRectMake(0, headerH, W, H - headerH - hintH);
  [self setupWKWebViewWithFrame:webFrame];

  // Allow seamless cursor movement across the full screen (header + webview)
  self.cursorPos = CGPointMake(W * 0.5, headerH + (H - headerH - hintH) * 0.45);
  self.cursorView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
  self.cursorView.center = self.cursorPos;
  self.cursorView.backgroundColor = [UIColor colorWithRed:0.10 green:0.65 blue:1.0 alpha:0.92];
  self.cursorView.layer.cornerRadius = 13.0;
  self.cursorView.layer.borderWidth = 3.0;
  self.cursorView.layer.borderColor = [UIColor whiteColor].CGColor;
  self.cursorView.layer.shadowColor = [UIColor blackColor].CGColor;
  self.cursorView.layer.shadowOpacity = 0.7;
  self.cursorView.layer.shadowRadius = 4.0;
  self.cursorView.layer.shadowOffset = CGSizeMake(0, 2);
  self.cursorView.userInteractionEnabled = NO;
  [self.view addSubview:self.cursorView];

  // Trackpad pan for Siri Remote
  UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
  pan.delegate = self;
  [self.view addGestureRecognizer:pan];

  // Start optional GameController polling for left stick / dpad / A / B
  self.gamepadTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                       target:self
                                                     selector:@selector(pollGamepad)
                                                     userInfo:nil
                                                      repeats:YES];
}

- (UILabel *)makeHeaderPill:(NSString *)title frame:(CGRect)frame {
  UILabel *lbl = [[UILabel alloc] initWithFrame:frame];
  lbl.text = title;
  lbl.textAlignment = NSTextAlignmentCenter;
  lbl.font = [UIFont systemFontOfSize:22 weight:UIFontWeightSemibold];
  lbl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
  lbl.textColor = [UIColor whiteColor];
  lbl.layer.cornerRadius = 10.0;
  lbl.layer.masksToBounds = YES;
  lbl.userInteractionEnabled = NO;
  return lbl;
}

- (void)updateHeaderHoverHighlight {
  NSArray<UILabel *> *pills = @[self.backButton, self.reloadButton, self.modeButton, self.cancelButton];
  CGPoint hp = [self.view convertPoint:self.cursorPos toView:self.headerView];
  BOOL inHeader = CGRectContainsPoint(self.headerView.frame, self.cursorPos);
  for (UILabel *pill in pills) {
    if (!pill) continue;
    BOOL hovered = inHeader && CGRectContainsPoint(pill.frame, hp);
    pill.backgroundColor = hovered
        ? [UIColor colorWithRed:0.10 green:0.55 blue:0.95 alpha:0.92]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
  }
}

- (void)setupWKWebViewWithFrame:(CGRect)frame {
  dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);
  Class cfgCls = objc_getClass("WKWebViewConfiguration");
  Class wvCls = objc_getClass("WKWebView");
  Class storeCls = objc_getClass("WKWebsiteDataStore");
  if (!cfgCls || !wvCls) {
    authLog("ERROR: WKWebView unavailable on this tvOS version");
    UILabel *errLbl = [[UILabel alloc] initWithFrame:frame];
    errLbl.numberOfLines = 0;
    errLbl.textAlignment = NSTextAlignmentCenter;
    errLbl.textColor = [UIColor whiteColor];
    errLbl.font = [UIFont systemFontOfSize:28];
    errLbl.text = [NSString stringWithFormat:@"WebKit is not available on this tvOS version.\nOpen this URL in a browser:\n\n%@", self.initialURL.absoluteString];
    [self.view addSubview:errLbl];
    return;
  }

  id cfg = ((id (*)(id, SEL))objc_msgSend)((id)cfgCls, sel_registerName("new"));
  if (storeCls) {
    SEL storeSel = self.ephemeral ? sel_registerName("nonPersistentDataStore") : sel_registerName("defaultDataStore");
    if ([storeCls respondsToSelector:storeSel]) {
      id store = ((id (*)(id, SEL))objc_msgSend)((id)storeCls, storeSel);
      [cfg setValue:store forKey:@"websiteDataStore"];
    }
  }
  @try {
    [cfg setValue:@YES forKey:@"allowsInlineMediaPlayback"];
  } @catch (__unused NSException *ex) {}

  id wv = ((id (*)(id, SEL, CGRect, id))objc_msgSend)(
      ((id (*)(id, SEL))objc_msgSend)((id)wvCls, sel_registerName("alloc")),
      sel_registerName("initWithFrame:configuration:"),
      frame, cfg);
  if (!wv) {
    authLog("ERROR: WKWebView initWithFrame:configuration: returned nil");
    return;
  }

  self.webView = (UIView *)wv;
  self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  // Disable UIKit touch/focus hit-testing on WKWebView so tvOS Focus Engine never steals D-pad/Select.
  self.webView.userInteractionEnabled = NO;
  [self.view addSubview:self.webView];

  @try {
    [wv setValue:authDefaultUserAgent() forKey:@"customUserAgent"];
  } @catch (__unused NSException *ex) {}

  ((void (*)(id, SEL, id))objc_msgSend)(wv, sel_registerName("setNavigationDelegate:"), self);
  ((void (*)(id, SEL, id))objc_msgSend)(wv, sel_registerName("setUIDelegate:"), self);

  // Set reasonable viewport background while loading
  self.webView.backgroundColor = [UIColor whiteColor];
  self.webView.opaque = YES;

  // Hide native scrollbars / ensure full screen readability
  @try {
    UIScrollView *sv = [wv valueForKey:@"scrollView"];
    if ([sv isKindOfClass:[UIScrollView class]]) {
      sv.bounces = YES;
      sv.scrollEnabled = YES;
    }
  } @catch (__unused NSException *ex) {}

  if (self.initialURL) {
    [self.spinner startAnimating];
    NSURLRequest *req = [NSURLRequest requestWithURL:self.initialURL];
    authLog("WKWebView loading initial URL: %s (callbackScheme=%s)",
            self.initialURL.absoluteString.UTF8String,
            self.callbackURLScheme.UTF8String ?: "<callback>");
    ((id (*)(id, SEL, id))objc_msgSend)(wv, sel_registerName("loadRequest:"), req);
  }
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  g_authModalActive = YES;
  g_activeAuthVC = self;
  [self.view bringSubviewToFront:self.cursorView];
  [self setNeedsFocusUpdate];
  [self updateFocusIfNeeded];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [self stopTimers];
  if (g_activeAuthVC == self) {
    g_activeAuthVC = nil;
    g_authModalActive = NO;
  }
}

- (void)dealloc {
  [self stopTimers];
  if (g_activeAuthVC == self) {
    g_activeAuthVC = nil;
    g_authModalActive = NO;
  }
}

- (void)stopTimers {
  [self.moveTimer invalidate];
  self.moveTimer = nil;
  [self.gamepadTimer invalidate];
  self.gamepadTimer = nil;
}

- (void)finishWithURL:(NSURL *)url error:(NSError *)error {
  if (self.finished) return;
  self.finished = YES;
  [self stopTimers];

  void (^cb)(NSURL *, NSError *) = self.completionHandler;
  self.completionHandler = nil;

  authLog("Finishing auth modal url=%s err=%s",
          url ? url.absoluteString.UTF8String : "(null)",
          error ? error.localizedDescription.UTF8String : "(null)");

  dispatch_async(dispatch_get_main_queue(), ^{
    g_authModalActive = NO;
    if (g_activeAuthVC == self) g_activeAuthVC = nil;
    if (self.webView) {
      @try {
        ((void (*)(id, SEL))objc_msgSend)(self.webView, sel_registerName("stopLoading"));
        ((void (*)(id, SEL, id))objc_msgSend)(self.webView, sel_registerName("setNavigationDelegate:"), nil);
        ((void (*)(id, SEL, id))objc_msgSend)(self.webView, sel_registerName("setUIDelegate:"), nil);
      } @catch (__unused NSException *ex) {}
    }
    [self dismissViewControllerAnimated:YES completion:^{
      if (cb) cb(url, error);
    }];
  });
}

- (BOOL)matchesCallbackURL:(NSURL *)url {
  if (!url) return NO;
  if (self.callbackMatcher && [self.callbackMatcher respondsToSelector:sel_registerName("matchesURL:")]) {
    BOOL m = ((BOOL (*)(id, SEL, id))objc_msgSend)(self.callbackMatcher, sel_registerName("matchesURL:"), url);
    if (m) return YES;
  }
  if (self.callbackURLScheme.length > 0 && url.scheme.length > 0) {
    if ([url.scheme caseInsensitiveCompare:self.callbackURLScheme] == NSOrderedSame) {
      return YES;
    }
  }
  return NO;
}

- (void)updateHeaderStatus {
  if (!self.webView) return;
  @try {
    NSURL *u = [self.webView valueForKey:@"URL"];
    NSString *title = [self.webView valueForKey:@"title"];
    if (title.length > 0 && u.host.length > 0) {
      self.statusLabel.text = [NSString stringWithFormat:@"%@  —  %@", title, u.host];
    } else if (u.host.length > 0) {
      self.statusLabel.text = u.host;
    } else if (title.length > 0) {
      self.statusLabel.text = title;
    }
  } @catch (__unused NSException *ex) {}
}

// --- Header Actions ---

- (void)onBackTapped {
  if (!self.webView) return;
  @try {
    if ([[self.webView valueForKey:@"canGoBack"] boolValue]) {
      ((id (*)(id, SEL))objc_msgSend)(self.webView, sel_registerName("goBack"));
    }
  } @catch (__unused NSException *ex) {}
}

- (void)onReloadTapped {
  if (!self.webView) return;
  ((id (*)(id, SEL))objc_msgSend)(self.webView, sel_registerName("reload"));
}

- (void)onModeTapped {
  self.scrollMode = !self.scrollMode;
  self.modeButton.text = self.scrollMode ? @"Scroll" : @"Pointer";
  self.cursorView.backgroundColor = self.scrollMode
      ? [UIColor colorWithRed:1.0 green:0.65 blue:0.10 alpha:0.85]
      : [UIColor colorWithRed:0.10 green:0.65 blue:1.0 alpha:0.90];
}

- (void)onCancelTapped {
  NSError *err = [NSError errorWithDomain:kAuthErrorDomain
                                     code:kAuthErrorCanceled
                                 userInfo:@{ NSLocalizedDescriptionKey: @"The user canceled the authentication session." }];
  [self finishWithURL:nil error:err];
}

// --- Cursor & Scroll Navigation ---

- (void)moveCursorByDX:(CGFloat)dx dy:(CGFloat)dy {
  if (!self.webView) return;
  if (self.scrollMode) {
    [self scrollWebByDX:dx * 2.5 dy:dy * 2.5];
    return;
  }
  CGRect wf = self.webView.frame;
  CGFloat maxW = self.view.bounds.size.width;
  CGFloat maxH = wf.origin.y + wf.size.height;
  CGFloat nx = self.cursorPos.x + dx;
  CGFloat ny = self.cursorPos.y + dy;

  // Auto-scroll page when pushing cursor against bottom edge of the webview
  if (ny > maxH - 18.0) {
    [self scrollWebByDX:0 dy:28.0];
    ny = maxH - 18.0;
  }
  if (nx < 10.0) nx = 10.0;
  if (nx > maxW - 10.0) nx = maxW - 10.0;
  if (ny < 12.0) ny = 12.0;

  self.cursorPos = CGPointMake(nx, ny);
  self.cursorView.center = self.cursorPos;
  [self updateHeaderHoverHighlight];
}

- (void)scrollWebByDX:(CGFloat)dx dy:(CGFloat)dy {
  if (!self.webView) return;
  NSString *js = [NSString stringWithFormat:@"window.scrollBy(%d, %d);", (int)dx, (int)dy];
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      self.webView, sel_registerName("evaluateJavaScript:completionHandler:"), js, nil);
}

- (void)evalJS:(NSString *)js completion:(void (^)(id, NSError *))cb {
  if (!self.webView) {
    if (cb) cb(nil, nil);
    return;
  }
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      self.webView, sel_registerName("evaluateJavaScript:completionHandler:"), js, cb);
}

- (void)clickAtCursor {
  if (self.presentedViewController || self.finished) return;
  NSTimeInterval now = CACurrentMediaTime();
  if (now - self.lastClickTime < 0.22) return;
  self.lastClickTime = now;
  // Brief click pulse animation
  [UIView animateWithDuration:0.08 animations:^{
    self.cursorView.transform = CGAffineTransformMakeScale(0.65, 0.65);
  } completion:^(__unused BOOL f) {
    [UIView animateWithDuration:0.10 animations:^{
      self.cursorView.transform = CGAffineTransformIdentity;
    }];
  }];

  // Allow clicking the top header buttons directly with the cursor too
  if (CGRectContainsPoint(self.headerView.frame, self.cursorPos)) {
    CGPoint hp = [self.view convertPoint:self.cursorPos toView:self.headerView];
    if (CGRectContainsPoint(self.backButton.frame, hp)) { [self onBackTapped]; return; }
    if (CGRectContainsPoint(self.reloadButton.frame, hp)) { [self onReloadTapped]; return; }
    if (CGRectContainsPoint(self.modeButton.frame, hp)) { [self onModeTapped]; return; }
    if (CGRectContainsPoint(self.cancelButton.frame, hp)) { [self onCancelTapped]; return; }
    return;
  }

  if (!self.webView) return;
  CGRect wf = self.webView.frame;
  CGFloat rx = (self.cursorPos.x - wf.origin.x) / MAX(wf.size.width, 1.0);
  CGFloat ry = (self.cursorPos.y - wf.origin.y) / MAX(wf.size.height, 1.0);

  NSString *js = [NSString stringWithFormat:
    @"(function(){"
     "var x = window.innerWidth * %.5f;"
     "var y = window.innerHeight * %.5f;"
     "var el = document.elementFromPoint(x, y);"
     "if (!el) return JSON.stringify({kind:'none'});"
     "window.__ios2tvos_active_el = el;"
     "var tag = (el.tagName || '').toLowerCase();"
     "var type = (el.type || '').toLowerCase();"
     "var isText = (tag === 'textarea') || (tag === 'input' && ['button','submit','reset','checkbox','radio','image','file','hidden','range','color'].indexOf(type) === -1);"
     "if (isText) {"
     "  el.focus();"
     "  var lbl = el.placeholder || el.getAttribute('aria-label') || el.name || type || 'Input';"
     "  return JSON.stringify({kind:'input', type:type, tag:tag, value:el.value || '', label:lbl});"
     "}"
     "var target = el.closest ? (el.closest('a,button,label,input,select,[role=button],[role=link],[tabindex]') || el) : el;"
     "window.__ios2tvos_active_el = target;"
     "try { target.dispatchEvent(new MouseEvent('mousedown', {bubbles:true,cancelable:true,clientX:x,clientY:y})); } catch(e){}"
     "try { target.focus(); } catch(e){}"
     "try { target.dispatchEvent(new MouseEvent('mouseup', {bubbles:true,cancelable:true,clientX:x,clientY:y})); } catch(e){}"
     "try { target.click(); } catch(e){}"
     "if ((target.tagName||'').toLowerCase() === 'input' && ['text','email','password','tel','number','search','url'].indexOf((target.type||'').toLowerCase()) !== -1) {"
     "  return JSON.stringify({kind:'input', type:(target.type||'text').toLowerCase(), tag:'input', value:target.value || '', label:target.placeholder || target.getAttribute('aria-label') || 'Input'});"
     "}"
     "return JSON.stringify({kind:'click', tag:tag});"
     "})();", rx, ry];

  __weak typeof(self) weakSelf = self;
  [self evalJS:js completion:^(id result, NSError *err) {
    if (err || ![result isKindOfClass:[NSString class]]) return;
    NSData *data = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;
    NSDictionary *info = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![info isKindOfClass:[NSDictionary class]]) return;
    if ([info[@"kind"] isEqualToString:@"input"]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf promptInputForInfo:info];
      });
    }
  }];
}

- (void)promptInputForInfo:(NSDictionary *)info {
  if (self.presentedViewController || self.finished) return;
  NSString *label = info[@"label"] ?: @"Enter text";
  NSString *type = info[@"type"] ?: @"text";
  NSString *curVal = info[@"value"] ?: @"";

  BOOL isPassword = [type isEqualToString:@"password"];
  UIKeyboardType kbType = UIKeyboardTypeDefault;
  if ([type isEqualToString:@"email"]) {
    kbType = UIKeyboardTypeEmailAddress;
  } else if ([type isEqualToString:@"url"]) {
    kbType = UIKeyboardTypeURL;
  } else if ([type isEqualToString:@"tel"]) {
    kbType = UIKeyboardTypePhonePad;
  } else if ([type isEqualToString:@"number"]) {
    kbType = UIKeyboardTypeNumbersAndPunctuation;
  }

  __weak typeof(self) weakSelf = self;
  Class kbCls = objc_getClass("TVKeyboardInputViewController");
  SEL kbSel = sel_registerName("presentWithTitle:initialText:isPassword:keyboardType:maxLength:onChange:onDone:onCancel:");
  if (kbCls && [kbCls respondsToSelector:kbSel]) {
    ((void (*)(id, SEL, id, id, BOOL, UIKeyboardType, NSInteger, id, id, id))objc_msgSend)(
        (id)kbCls, kbSel, label, curVal, isPassword, kbType, 0,
        ^(NSString *txt) {
          [weakSelf commitInputValue:txt submit:NO];
        },
        ^(NSString *txt) {
          [weakSelf commitInputValue:txt submit:NO];
        },
        nil);
    return;
  }

  UIAlertController *alert = [UIAlertController alertControllerWithTitle:label
                                                                 message:@"Use the Apple TV or iPhone remote keyboard"
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
    tf.text = curVal;
    tf.placeholder = label;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.secureTextEntry = isPassword;
    tf.keyboardType = kbType;
  }];

  [alert addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
    NSString *val = alert.textFields.firstObject.text ?: @"";
    [weakSelf commitInputValue:val submit:NO];
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Done & Enter" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
    NSString *val = alert.textFields.firstObject.text ?: @"";
    [weakSelf commitInputValue:val submit:YES];
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)commitInputValue:(NSString *)val submit:(BOOL)submit {
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:@[val ?: @""] options:0 error:nil];
  NSString *jsonArr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"[\"\"]";
  NSString *js = [NSString stringWithFormat:
    @"(function(){"
     "var el = window.__ios2tvos_active_el;"
     "if (!el) return;"
     "var v = (%@)[0];"
     "var proto = el.tagName.toLowerCase() === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;"
     "var desc = Object.getOwnPropertyDescriptor(proto, 'value');"
     "if (desc && desc.set) { desc.set.call(el, v); } else { el.value = v; }"
     "el.dispatchEvent(new Event('input', {bubbles:true}));"
     "el.dispatchEvent(new Event('change', {bubbles:true}));"
     "if (%@) {"
     "  el.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}));"
     "  el.dispatchEvent(new KeyboardEvent('keyup', {key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}));"
     "  var form = el.form || (el.closest ? el.closest('form') : null);"
     "  if (form) { if (form.requestSubmit) form.requestSubmit(); else form.submit(); }"
     "}"
     "})();", jsonArr, submit ? @"true" : @"false"];
  [self evalJS:js completion:nil];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
  if (self.presentedViewController) return;
  CGPoint t = [pan translationInView:self.view];
  [pan setTranslation:CGPointZero inView:self.view];
  if (self.scrollMode) {
    [self scrollWebByDX:-t.x * 1.4 dy:-t.y * 1.4];
  } else {
    [self moveCursorByDX:t.x * 1.25 dy:t.y * 1.25];
  }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
  return YES;
}

- (void)updateMoveTimer {
  if (fabs(self.moveDX) > 0.01 || fabs(self.moveDY) > 0.01) {
    if (!self.moveTimer) {
      self.moveTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                        target:self
                                                      selector:@selector(tickMove)
                                                      userInfo:nil
                                                       repeats:YES];
    }
  } else {
    [self.moveTimer invalidate];
    self.moveTimer = nil;
  }
}

- (void)tickMove {
  if (self.presentedViewController) return;
  [self moveCursorByDX:self.moveDX dy:self.moveDY];
}

- (void)pollGamepad {
  if (self.presentedViewController || self.finished) return;
  Class gcCls = objc_getClass("GCController");
  if (!gcCls || ![gcCls respondsToSelector:sel_registerName("controllers")]) return;
  NSArray *ctrls = ((id (*)(id, SEL))objc_msgSend)((id)gcCls, sel_registerName("controllers"));
  for (id c in ctrls) {
    id ext = nil;
    @try { ext = [c valueForKey:@"extendedGamepad"]; } @catch (__unused NSException *e) {}
    if (!ext) continue;
    @try {
      id stick = [ext valueForKey:@"leftThumbstick"];
      id dpad = [ext valueForKey:@"dpad"];
      float sx = [[stick valueForKeyPath:@"xAxis.value"] floatValue];
      float sy = [[stick valueForKeyPath:@"yAxis.value"] floatValue];
      float dx = [[dpad valueForKeyPath:@"xAxis.value"] floatValue];
      float dy = [[dpad valueForKeyPath:@"yAxis.value"] floatValue];
      float ax = fabs(sx) > 0.18f ? sx : dx;
      float ay = fabs(sy) > 0.18f ? sy : dy;
      if (fabs(ax) > 0.18f || fabs(ay) > 0.18f) {
        [self moveCursorByDX:ax * 14.0 dy:-ay * 14.0];
      }
      id rstick = [ext valueForKey:@"rightThumbstick"];
      float ry = [[rstick valueForKeyPath:@"yAxis.value"] floatValue];
      if (fabs(ry) > 0.25f) {
        [self scrollWebByDX:0 dy:-ry * 22.0];
      }
      BOOL aPressed = [[ext valueForKeyPath:@"buttonA.isPressed"] boolValue];
      if (aPressed && !self.lastGamepadA) [self clickAtCursor];
      self.lastGamepadA = aPressed;

      BOOL bPressed = [[ext valueForKeyPath:@"buttonB.isPressed"] boolValue];
      if (bPressed && !self.lastGamepadB) [self onCancelTapped];
      self.lastGamepadB = bPressed;
    } @catch (__unused NSException *e) {}
    break;
  }
}

- (NSArray<id<UIFocusEnvironment>> *)preferredFocusEnvironments {
  return self.focusSink ? @[self.focusSink] : @[];
}

- (BOOL)shouldUpdateFocusInContext:(UIFocusUpdateContext *)context {
  if (self.presentedViewController) return YES;
  return (context.nextFocusedView == self.focusSink);
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
  if (self.presentedViewController) {
    [super pressesBegan:presses withEvent:event];
    return;
  }
  BOOL handled = NO;
  for (UIPress *p in presses) {
    switch (p.type) {
      case UIPressTypeUpArrow:    self.moveDY = -12.0; [self moveCursorByDX:0 dy:-12.0]; handled = YES; break;
      case UIPressTypeDownArrow:  self.moveDY =  12.0; [self moveCursorByDX:0 dy: 12.0]; handled = YES; break;
      case UIPressTypeLeftArrow:  self.moveDX = -12.0; [self moveCursorByDX:-12.0 dy:0]; handled = YES; break;
      case UIPressTypeRightArrow: self.moveDX =  12.0; [self moveCursorByDX: 12.0 dy:0]; handled = YES; break;
      case UIPressTypeSelect:
        [self clickAtCursor];
        handled = YES;
        break;
      case UIPressTypePlayPause:
        [self onModeTapped];
        handled = YES;
        break;
      case UIPressTypeMenu:
        [self onCancelTapped];
        handled = YES;
        break;
      default: break;
    }
  }
  [self updateMoveTimer];
  if (!handled) [super pressesBegan:presses withEvent:event];
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
  if (self.presentedViewController) {
    [super pressesEnded:presses withEvent:event];
    return;
  }
  BOOL handled = NO;
  for (UIPress *p in presses) {
    if (p.type == UIPressTypeUpArrow || p.type == UIPressTypeDownArrow) { self.moveDY = 0; handled = YES; }
    if (p.type == UIPressTypeLeftArrow || p.type == UIPressTypeRightArrow) { self.moveDX = 0; handled = YES; }
    if (p.type == UIPressTypeSelect || p.type == UIPressTypePlayPause || p.type == UIPressTypeMenu) handled = YES;
  }
  [self updateMoveTimer];
  if (!handled) [super pressesEnded:presses withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
  self.moveDX = 0;
  self.moveDY = 0;
  [self updateMoveTimer];
  if (self.presentedViewController) {
    [super pressesCancelled:presses withEvent:event];
  }
}

// --- WKNavigationDelegate (dynamic, zero WebKit header dependency) ---

- (void)webView:(id)webView decidePolicyForNavigationAction:(id)navigationAction decisionHandler:(void (^)(NSInteger))decisionHandler {
  NSURLRequest *req = nil;
  @try { req = [navigationAction valueForKey:@"request"]; } @catch (__unused NSException *e) {}
  NSURL *url = req.URL;
  if (url) {
    authLog("decidePolicy: %s", url.absoluteString.UTF8String);
    if ([self matchesCallbackURL:url]) {
      authLog("MATCHED callback URL! %s", url.absoluteString.UTF8String);
      if (decisionHandler) decisionHandler(0 /* WKNavigationActionPolicyCancel */);
      [self finishWithURL:url error:nil];
      return;
    }
  }
  if (decisionHandler) decisionHandler(1 /* WKNavigationActionPolicyAllow */);
}

- (void)webView:(id)webView didStartProvisionalNavigation:(id)navigation {
  [self.spinner startAnimating];
  [self updateHeaderStatus];
}

- (void)webView:(id)webView didFinishNavigation:(id)navigation {
  [self.spinner stopAnimating];
  [self updateHeaderStatus];
  authLog("didFinishNavigation: %s", [[[webView valueForKey:@"URL"] description] UTF8String]);
}

- (void)webView:(id)webView didFailProvisionalNavigation:(id)navigation withError:(NSError *)error {
  [self.spinner stopAnimating];
  NSURL *failingURL = error.userInfo[NSURLErrorFailingURLErrorKey];
  if ([self matchesCallbackURL:failingURL]) {
    authLog("MATCHED callback URL in failProvisional! %s", failingURL.absoluteString.UTF8String);
    [self finishWithURL:failingURL error:nil];
    return;
  }
  authLog("didFailProvisionalNavigation: %s", error.description.UTF8String);
}

- (void)webView:(id)webView didFailNavigation:(id)navigation withError:(NSError *)error {
  [self.spinner stopAnimating];
  authLog("didFailNavigation: %s", error.description.UTF8String);
}

- (void)webViewWebContentProcessDidTerminate:(id)webView {
  authLog("WKWebView WebContent process terminated — reloading");
  [self onReloadTapped];
}

// --- WKUIDelegate (load popup / target=_blank links inside same WKWebView) ---

- (id)webView:(id)webView createWebViewWithConfiguration:(id)configuration forNavigationAction:(id)navigationAction windowFeatures:(id)windowFeatures {
  @try {
    NSURLRequest *req = [navigationAction valueForKey:@"request"];
    if (req.URL) {
      if ([self matchesCallbackURL:req.URL]) {
        [self finishWithURL:req.URL error:nil];
      } else {
        authLog("WKUIDelegate popup -> same WKWebView: %s", req.URL.absoluteString.UTF8String);
        ((id (*)(id, SEL, id))objc_msgSend)(webView, sel_registerName("loadRequest:"), req);
      }
    }
  } @catch (__unused NSException *e) {}
  return nil;
}

@end

// ============================================================================
// ASWebAuthenticationSession & SFAuthenticationSession Runtime Hooks
// ============================================================================

static const void *kAssocURL = &kAssocURL;
static const void *kAssocScheme = &kAssocScheme;
static const void *kAssocCallback = &kAssocCallback;
static const void *kAssocCompletion = &kAssocCompletion;
static const void *kAssocEphemeral = &kAssocEphemeral;
static const void *kAssocActiveVC = &kAssocActiveVC;

static void storeSessionState(id self, NSURL *url, NSString *scheme, id cbObj, void (^handler)(NSURL *, NSError *)) {
  if (url) objc_setAssociatedObject(self, kAssocURL, url, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (scheme) objc_setAssociatedObject(self, kAssocScheme, scheme, OBJC_ASSOCIATION_COPY_NONATOMIC);
  if (cbObj) objc_setAssociatedObject(self, kAssocCallback, cbObj, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (handler) objc_setAssociatedObject(self, kAssocCompletion, [handler copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
}

static id (*g_origASInitScheme)(id, SEL, NSURL *, NSString *, id) = NULL;
static id hook_ASInitScheme(id self, SEL _cmd, NSURL *url, NSString *scheme, void (^handler)(NSURL *, NSError *)) {
  id obj = g_origASInitScheme ? g_origASInitScheme(self, _cmd, url, scheme, handler) : [self init];
  if (obj) {
    storeSessionState(obj, url, scheme, nil, handler);
    authLog("ASWebAuthenticationSession init url=%s scheme=%s",
            url.absoluteString.UTF8String, scheme.UTF8String ?: "(null)");
  }
  return obj;
}

static id (*g_origASInitCallback)(id, SEL, NSURL *, id, id) = NULL;
static id hook_ASInitCallback(id self, SEL _cmd, NSURL *url, id callbackObj, void (^handler)(NSURL *, NSError *)) {
  id obj = g_origASInitCallback ? g_origASInitCallback(self, _cmd, url, callbackObj, handler) : [self init];
  if (obj) {
    storeSessionState(obj, url, nil, callbackObj, handler);
    authLog("ASWebAuthenticationSession init(callback) url=%s", url.absoluteString.UTF8String);
  }
  return obj;
}

static BOOL hook_ASSessionStart(id self, SEL _cmd) {
  NSURL *url = objc_getAssociatedObject(self, kAssocURL);
  NSString *scheme = objc_getAssociatedObject(self, kAssocScheme);
  id cbObj = objc_getAssociatedObject(self, kAssocCallback);
  void (^handler)(NSURL *, NSError *) = objc_getAssociatedObject(self, kAssocCompletion);

  if (!url) {
    authLog("ASWebAuthenticationSession start() called with nil URL!");
    return NO;
  }

  BOOL ephemeral = NO;
  @try {
    NSNumber *ephNum = objc_getAssociatedObject(self, kAssocEphemeral);
    if (ephNum) ephemeral = ephNum.boolValue;
    else ephemeral = [[self valueForKey:@"prefersEphemeralWebBrowserSession"] boolValue];
  } @catch (__unused NSException *e) {}

  id anchor = nil;
  @try {
    id provider = [self valueForKey:@"presentationContextProvider"];
    if (provider && [provider respondsToSelector:sel_registerName("presentationAnchorForWebAuthenticationSession:")]) {
      anchor = ((id (*)(id, SEL, id))objc_msgSend)(provider, sel_registerName("presentationAnchorForWebAuthenticationSession:"), self);
    }
  } @catch (__unused NSException *e) {}

  authLog("ASWebAuthenticationSession start() -> presenting native tvOS WKWebView modal for %s", url.absoluteString.UTF8String);

  dispatch_async(dispatch_get_main_queue(), ^{
    UIWindow *win = authFindKeyWindow(anchor);
    UIViewController *presenter = win ? authTopViewController(win.rootViewController) : nil;
    if (!presenter) {
      authLog("ERROR: No presenter view controller found for ASWebAuthenticationSession");
      if (handler) {
        handler(nil, [NSError errorWithDomain:kAuthErrorDomain
                                         code:kAuthErrorPresentationFailed
                                     userInfo:@{ NSLocalizedDescriptionKey: @"No window available to present authentication session." }]);
      }
      return;
    }

    TVWebAuthViewController *vc = [[TVWebAuthViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    vc.initialURL = url;
    vc.callbackURLScheme = scheme;
    vc.callbackMatcher = cbObj;
    vc.ephemeral = ephemeral;
    vc.completionHandler = handler;
    objc_setAssociatedObject(self, kAssocActiveVC, vc, OBJC_ASSOCIATION_ASSIGN);
    [presenter presentViewController:vc animated:YES completion:nil];
  });
  return YES;
}

static void hook_ASSessionCancel(id self, SEL _cmd) {
  authLog("ASWebAuthenticationSession cancel()");
  TVWebAuthViewController *vc = objc_getAssociatedObject(self, kAssocActiveVC);
  if (vc) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [vc onCancelTapped];
    });
  }
}

static void hook_ASSetEphemeral(id self, SEL _cmd, BOOL v) {
  objc_setAssociatedObject(self, kAssocEphemeral, @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL hook_ASGetEphemeral(id self, SEL _cmd) {
  return [objc_getAssociatedObject(self, kAssocEphemeral) boolValue];
}

static BOOL hook_ASCanStart(id self, SEL _cmd) {
  return YES;
}

static void installHooksOnAuthClass(Class cls, BOOL isRealClass) {
  if (!cls) return;

  SEL initSchemeSel = sel_registerName("initWithURL:callbackURLScheme:completionHandler:");
  Method mInitScheme = class_getInstanceMethod(cls, initSchemeSel);
  if (mInitScheme && isRealClass) {
    g_origASInitScheme = (id (*)(id, SEL, NSURL *, NSString *, id))method_setImplementation(mInitScheme, (IMP)hook_ASInitScheme);
  } else {
    class_addMethod(cls, initSchemeSel, (IMP)hook_ASInitScheme, "@@:@@@");
  }

  SEL initCbSel = sel_registerName("initWithURL:callback:completionHandler:");
  Method mInitCb = class_getInstanceMethod(cls, initCbSel);
  if (mInitCb && isRealClass) {
    g_origASInitCallback = (id (*)(id, SEL, NSURL *, id, id))method_setImplementation(mInitCb, (IMP)hook_ASInitCallback);
  } else if (!mInitCb) {
    class_addMethod(cls, initCbSel, (IMP)hook_ASInitCallback, "@@:@@@");
  }

  SEL startSel = sel_registerName("start");
  Method mStart = class_getInstanceMethod(cls, startSel);
  if (mStart) method_setImplementation(mStart, (IMP)hook_ASSessionStart);
  else class_addMethod(cls, startSel, (IMP)hook_ASSessionStart, "B@:");

  SEL canStartSel = sel_registerName("canStart");
  Method mCanStart = class_getInstanceMethod(cls, canStartSel);
  if (mCanStart) method_setImplementation(mCanStart, (IMP)hook_ASCanStart);
  else class_addMethod(cls, canStartSel, (IMP)hook_ASCanStart, "B@:");

  SEL cancelSel = sel_registerName("cancel");
  Method mCancel = class_getInstanceMethod(cls, cancelSel);
  if (mCancel) method_setImplementation(mCancel, (IMP)hook_ASSessionCancel);
  else class_addMethod(cls, cancelSel, (IMP)hook_ASSessionCancel, "v@:");

  SEL setEphSel = sel_registerName("setPrefersEphemeralWebBrowserSession:");
  if (!class_getInstanceMethod(cls, setEphSel)) {
    class_addMethod(cls, setEphSel, (IMP)hook_ASSetEphemeral, "v@:B");
  }
  SEL getEphSel = sel_registerName("prefersEphemeralWebBrowserSession");
  if (!class_getInstanceMethod(cls, getEphSel)) {
    class_addMethod(cls, getEphSel, (IMP)hook_ASGetEphemeral, "B@:");
  }
}

static void registerFallbackAuthClass(const char *className) {
  Class cls = objc_getClass(className);
  if (cls) {
    installHooksOnAuthClass(cls, YES);
    authLog("Hooked existing %s", className);
    return;
  }
  cls = objc_allocateClassPair([NSObject class], className, 0);
  if (!cls) return;
  objc_registerClassPair(cls);
  installHooksOnAuthClass(cls, NO);
  authLog("Registered fallback %s", className);
}

static void authClickDOMElement(UIView *webView, CGPoint normPt, __weak UIViewController *hostVC);

static void authPromptInputOnVC(UIViewController *hostVC, UIView *webView, NSDictionary *info);

static void authCommitInputOnWebView(UIView *webView, NSString *val, BOOL submit) {
  if (!webView) return;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:@[val ?: @""] options:0 error:nil];
  NSString *jsonArr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"[\"\"]";
  NSString *js = [NSString stringWithFormat:
    @"(function(){"
     "var el = window.__ios2tvos_active_el;"
     "if (!el) return;"
     "var v = (%@)[0];"
     "var proto = el.tagName.toLowerCase() === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;"
     "var desc = Object.getOwnPropertyDescriptor(proto, 'value');"
     "if (desc && desc.set) { desc.set.call(el, v); } else { el.value = v; }"
     "el.dispatchEvent(new Event('input', {bubbles:true}));"
     "el.dispatchEvent(new Event('change', {bubbles:true}));"
     "if (%@) {"
     "  el.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}));"
     "  el.dispatchEvent(new KeyboardEvent('keyup', {key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}));"
     "  var form = el.form || (el.closest ? el.closest('form') : null);"
     "  if (form) { if (form.requestSubmit) form.requestSubmit(); else form.submit(); }"
     "}"
     "})();", jsonArr, submit ? @"true" : @"false"];
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      webView, sel_registerName("evaluateJavaScript:completionHandler:"), js, nil);
}

static void authPromptInputOnVC(UIViewController *hostVC, UIView *webView, NSDictionary *info) {
  if (!hostVC || hostVC.presentedViewController) return;
  NSString *label = info[@"label"] ?: @"Enter text";
  NSString *type = info[@"type"] ?: @"text";
  NSString *curVal = info[@"value"] ?: @"";

  BOOL isPassword = [type isEqualToString:@"password"];
  UIKeyboardType kbType = UIKeyboardTypeDefault;
  if ([type isEqualToString:@"email"]) kbType = UIKeyboardTypeEmailAddress;
  else if ([type isEqualToString:@"url"]) kbType = UIKeyboardTypeURL;
  else if ([type isEqualToString:@"tel"]) kbType = UIKeyboardTypePhonePad;
  else if ([type isEqualToString:@"number"]) kbType = UIKeyboardTypeNumbersAndPunctuation;

  __weak UIView *weakWV = webView;
  Class kbCls = objc_getClass("TVKeyboardInputViewController");
  SEL kbSel = sel_registerName("presentWithTitle:initialText:isPassword:keyboardType:maxLength:onChange:onDone:onCancel:");
  if (kbCls && [kbCls respondsToSelector:kbSel]) {
    ((void (*)(id, SEL, id, id, BOOL, UIKeyboardType, NSInteger, id, id, id))objc_msgSend)(
        (id)kbCls, kbSel, label, curVal, isPassword, kbType, 0,
        ^(NSString *txt) { authCommitInputOnWebView(weakWV, txt, NO); },
        ^(NSString *txt) { authCommitInputOnWebView(weakWV, txt, NO); },
        nil);
    return;
  }

  UIAlertController *alert = [UIAlertController alertControllerWithTitle:label
                                                                 message:@"Use the Apple TV or iPhone remote keyboard"
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
    tf.text = curVal;
    tf.placeholder = label;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.secureTextEntry = isPassword;
    tf.keyboardType = kbType;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
    authCommitInputOnWebView(weakWV, alert.textFields.firstObject.text ?: @"", NO);
  }]];
  [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
  [hostVC presentViewController:alert animated:YES completion:nil];
}

static void authClickDOMElement(UIView *webView, CGPoint normPt, __weak UIViewController *hostVC) {
  if (!webView) return;
  NSString *js = [NSString stringWithFormat:
    @"(function(){"
     "var x = window.innerWidth * %.5f;"
     "var y = window.innerHeight * %.5f;"
     "var el = document.elementFromPoint(x, y);"
     "if (!el) return JSON.stringify({kind:'none'});"
     "window.__ios2tvos_active_el = el;"
     "var tag = (el.tagName || '').toLowerCase();"
     "var type = (el.type || '').toLowerCase();"
     "var isText = (tag === 'textarea') || (tag === 'input' && ['button','submit','reset','checkbox','radio','image','file','hidden','range','color'].indexOf(type) === -1);"
     "if (isText) {"
     "  el.focus();"
     "  var lbl = el.placeholder || el.getAttribute('aria-label') || el.name || type || 'Input';"
     "  return JSON.stringify({kind:'input', type:type, tag:tag, value:el.value || '', label:lbl});"
     "}"
     "var target = el.closest ? (el.closest('a,button,label,input,select,[role=button],[role=link],[tabindex]') || el) : el;"
     "window.__ios2tvos_active_el = target;"
     "try { target.dispatchEvent(new MouseEvent('mousedown', {bubbles:true,cancelable:true,clientX:x,clientY:y})); } catch(e){}"
     "try { target.focus(); } catch(e){}"
     "try { target.dispatchEvent(new MouseEvent('mouseup', {bubbles:true,cancelable:true,clientX:x,clientY:y})); } catch(e){}"
     "try { target.click(); } catch(e){}"
     "if ((target.tagName||'').toLowerCase() === 'input' && ['text','email','password','tel','number','search','url'].indexOf((target.type||'').toLowerCase()) !== -1) {"
     "  return JSON.stringify({kind:'input', type:(target.type||'text').toLowerCase(), tag:'input', value:target.value || '', label:target.placeholder || target.getAttribute('aria-label') || 'Input'});"
     "}"
     "return JSON.stringify({kind:'click', tag:tag});"
     "})();", normPt.x, normPt.y];

  __weak UIView *weakWV = webView;
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      webView, sel_registerName("evaluateJavaScript:completionHandler:"), js,
      ^(id result, NSError *err) {
        if (err || ![result isKindOfClass:[NSString class]]) return;
        NSData *data = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;
        NSDictionary *info = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![info isKindOfClass:[NSDictionary class]]) return;
        if ([info[@"kind"] isEqualToString:@"input"]) {
          dispatch_async(dispatch_get_main_queue(), ^{
            authPromptInputOnVC(hostVC, weakWV, info);
          });
        }
      });
}

// ============================================================================
// TVGenericWebCursorOverlay: Auto-attaches to ANY presented UIViewController
// containing a WKWebView (e.g. XALWebKitViewControllerIos "Welcome back" page).
// ============================================================================

@interface TVGenericWebCursorOverlay : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIViewController *hostVC;
@property (nonatomic, weak) UIView *webView;
@property (nonatomic, strong) TVAuthFocusSinkView *focusSink;
@property (nonatomic, strong) UIView *cursorView;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, assign) CGPoint cursorPos;
@property (nonatomic, assign) BOOL scrollMode;
@property (nonatomic, assign) CGFloat moveDX;
@property (nonatomic, assign) CGFloat moveDY;
@property (nonatomic, strong) NSTimer *moveTimer;
@property (nonatomic, strong) NSTimer *gamepadTimer;
@property (nonatomic, assign) BOOL lastGamepadA;
@property (nonatomic, assign) BOOL lastGamepadB;
@property (nonatomic, assign) NSTimeInterval lastClickTime;
@property (nonatomic, strong) UIPanGestureRecognizer *panGesture;
@property (nonatomic, assign) BOOL active;
@end

static const void *kAssocGenericOverlay = &kAssocGenericOverlay;

@implementation TVGenericWebCursorOverlay

- (void)attachToVC:(UIViewController *)vc webView:(UIView *)wv {
  self.hostVC = vc;
  self.webView = wv;
  self.active = YES;
  g_genericWebOverlayCount++;

  UIView *root = vc.view;
  CGFloat W = root.bounds.size.width;
  CGFloat H = root.bounds.size.height;

  // Disable hit-testing/focus on WKWebView so tvOS Focus Engine doesn't trap D-pad
  wv.userInteractionEnabled = NO;

  // Disable focus on Cancel / toolbar controls inside this VC (and its nav bar) so cursor owns navigation
  [self disableFocusRecursively:root exceptWebView:wv];
  if (vc.navigationController.navigationBar) {
    vc.navigationController.navigationBar.userInteractionEnabled = NO;
  }

  self.focusSink = [[TVAuthFocusSinkView alloc] initWithFrame:root.bounds];
  self.focusSink.backgroundColor = [UIColor clearColor];
  self.focusSink.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [root insertSubview:self.focusSink atIndex:0];

  CGFloat hintH = 40.0;
  self.hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, H - hintH, W, hintH)];
  self.hintLabel.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.86];
  self.hintLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
  self.hintLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
  self.hintLabel.textAlignment = NSTextAlignmentCenter;
  self.hintLabel.text = @"D-Pad / Stick: Move   •   Select / A: Click or Type   •   Play/Pause: Scroll   •   Menu / B: Cancel";
  self.hintLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
  self.hintLabel.userInteractionEnabled = NO;
  [root addSubview:self.hintLabel];

  CGRect wf = [wv convertRect:wv.bounds toView:root];
  self.cursorPos = CGPointMake(CGRectGetMidX(wf), CGRectGetMidY(wf));
  self.cursorView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
  self.cursorView.center = self.cursorPos;
  self.cursorView.backgroundColor = [UIColor colorWithRed:0.10 green:0.65 blue:1.0 alpha:0.92];
  self.cursorView.layer.cornerRadius = 13.0;
  self.cursorView.layer.borderWidth = 3.0;
  self.cursorView.layer.borderColor = [UIColor whiteColor].CGColor;
  self.cursorView.layer.shadowColor = [UIColor blackColor].CGColor;
  self.cursorView.layer.shadowOpacity = 0.7;
  self.cursorView.layer.shadowRadius = 4.0;
  self.cursorView.layer.shadowOffset = CGSizeMake(0, 2);
  self.cursorView.userInteractionEnabled = NO;
  [root addSubview:self.cursorView];

  self.panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
  self.panGesture.delegate = self;
  [root addGestureRecognizer:self.panGesture];

  self.gamepadTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                       target:self
                                                     selector:@selector(pollGamepad)
                                                     userInfo:nil
                                                      repeats:YES];

  [vc setNeedsFocusUpdate];
  [vc updateFocusIfNeeded];
  authLog("Attached TVGenericWebCursorOverlay to %s (webView=%s)", object_getClassName(vc), object_getClassName(wv));
}

- (void)disableFocusRecursively:(UIView *)view exceptWebView:(UIView *)wv {
  if (!view || view == wv || view == self.focusSink) return;
  Class toolbarCls = objc_getClass("UIToolbar");
  if ([view isKindOfClass:[UIControl class]] ||
      [view isKindOfClass:[UINavigationBar class]] ||
      (toolbarCls && [view isKindOfClass:toolbarCls])) {
    view.userInteractionEnabled = NO;
  }
  for (UIView *sub in view.subviews) {
    [self disableFocusRecursively:sub exceptWebView:wv];
  }
}

- (void)detach {
  if (!self.active) return;
  self.active = NO;
  if (g_genericWebOverlayCount > 0) g_genericWebOverlayCount--;
  [self.moveTimer invalidate];
  self.moveTimer = nil;
  [self.gamepadTimer invalidate];
  self.gamepadTimer = nil;
  [self.cursorView removeFromSuperview];
  [self.hintLabel removeFromSuperview];
  [self.focusSink removeFromSuperview];
  if (self.hostVC.navigationController.navigationBar) {
    self.hostVC.navigationController.navigationBar.userInteractionEnabled = YES;
  }
  if (self.panGesture && self.hostVC.view) {
    [self.hostVC.view removeGestureRecognizer:self.panGesture];
  }
}

- (void)dealloc {
  [self detach];
}

- (void)scrollWebByDX:(CGFloat)dx dy:(CGFloat)dy {
  if (!self.webView) return;
  NSString *js = [NSString stringWithFormat:@"window.scrollBy(%d, %d);", (int)dx, (int)dy];
  ((void (*)(id, SEL, id, id))objc_msgSend)(
      self.webView, sel_registerName("evaluateJavaScript:completionHandler:"), js, nil);
}

- (void)moveCursorByDX:(CGFloat)dx dy:(CGFloat)dy {
  UIView *root = self.hostVC.view;
  if (!root || !self.webView) return;
  if (self.scrollMode) {
    [self scrollWebByDX:dx * 2.5 dy:dy * 2.5];
    return;
  }
  CGFloat maxW = root.bounds.size.width;
  CGFloat maxH = root.bounds.size.height - 44.0;
  CGFloat nx = self.cursorPos.x + dx;
  CGFloat ny = self.cursorPos.y + dy;
  if (ny > maxH - 12.0) { [self scrollWebByDX:0 dy:28.0]; ny = maxH - 12.0; }
  if (nx < 10.0) nx = 10.0;
  if (nx > maxW - 10.0) nx = maxW - 10.0;
  if (ny < 12.0) ny = 12.0;
  self.cursorPos = CGPointMake(nx, ny);
  self.cursorView.center = self.cursorPos;
}

- (void)toggleMode {
  self.scrollMode = !self.scrollMode;
  self.cursorView.backgroundColor = self.scrollMode
      ? [UIColor colorWithRed:1.0 green:0.65 blue:0.10 alpha:0.85]
      : [UIColor colorWithRed:0.10 green:0.65 blue:1.0 alpha:0.92];
}

- (void)triggerCancel {
  UIViewController *vc = self.hostVC;
  if (!vc || vc.presentedViewController) return;
  [self detach];
  SEL cancelSel = sel_registerName("cancel:");
  if ([vc respondsToSelector:cancelSel]) {
    ((void (*)(id, SEL, id))objc_msgSend)(vc, cancelSel, nil);
  } else {
    [vc dismissViewControllerAnimated:YES completion:nil];
  }
}

- (void)clickAtCursor {
  UIViewController *vc = self.hostVC;
  UIView *root = vc.view;
  UIView *wv = self.webView;
  if (!vc || !root || !wv || vc.presentedViewController) return;

  NSTimeInterval now = CACurrentMediaTime();
  if (now - self.lastClickTime < 0.22) return;
  self.lastClickTime = now;

  [UIView animateWithDuration:0.08 animations:^{
    self.cursorView.transform = CGAffineTransformMakeScale(0.65, 0.65);
  } completion:^(__unused BOOL f) {
    [UIView animateWithDuration:0.10 animations:^{
      self.cursorView.transform = CGAffineTransformIdentity;
    }];
  }];

  // If clicking in or above the top navigation bar (e.g. XAL's Cancel button), trigger cancel!
  CGRect wf = [wv convertRect:wv.bounds toView:root];
  CGPoint screenPt = [root convertPoint:self.cursorPos toView:nil];
  if (!CGRectContainsPoint(wf, self.cursorPos)) {
    if ((self.cursorPos.y < wf.origin.y || screenPt.y < 150.0) && screenPt.x < 320.0) {
      authLog("Generic overlay header Cancel clicked");
      [self triggerCancel];
    }
    return;
  }

  CGPoint normPt = CGPointMake((self.cursorPos.x - wf.origin.x) / MAX(wf.size.width, 1.0),
                               (self.cursorPos.y - wf.origin.y) / MAX(wf.size.height, 1.0));
  authLog("Generic overlay clickAtCursor norm=(%.3f, %.3f)", normPt.x, normPt.y);
  authClickDOMElement(wv, normPt, vc);
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
  if (!self.active || self.hostVC.presentedViewController) return;
  CGPoint t = [pan translationInView:self.hostVC.view];
  [pan setTranslation:CGPointZero inView:self.hostVC.view];
  if (self.scrollMode) [self scrollWebByDX:-t.x * 1.4 dy:-t.y * 1.4];
  else [self moveCursorByDX:t.x * 1.25 dy:t.y * 1.25];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
  return YES;
}

- (void)updateMoveTimer {
  if (fabs(self.moveDX) > 0.01 || fabs(self.moveDY) > 0.01) {
    if (!self.moveTimer) {
      self.moveTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 60.0)
                                                        target:self
                                                      selector:@selector(tickMove)
                                                      userInfo:nil
                                                       repeats:YES];
    }
  } else {
    [self.moveTimer invalidate];
    self.moveTimer = nil;
  }
}

- (void)tickMove {
  if (self.active && !self.hostVC.presentedViewController) {
    [self moveCursorByDX:self.moveDX dy:self.moveDY];
  }
}

- (void)pollGamepad {
  if (!self.active || self.hostVC.presentedViewController) return;
  Class gcCls = objc_getClass("GCController");
  if (!gcCls || ![gcCls respondsToSelector:sel_registerName("controllers")]) return;
  NSArray *ctrls = ((id (*)(id, SEL))objc_msgSend)((id)gcCls, sel_registerName("controllers"));
  for (id c in ctrls) {
    id ext = nil;
    @try { ext = [c valueForKey:@"extendedGamepad"]; } @catch (__unused NSException *e) {}
    if (!ext) continue;
    @try {
      id stick = [ext valueForKey:@"leftThumbstick"];
      id dpad = [ext valueForKey:@"dpad"];
      float sx = [[stick valueForKeyPath:@"xAxis.value"] floatValue];
      float sy = [[stick valueForKeyPath:@"yAxis.value"] floatValue];
      float dx = [[dpad valueForKeyPath:@"xAxis.value"] floatValue];
      float dy = [[dpad valueForKeyPath:@"yAxis.value"] floatValue];
      float ax = fabs(sx) > 0.18f ? sx : dx;
      float ay = fabs(sy) > 0.18f ? sy : dy;
      if (fabs(ax) > 0.18f || fabs(ay) > 0.18f) [self moveCursorByDX:ax * 14.0 dy:-ay * 14.0];

      id rstick = [ext valueForKey:@"rightThumbstick"];
      float ry = [[rstick valueForKeyPath:@"yAxis.value"] floatValue];
      if (fabs(ry) > 0.25f) [self scrollWebByDX:0 dy:-ry * 22.0];

      BOOL aPressed = [[ext valueForKeyPath:@"buttonA.isPressed"] boolValue];
      if (aPressed && !self.lastGamepadA) [self clickAtCursor];
      self.lastGamepadA = aPressed;

      BOOL bPressed = [[ext valueForKeyPath:@"buttonB.isPressed"] boolValue];
      if (bPressed && !self.lastGamepadB) [self triggerCancel];
      self.lastGamepadB = bPressed;
    } @catch (__unused NSException *e) {}
    break;
  }
}

- (BOOL)handlePressesBegan:(NSSet<UIPress *> *)presses {
  if (!self.active || self.hostVC.presentedViewController) return NO;
  BOOL handled = NO;
  for (UIPress *p in presses) {
    switch (p.type) {
      case UIPressTypeUpArrow:    self.moveDY = -12.0; [self moveCursorByDX:0 dy:-12.0]; handled = YES; break;
      case UIPressTypeDownArrow:  self.moveDY =  12.0; [self moveCursorByDX:0 dy: 12.0]; handled = YES; break;
      case UIPressTypeLeftArrow:  self.moveDX = -12.0; [self moveCursorByDX:-12.0 dy:0]; handled = YES; break;
      case UIPressTypeRightArrow: self.moveDX =  12.0; [self moveCursorByDX: 12.0 dy:0]; handled = YES; break;
      case UIPressTypeSelect:     [self clickAtCursor]; handled = YES; break;
      case UIPressTypePlayPause:  [self toggleMode]; handled = YES; break;
      case UIPressTypeMenu:       [self triggerCancel]; handled = YES; break;
      default: break;
    }
  }
  [self updateMoveTimer];
  return handled;
}

- (BOOL)handlePressesEnded:(NSSet<UIPress *> *)presses {
  if (!self.active || self.hostVC.presentedViewController) return NO;
  BOOL handled = NO;
  for (UIPress *p in presses) {
    if (p.type == UIPressTypeUpArrow || p.type == UIPressTypeDownArrow) { self.moveDY = 0; handled = YES; }
    if (p.type == UIPressTypeLeftArrow || p.type == UIPressTypeRightArrow) { self.moveDX = 0; handled = YES; }
    if (p.type == UIPressTypeSelect || p.type == UIPressTypePlayPause || p.type == UIPressTypeMenu) handled = YES;
  }
  [self updateMoveTimer];
  return handled;
}

@end

static UIView *authFindWKWebView(UIView *root) {
  Class wkCls = objc_getClass("WKWebView");
  if (!root || !wkCls) return nil;
  if ([root isKindOfClass:wkCls]) return root;
  for (UIView *sub in root.subviews) {
    UIView *found = authFindWKWebView(sub);
    if (found) return found;
  }
  return nil;
}

static void (*g_origVCViewDidAppear)(id, SEL, BOOL) = NULL;
static void hook_VCViewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
  if (g_origVCViewDidAppear) g_origVCViewDidAppear(self, _cmd, animated);
  if ([self isKindOfClass:[TVWebAuthViewController class]] ||
      [self isKindOfClass:[UIAlertController class]] ||
      [self isKindOfClass:[UINavigationController class]] ||
      [self isKindOfClass:[UITabBarController class]]) {
    return;
  }
  if (strcmp(object_getClassName(self), "TVKeyboardInputViewController") == 0) return;

  TVGenericWebCursorOverlay *existing = objc_getAssociatedObject(self, kAssocGenericOverlay);
  if (existing && existing.active) {
    [self.view bringSubviewToFront:existing.cursorView];
    return;
  }
  UIView *wv = authFindWKWebView(self.view);
  if (wv) {
    TVGenericWebCursorOverlay *overlay = [[TVGenericWebCursorOverlay alloc] init];
    objc_setAssociatedObject(self, kAssocGenericOverlay, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [overlay attachToVC:self webView:wv];
  }
}

static void (*g_origVCViewWillDisappear)(id, SEL, BOOL) = NULL;
static void hook_VCViewWillDisappear(UIViewController *self, SEL _cmd, BOOL animated) {
  TVGenericWebCursorOverlay *overlay = objc_getAssociatedObject(self, kAssocGenericOverlay);
  if (overlay && self.isBeingDismissed) {
    [overlay detach];
    objc_setAssociatedObject(self, kAssocGenericOverlay, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  if (g_origVCViewWillDisappear) g_origVCViewWillDisappear(self, _cmd, animated);
}

static TVGenericWebCursorOverlay *findActiveOverlayForVC(UIViewController *vc) {
  TVGenericWebCursorOverlay *ov = objc_getAssociatedObject(vc, kAssocGenericOverlay);
  if (ov && ov.active) return ov;
  if ([vc isKindOfClass:[UINavigationController class]]) {
    UIViewController *top = ((UINavigationController *)vc).topViewController;
    if (top) {
      ov = objc_getAssociatedObject(top, kAssocGenericOverlay);
      if (ov && ov.active) return ov;
    }
  }
  return nil;
}

static id (*g_origVCPrefFocus)(id, SEL) = NULL;
static id hook_VCPrefFocus(UIViewController *self, SEL _cmd) {
  TVGenericWebCursorOverlay *overlay = findActiveOverlayForVC(self);
  if (overlay && overlay.focusSink) return @[overlay.focusSink];
  return g_origVCPrefFocus ? g_origVCPrefFocus(self, _cmd) : @[];
}

static BOOL (*g_origVCShouldUpdateFocus)(id, SEL, id) = NULL;
static BOOL hook_VCShouldUpdateFocus(UIViewController *self, SEL _cmd, UIFocusUpdateContext *ctx) {
  TVGenericWebCursorOverlay *overlay = findActiveOverlayForVC(self);
  if (overlay && !self.presentedViewController && !overlay.hostVC.presentedViewController) {
    return (ctx.nextFocusedView == overlay.focusSink);
  }
  return g_origVCShouldUpdateFocus ? g_origVCShouldUpdateFocus(self, _cmd, ctx) : YES;
}

static void (*g_origVCPressesBegan)(id, SEL, NSSet<UIPress *> *, UIPressesEvent *) = NULL;
static void hook_VCPressesBegan(UIViewController *self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
  TVGenericWebCursorOverlay *overlay = findActiveOverlayForVC(self);
  if (overlay && [overlay handlePressesBegan:presses]) return;
  if (g_origVCPressesBegan) g_origVCPressesBegan(self, _cmd, presses, event);
}

static void (*g_origVCPressesEnded)(id, SEL, NSSet<UIPress *> *, UIPressesEvent *) = NULL;
static void hook_VCPressesEnded(UIViewController *self, SEL _cmd, NSSet<UIPress *> *presses, UIPressesEvent *event) {
  TVGenericWebCursorOverlay *overlay = findActiveOverlayForVC(self);
  if (overlay && [overlay handlePressesEnded:presses]) return;
  if (g_origVCPressesEnded) g_origVCPressesEnded(self, _cmd, presses, event);
}

static void installGenericWKWebViewHooks(void) {
  Class vcCls = [UIViewController class];
  Method m1 = class_getInstanceMethod(vcCls, @selector(viewDidAppear:));
  if (m1) g_origVCViewDidAppear = (void (*)(id, SEL, BOOL))method_setImplementation(m1, (IMP)hook_VCViewDidAppear);

  Method m2 = class_getInstanceMethod(vcCls, @selector(viewWillDisappear:));
  if (m2) g_origVCViewWillDisappear = (void (*)(id, SEL, BOOL))method_setImplementation(m2, (IMP)hook_VCViewWillDisappear);

  Method m3 = class_getInstanceMethod(vcCls, @selector(preferredFocusEnvironments));
  if (m3) g_origVCPrefFocus = (id (*)(id, SEL))method_setImplementation(m3, (IMP)hook_VCPrefFocus);

  Method m4 = class_getInstanceMethod(vcCls, @selector(shouldUpdateFocusInContext:));
  if (m4) g_origVCShouldUpdateFocus = (BOOL (*)(id, SEL, id))method_setImplementation(m4, (IMP)hook_VCShouldUpdateFocus);

  Method m5 = class_getInstanceMethod(vcCls, @selector(pressesBegan:withEvent:));
  if (m5) g_origVCPressesBegan = (void (*)(id, SEL, NSSet<UIPress *> *, UIPressesEvent *))method_setImplementation(m5, (IMP)hook_VCPressesBegan);

  Method m6 = class_getInstanceMethod(vcCls, @selector(pressesEnded:withEvent:));
  if (m6) g_origVCPressesEnded = (void (*)(id, SEL, NSSet<UIPress *> *, UIPressesEvent *))method_setImplementation(m6, (IMP)hook_VCPressesEnded);
}

static IMP g_origWKLoadRequest = NULL;
static id hook_WKLoadRequest(id self, SEL _cmd, NSURLRequest *req) {
  authLog("WKWebView loadRequest: %s", req.URL.absoluteString.UTF8String ?: "(null)");
  return g_origWKLoadRequest ? ((id (*)(id, SEL, id))g_origWKLoadRequest)(self, _cmd, req) : nil;
}

__attribute__((constructor))
static void installAuthCompatShims(void) {
  dlopen("/System/Library/Frameworks/AuthenticationServices.framework/AuthenticationServices", RTLD_NOW);
  dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW);

  registerFallbackAuthClass("ASWebAuthenticationSession");
  registerFallbackAuthClass("SFAuthenticationSession");
  installGenericWKWebViewHooks();

  Class wkCls = objc_getClass("WKWebView");
  if (wkCls) {
    Method lr = class_getInstanceMethod(wkCls, sel_registerName("loadRequest:"));
    if (lr) g_origWKLoadRequest = method_setImplementation(lr, (IMP)hook_WKLoadRequest);
  }
}

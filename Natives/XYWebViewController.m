#import "XYWebViewController.h"
#import "XYBridge.h"
#import <WebKit/WebKit.h>

@interface XYWebViewController () <WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler>
@property(nonatomic, readwrite) WKWebView *webView;
@property(nonatomic) XYBridge *bridge;
@property(nonatomic) CGFloat keyboardHeight;
@end

@implementation XYWebViewController

#pragma mark - JS shim

static NSString *const kXYShim = @"(function(){\n"
"  if (window.Android) { return; }\n"
"  function call(name, args) {\n"
"    try {\n"
"      var raw = window.prompt('__xycl__' + JSON.stringify({m: name, a: args}), '');\n"
"      if (raw === null || raw === '') { return null; }\n"
"      var res = JSON.parse(raw);\n"
"      if (res && res.e) { console.error('[XYCL] ' + name + ' failed: ' + res.e); return null; }\n"
"      return (res && Object.prototype.hasOwnProperty.call(res, 'v')) ? res.v : null;\n"
"    } catch (err) { console.error('[XYCL] ' + name + ' bridge error: ' + err); return null; }\n"
"  }\n"
"  var post = function(name, args) {\n"
"    try {\n"
"      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.xycl) {\n"
"        window.webkit.messageHandlers.xycl.postMessage({m: name, a: args});\n"
"        return true;\n"
"      }\n"
"    } catch (e) {}\n"
"    return false;\n"
"  };\n"
"  var xyPending = {}, xySeq = 0;\n"
"  window.__xyFetchDone = function(id, status, text) {\n"
"    var cb = xyPending[id];\n"
"    if (!cb) { return; }\n"
"    delete xyPending[id];\n"
"    try { cb(text, status); } catch (e) { console.error('[XYCL] fetch callback error: ' + e); }\n"
"  };\n"
"  function httpGet(url, cb) {\n"
"    var id = ++xySeq;\n"
"    xyPending[id] = cb;\n"
"    if (post('__fetchAsync', [url, id])) { return; }\n"
"    delete xyPending[id];\n"
"    window.setTimeout(function() {\n"
"      var t = '';\n"
"      try { t = call('fetchText', [url]); } catch (e) { t = ''; }\n"
"      cb(typeof t === 'string' ? t : '', (typeof t === 'string' && t.length) ? 200 : 0);\n"
"    }, 0);\n"
"  }\n"
"  window.Android = new Proxy({}, { get: function(t, key) {\n"
"    if (typeof key !== 'string') { return undefined; }\n"
"    return function() { return call(key, Array.prototype.slice.call(arguments)); };\n"
"  }});\n"
"  // localStorage: in-memory copy + async mirror to NSUserDefaults (defineProperty is required; plain assignment silently fails).\n"
"  (function(){\n"
"    var mem = {};\n"
"    try { var seed = call('__storage_load', []); if (seed && typeof seed === 'object') { mem = seed; } } catch (e) {}\n"
"    var shim = {\n"
"      getItem: function(k) { k = String(k); return Object.prototype.hasOwnProperty.call(mem, k) ? mem[k] : null; },\n"
"      setItem: function(k, v) { k = String(k); mem[k] = String(v); if (!post('__storage_set', [k, mem[k]])) { call('__storage_set', [k, mem[k]]); } },\n"
"      removeItem: function(k) { k = String(k); delete mem[k]; if (!post('__storage_del', [k])) { call('__storage_del', [k]); } },\n"
"      clear: function() { mem = {}; if (!post('__storage_clear', [])) { call('__storage_clear', []); } },\n"
"      key: function(i) { return Object.keys(mem)[i] || null; }\n"
"    };\n"
"    Object.defineProperty(shim, 'length', { get: function(){ return Object.keys(mem).length; } });\n"
"    try { Object.defineProperty(window, 'localStorage', { value: shim, configurable: true, writable: false }); }\n"
"    catch (e) { window.__xyStorage = shim; }\n"
"    window.__xyLocalStorage = shim;\n"
"  })();\n"
"  // WKWebView blocks cross-origin XHR/fetch from file:// (Android WebView used setAllowUniversalAccessFromFileURLs).\n"
"  // http(s) GET goes through the async native bridge so the UI thread never blocks on the network.\n"
"  (function(){\n"
"    var NativeXHR = window.XMLHttpRequest;\n"
"    window.__xyNativeFetch = window.fetch ? window.fetch.bind(window) : null;\n"
"    function XYHttp(){ this._rs = 0; this._status = 0; this._text = ''; this._x = null; this.onload = null; this.onerror = null; this.onprogress = null; this.onreadystatechange = null; this.withCredentials = false; this.timeout = 0; }\n"
"    Object.defineProperty(XYHttp.prototype, 'readyState', { get: function(){ return this._x ? this._x.readyState : this._rs; } });\n"
"    Object.defineProperty(XYHttp.prototype, 'status', { get: function(){ return this._x ? this._x.status : this._status; } });\n"
"    Object.defineProperty(XYHttp.prototype, 'responseText', { get: function(){ return this._x ? this._x.responseText : this._text; } });\n"
"    Object.defineProperty(XYHttp.prototype, 'response', { get: function(){ return this._x ? this._x.response : this._text; } });\n"
"    Object.defineProperty(XYHttp.prototype, 'responseURL', { get: function(){ return this._x ? this._x.responseURL : this._url; } });\n"
"    XYHttp.prototype.open = function(m, u){\n"
"      this._url = String(u);\n"
"      this._method = (m || 'GET').toString().toUpperCase();\n"
"      this._direct = !(/^https?:/i.test(this._url) && this._method === 'GET');\n"
"      if (this._direct) {\n"
"        this._x = new NativeXHR();\n"
"        this._x.open(m, u, true);\n"
"        var self = this;\n"
"        this._x.onload = function(){ if (self.onload) self.onload(); };\n"
"        this._x.onerror = function(){ if (self.onerror) self.onerror(); };\n"
"        this._x.onprogress = function(e){ if (self.onprogress) self.onprogress(e); };\n"
"        this._x.onreadystatechange = function(){ if (self.onreadystatechange) self.onreadystatechange(); };\n"
"      }\n"
"    };\n"
"    XYHttp.prototype.setRequestHeader = function(k, v){ if (this._x) this._x.setRequestHeader(k, v); };\n"
"    XYHttp.prototype.getAllResponseHeaders = function(){ return this._x ? this._x.getAllResponseHeaders() : ''; };\n"
"    XYHttp.prototype.abort = function(){ if (this._x) this._x.abort(); this._aborted = true; };\n"
"    XYHttp.prototype.send = function(body){\n"
"      if (this._direct) { if (this._x) this._x.send(body); return; }\n"
"      var self = this;\n"
"      self._rs = 2;\n"
"      try { if (self.onreadystatechange) self.onreadystatechange(); } catch (e) {}\n"
"      httpGet(self._url, function(text, status){\n"
"        if (self._aborted) { return; }\n"
"        self._text = (typeof text === 'string') ? text : '';\n"
"        self._status = status ? status : (self._text.length ? 200 : 0);\n"
"        self._rs = 4;\n"
"        try { if (self.onreadystatechange) self.onreadystatechange(); } catch (e) {}\n"
"        try {\n"
"          if (self._status >= 200 && self._status < 300 && self._text.length) { if (self.onload) self.onload(); }\n"
"          else if (self.onerror) self.onerror();\n"
"        } catch (e) {}\n"
"      });\n"
"    };\n"
"    window.XMLHttpRequest = XYHttp;\n"
"    window.fetch = function(input, init){\n"
"      var url = String(input && input.url ? input.url : input);\n"
"      var method = (init && init.method) ? String(init.method).toUpperCase() : 'GET';\n"
"      if (!/^https?:/i.test(url) || method !== 'GET') {\n"
"        var nativeFetch = window.__xyNativeFetch;\n"
"        if (nativeFetch) return nativeFetch(input, init);\n"
"        return Promise.reject(new Error('fetch not supported for ' + url));\n"
"      }\n"
"      return new Promise(function(resolve, reject){\n"
"        httpGet(url, function(text, status){\n"
"          if (!status || status < 200 || status >= 300) { reject(new Error('HTTP ' + status)); return; }\n"
"          var t = (typeof text === 'string') ? text : '';\n"
"          resolve({ ok: true, status: status, url: url, text: function(){ return Promise.resolve(t); },\n"
"                    json: function(){ return Promise.resolve(JSON.parse(t)); } });\n"
"        });\n"
"      });\n"
"    };\n"
"  })();\n"
"  document.addEventListener('contextmenu', function(e){ e.preventDefault(); });\n"
"})();";

static NSString *const kXYStyle = @"(function(){"
"var s = document.createElement('style');"
"s.textContent = 'html,body{-webkit-user-select:none;-webkit-touch-callout:none;-webkit-tap-highlight-color:transparent;} "
"input,textarea{-webkit-user-select:text;} "
"::-webkit-scrollbar{width:0;height:0;}';"
"document.documentElement.appendChild(s);"
"})();";

#pragma mark - Web assets

// 与安卓 assets/ 里的前端保持一致：bundle 只带一份只读副本，首次启动同步到 Documents/xyweb，
// 之后 UI 资源（背景/音效/图标）和 GAME_DIR 都在同一个可读目录里，方便以后热更新 HTML。
static NSString *const kXYWebAssetsVersion = @"2";

- (NSString *)syncWebAssets {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSHomeDirectory();
    NSString *webRoot = [docs stringByAppendingPathComponent:@"xyweb"];
    NSString *marker = [webRoot stringByAppendingPathComponent:@".version"];

    NSString *current = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil];
    if ([current stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length
        && [[current stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] isEqualToString:kXYWebAssetsVersion]) {
        return webRoot;
    }

    [fm removeItemAtPath:webRoot error:nil];
    [fm createDirectoryAtPath:webRoot withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *bundleRoot = [NSBundle mainBundle].resourcePath;
    NSArray<NSString *> *files = @[@"xyapp.html", @"icon.png", @"mslogo.png", @"pojavtext.png", @"default_controls.json"];
    NSArray<NSString *> *dirs = @[@"loader_icons", @"sounds", @"bg"];
    for (NSString *name in files) {
        NSString *src = [bundleRoot stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:src]) {
            [fm copyItemAtPath:src toPath:[webRoot stringByAppendingPathComponent:name] error:nil];
        } else {
            NSLog(@"[XYCL] web asset missing: %@", name);
        }
    }
    for (NSString *name in dirs) {
        NSString *src = [bundleRoot stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:src]) {
            [fm copyItemAtPath:src toPath:[webRoot stringByAppendingPathComponent:name] error:nil];
        }
    }
    [kXYWebAssetsVersion writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"[XYCL] web assets synced to %@", webRoot);
    return webRoot;
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.allowsInlineMediaPlayback = YES;
    config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    if (@available(iOS 14.0, *)) {
        config.defaultWebpagePreferences.allowsContentJavaScript = YES;
    }
    WKUserContentController *controller = [WKUserContentController new];
    [controller addUserScript:[[WKUserScript alloc] initWithSource:kXYShim
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:NO]];
    [controller addUserScript:[[WKUserScript alloc] initWithSource:kXYStyle
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                  forMainFrameOnly:YES]];
    [controller addScriptMessageHandler:self name:@"xycl"];
    config.userContentController = controller;
    if (@available(iOS 14.0, *)) {
        config.limitsNavigationsToAppBoundDomains = NO;
    }

    CGFloat top = self.view.safeAreaInsets.top;
    CGRect frame = self.view.bounds;
    frame.origin.y = top;
    frame.size.height -= top;

    self.webView = [[WKWebView alloc] initWithFrame:frame configuration:config];
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.UIDelegate = self;
    self.webView.navigationDelegate = self;
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.webView.allowsBackForwardNavigationGestures = NO;
    self.webView.opaque = NO;
    self.webView.backgroundColor = UIColor.blackColor;
    if (@available(iOS 11.0, *)) {
        self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    [self.view addSubview:self.webView];

    self.bridge = [[XYBridge alloc] initWithController:self];
    [self.bridge bootstrap];

    NSString *webRoot = [self syncWebAssets];
    NSURL *readRoot = [NSURL fileURLWithPath:NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSHomeDirectory()
                                  isDirectory:YES];
    NSURL *url = [NSURL fileURLWithPath:[webRoot stringByAppendingPathComponent:@"xyapp.html"]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        // readRoot 必须是 Documents：自定义背景、视频、皮肤都靠 file:// 直接加载（GAME_DIR 也在 Documents 里）。
        // 因此 UI 资源要先从 bundle 同步到 Documents/xyweb，WKWebView 才允许读（loadFileURL 要求文件在被授权目录内）。
        [self.webView loadFileURL:url allowingReadAccessToURL:readRoot];
    } else {
        NSLog(@"[XYCL] xyapp.html missing from bundle resources");
    }

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.webView.configuration.userContentController removeAllUserScripts];
    [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"xycl"];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // safeAreaInsets 在 viewDidLoad 里还是 0，必须在这里才算得对（刘海/灵动岛）。
    [self applyLayout];
}

- (void)applyLayout {
    CGRect frame = self.view.bounds;
    CGFloat top = self.view.safeAreaInsets.top;
    frame.origin.y = top;
    frame.size.height = MAX(0, frame.size.height - top - self.keyboardHeight);
    self.webView.frame = frame;
}

#pragma mark - Keyboard

- (void)keyboardWillChange:(NSNotification *)note {
    CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat overlap = MAX(0, CGRectGetMaxY(self.view.bounds) - CGRectGetMinY(end));
    if (fabs(overlap - self.keyboardHeight) < 1) return;
    self.keyboardHeight = overlap;
    [self applyKeyboardHeight:overlap];
}

- (void)keyboardWillHide:(NSNotification *)note {
    if (self.keyboardHeight == 0) return;
    self.keyboardHeight = 0;
    [self applyKeyboardHeight:0];
}

- (void)applyKeyboardHeight:(CGFloat)height {
    [UIView animateWithDuration:0.2 animations:^{
        [self applyLayout];
    }];
}

#pragma mark - WKUIDelegate

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(YES); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(NO); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

/// Synchronous Java-style bridge: every Android.xxx() call arrives here.
- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString *_Nullable))completionHandler {
    if (![prompt hasPrefix:@"__xycl__"]) {
        completionHandler(defaultText);
        return;
    }
    NSString *payload = [prompt substringFromIndex:8];
    NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
    id request = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![request isKindOfClass:NSDictionary.class]) {
        completionHandler(@"{\"e\":\"bad request\"}");
        return;
    }
    NSString *method = request[@"m"];
    NSArray *args = request[@"a"];
    if (![args isKindOfClass:NSArray.class]) args = @[];

    id result = nil;
    @try {
        result = [self.bridge call:method args:args];
    } @catch (NSException *e) {
        NSLog(@"[XYCL] bridge %@ raised %@: %@", method, e.name, e.reason);
        result = @{@"__error": e.reason ?: @"exception"};
    }

    if ([result isKindOfClass:NSDictionary.class] && ((NSDictionary *)result)[@"__error"]) {
        NSDictionary *envelope = @{@"e": ((NSDictionary *)result)[@"__error"]};
        NSData *out = [NSJSONSerialization dataWithJSONObject:envelope options:0 error:nil];
        completionHandler(out ? [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] : @"{\"e\":\"encode failed\"}");
        return;
    }
    id value = result;
    if (value == nil) value = NSNull.null;
    NSDictionary *envelope = @{@"v": value};
    NSData *out = [NSJSONSerialization dataWithJSONObject:envelope options:0 error:nil];
    completionHandler(out ? [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] : @"{\"e\":\"encode failed\"}");
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.body isKindOfClass:NSDictionary.class]) {
        [self.bridge handleAsyncMessage:message.body];
    }
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    if ([url.scheme isEqualToString:@"http"] || [url.scheme isEqualToString:@"https"]) {
        if (navigationAction.navigationType == WKNavigationTypeLinkActivated) {
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
            decisionHandler(WKNavigationActionPolicyCancel);
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    NSLog(@"[XYCL] webview load failed: %@", error);
}

#pragma mark - Public

- (void)evalJS:(NSString *)js {
    if (!js.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
            if (error) NSLog(@"[XYCL] evaluateJavaScript error: %@ (%@)", error, js);
        }];
    });
}

@end
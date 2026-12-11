#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class WKWebView;

/// Root controller that hosts the original XYCL launcher UI (xyapp.html) inside WKWebView
/// and exposes the Android.* JS bridge through a synchronous prompt() tunnel.
@interface XYWebViewController : UIViewController
/// The web view hosting xyapp.html.
@property(nonatomic, readonly) WKWebView *webView;
/// Evaluates javascript on the main thread.
- (void)evalJS:(NSString *)js;
@end

NS_ASSUME_NONNULL_END

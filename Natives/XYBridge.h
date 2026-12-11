#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class XYWebViewController;

/// Native implementation of the Android XYBridge (90 @JavascriptInterface methods)
/// exposed to xyapp.html through the WKWebView prompt tunnel.
@interface XYBridge : NSObject

- (instancetype)initWithController:(XYWebViewController *)controller;

/// Creates the game directory layout and seeds defaults. Call once before loading the page.
- (void)bootstrap;

/// Synchronous dispatch: returns a JSON-serializable value.
- (id)call:(NSString *)method args:(NSArray *)args;

/// Messages posted from JS via webkit.messageHandlers.xycl.postMessage (used by long tasks).
- (void)handleAsyncMessage:(NSDictionary *)body;

@end

NS_ASSUME_NONNULL_END

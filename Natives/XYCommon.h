#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class XYWebViewController;

// Shared helpers for the XYCL iOS bridge.
// These mirror the Android LauncherActivity path/preferences behaviour.

/// $AME_HOME (Documents or Documents/AngelAuraAmethyst when not sandboxed).
NSString *XYHomeDir(void);
/// $GAME_DIR (the .minecraft directory Amethyst chdirs into).
NSString *XYGameDir(void);
/// Resolves a bridge path: absolute paths pass through, everything else is
/// relative to the .minecraft directory (same rule as Android getDownloadDir()).
NSString *XYPathInGame(NSString * _Nullable relative);

/// JSON serialization; strings pass through untouched, nil becomes @"".
NSString *XYJSONString(id _Nullable object);
id XYParseJSON(NSString * _Nullable text);

NSUserDefaults *XYDefaults(void);
NSString *XYStringDefault(NSString *key, NSString * _Nullable fallback);
/// Normalizes a JS argument (string / number / NSNull / nil) to an NSString.
NSString *XYValueString(id _Nullable value);
BOOL XYBoolValue(id _Nullable value);
NSInteger XYIntValue(id _Nullable value);

/// Registers the web view used for Java->JS callbacks (window.<fn>(args...)).
void XYSetWebTarget(XYWebViewController * _Nullable controller);
/// Calls window.<function>(args...) asynchronously on the main queue.
void XYJS(NSString *function, NSArray * _Nullable args);
/// Appends a line to <AME_HOME>/xy_ui.log (mirrors Android uiLog()).
void XYLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

NS_ASSUME_NONNULL_END

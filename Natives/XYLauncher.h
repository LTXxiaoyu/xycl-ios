#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^XYProgressHandler)(double fraction, NSString *label);
typedef void (^XYLaunchCompletion)(BOOL ok, NSString * _Nullable message);

/// Starts (or resumes) a Minecraft launch the same way LauncherNavigationController does,
/// but driven from the XYBridge (`launchGame`) instead of the native UIKit launcher.
@interface XYLauncher : NSObject

+ (void)launchVersion:(NSString *)version
             renderer:(NSString *)renderer
               memory:(NSInteger)memoryMB
              jvmArgs:(NSString *)jvmArgs
             progress:(nullable XYProgressHandler)progress
           completion:(nullable XYLaunchCompletion)completion;

/// $AME_HOME (set by main.m), or Documents as a fallback.
+ (NSString *)ameHome;
/// $GAME_DIR (set by main.m), i.e. .../Library/Application Support/minecraft.
+ (NSString *)gameDir;

/// Maps a UI renderer id ("mobileglues", "mtl_angle", "gl4es", "vk_zink")
/// to the dylib name Amethyst expects in RENDERER / the profile key.
+ (NSString *)dylibNameForRenderer:(NSString *)renderer;

@end

NS_ASSUME_NONNULL_END

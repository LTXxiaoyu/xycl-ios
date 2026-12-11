#pragma once
#import <Foundation/Foundation.h>
#import "XYBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// Modrinth 网络功能（对应 LauncherActivity 的 searchMods / searchModsAsync /
/// installModWith / installModWithType / installModFromModrinth / getModVersions /
/// getModDeps / cancelModCheck / checkModConflicts）。
@interface XYBridge (XYModsNet)
- (id)xySearchMods:(NSArray *)args;
- (id)xySearchModsAsync:(NSArray *)args;
- (id)xyInstallModWith:(NSArray *)args;
- (id)xyInstallModWithType:(NSArray *)args;
- (id)xyInstallModFromModrinth:(NSArray *)args;
- (id)xyGetModVersions:(NSArray *)args;
- (id)xyGetModDeps:(NSArray *)args;
- (id)xyCancelModCheck:(NSArray *)args;
- (id)xyCheckModConflicts:(NSArray *)args;
@end

NS_ASSUME_NONNULL_END

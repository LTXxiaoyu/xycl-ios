#pragma once
#import <Foundation/Foundation.h>
#import "XYBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// 本地模组管理（对应 LauncherActivity 的 listMods / getModsDir / deleteMod /
/// setModEnabled / importMod / importModPath）。
@interface XYBridge (XYModsLocal)
- (id)xyListMods:(NSArray *)args;
- (id)xyGetModsDir:(NSArray *)args;
- (id)xyDeleteMod:(NSArray *)args;
- (id)xySetModEnabled:(NSArray *)args;
- (id)xyImportMod:(NSArray *)args;
- (id)xyImportModPath:(NSArray *)args;
@end

NS_ASSUME_NONNULL_END

#pragma once
#import <Foundation/Foundation.h>
#import "XYBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// YES while installLoader is running (mirrors Android LoaderInstallService.isInstalling()).
BOOL XYLoaderIsInstalling(void);

/// 加载器安装/版本列表（对应 LauncherActivity 的 installLoader / getLoaderVersions）。
@interface XYBridge (XYLoader)
- (void)xyInstallLoader:(NSArray *)args;
- (void)xyGetLoaderVersions:(NSArray *)args;
@end

NS_ASSUME_NONNULL_END

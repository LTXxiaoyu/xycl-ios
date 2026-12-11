#pragma once
#import <Foundation/Foundation.h>
#import "XYBridge.h"

/// 账户 / 多人房间 / 下载与文件 / 控制布局。
/// 对应 LauncherActivity.XYBridge 中的 18 个 @JavascriptInterface 方法，
/// 实现在 XYSystem.m 的 @implementation XYBridge (XYSystem) 中。
@interface XYBridge (XYSystem)

// 账户（写 $AME_HOME/accounts/<name>.json）
- (id)xyListAccounts:(NSArray *)args;
- (id)xyCreateAccount:(NSArray *)args;
- (id)xySelectAccount:(NSArray *)args;
- (id)xyDeleteAccount:(NSArray *)args;
- (id)xyMicrosoftLogin:(NSArray *)args;

// 多人房间（TCP 25565，协议自洽，不与安卓互通）
- (id)xyStartRoom:(NSArray *)args;
- (id)xyStopRoom:(NSArray *)args;
- (id)xyRoomStatus:(NSArray *)args;
- (id)xyJoinRoom:(NSArray *)args;
- (id)xyTestPort:(NSArray *)args;
- (id)xyGetLocalIp:(NSArray *)args;

// 下载与文件
- (id)xyDownloadFile:(NSArray *)args;
- (id)xyPlaySoundFile:(NSArray *)args;
- (id)xyOpenSkinFolder:(NSArray *)args;

// 控制布局
- (id)xyOpenControlsEditor:(NSArray *)args;
- (id)xyResetControlLayout:(NSArray *)args;
- (id)xyExportControls:(NSArray *)args;
- (id)xyImportControlPath:(NSArray *)args;

@end

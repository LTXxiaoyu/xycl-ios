#pragma once
#import <Foundation/Foundation.h>

/// 从 $GAME_DIR/logs/latest.log 里读 Minecraft 的局域网端口。
/// 先找 "Started serving on (\\d{2,5})"（正则，取最后一个匹配），
/// 找不到再找 "Local game hosted on port (\\d{2,5})"。只读文件末尾 250000 字节。
/// 找不到返回 0。
NSInteger XYFindLanPortFromLog(NSString *gameDir);

/// 把 (port, localIP) 映射到公网。成功返回 @"<公网IP>:<port>"；失败返回 nil。
/// 失败原因写入 XYUPnPLastError()，取值必须是下列之一（与安卓端完全一致）：
///   "no_router" / "no_upnp_service" / "no_public_ip" / "cg_nat" / 异常类名风格的大驼峰单词（如 "SocketTimeoutException"）
NSString *XYUPnPMap(NSInteger port, NSString *localIP);

/// 删除映射（失败静默）。端口没映射过要能安全返回。
void XYUPnPUnmap(NSInteger port);

/// 上一次失败原因（线程安全，主线程调用即可）；未失败返回 @""。
NSString *XYUPnPLastError(void);

/// 清空缓存的网关服务信息（下次 Map 重新 SSDP 发现）。退出房间时调用。
void XYUPnPReset(void);

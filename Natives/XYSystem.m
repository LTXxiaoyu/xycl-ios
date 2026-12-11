#import "XYSystem.h"
#import "XYBridge.h"
#import "XYCommon.h"
#import "XYUPnP.h"
#import "LauncherPreferences.h"
#import "CustomControlsViewController.h"
#import "customcontrols/CustomControlsUtils.h"
#import "authenticator/BaseAuthenticator.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netdb.h>
#import <netinet/in.h>
#import <string.h>
#import <sys/select.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

// 账户 / 多人房间 / 下载与文件 / 控制布局。
// 这是一组 XYBridge 分类方法，全部由 xyapp.html 通过 prompt 同步隧道调用，
// 方法体内不允许抛出异常，失败一律返回 B.0 约定的空值。

static const NSTimeInterval kXYPortTestTimeout = 4.0;   // 与安卓 testPort 的 4 秒一致

static AVAudioPlayer *gXYSoundPlayer = nil;

#pragma mark - 基础工具

/// 取当前最顶层控制器（XYBridge 的 controller 属性是私有的，分类里不能直接访问）。
static UIViewController *XYSystemTopViewController(void) {
    UIWindow *window = nil;
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
        if (candidate.isKeyWindow) { window = candidate; break; }
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

/// 账户目录：$AME_HOME/accounts（等价安卓 DIR_ACCOUNT_NEW）。
static NSString *XYAccountsDirectory(void) {
    return [XYHomeDir() stringByAppendingPathComponent:@"accounts"];
}

static NSString *XYAccountPath(NSString *name) {
    return [XYAccountsDirectory() stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"json"]];
}

static NSDictionary *XYReadJSONDictionary(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:NSDictionary.class] ? (NSDictionary *)object : nil;
}

static BOOL XYWriteJSONDictionary(NSDictionary *json, NSString *path) {
    if (![NSJSONSerialization isValidJSONObject:json]) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    if (!data) return NO;
    return [data writeToFile:path atomically:YES];
}

static NSString *XYErrorJSON(NSString *message) {
    return XYJSONString(@{ @"ok": @NO, @"err": (message.length ? message : @"unknown") });
}

/// 账户列表（字典序）——等价安卓 accountNames()。
static NSArray<NSString *> *XYAccountNames(void) {
    NSArray<NSString *> *contents = [NSFileManager.defaultManager contentsOfDirectoryAtPath:XYAccountsDirectory() error:nil];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *file in contents) {
        if (![file.pathExtension.lowercaseString isEqualToString:@"json"]) continue;
        NSString *name = file.stringByDeletingPathExtension;
        if (name.length) [names addObject:name];
    }
    [names sortUsingSelector:@selector(compare:)];   // 字典序，与 Arrays.sort 一致
    return names;
}

static NSString *XYCurrentAccountName(void) {
    id value = getPrefObject(@"internal.selected_account");
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

/// 类型判定：微软账户落盘有 expiresAt/msaRefreshToken，离线账户没有。
static NSString *XYAccountType(NSDictionary *json) {
    if (XYBoolValue(json[@"isMicrosoft"])) return @"ms";
    id expires = json[@"expiresAt"];
    if ([expires isKindOfClass:NSNumber.class] && [(NSNumber *)expires longValue] != 0) return @"ms";
    id refresh = json[@"msaRefreshToken"];
    if ([refresh isKindOfClass:NSString.class] && [(NSString *)refresh length] > 1) return @"ms";
    return @"offline";
}

/// {"ok":true,"current":"<名>","accounts":[{name,type}]} —— 等价安卓 accountsJson()。
static NSString *XYAccountsJSON(void) {
    NSMutableArray<NSDictionary *> *accounts = [NSMutableArray array];
    for (NSString *name in XYAccountNames()) {
        NSDictionary *json = XYReadJSONDictionary(XYAccountPath(name)) ?: @{};
        [accounts addObject:@{ @"name": name, @"type": XYAccountType(json) }];
    }
    return XYJSONString(@{ @"ok": @YES, @"current": XYCurrentAccountName(), @"accounts": accounts });
}

/// 设为当前账户：偏好键 internal.selected_account（Amethyst 原生账户列表读它）。
static void XYSelectAccount(NSString *name) {
    setPrefObject(@"internal.selected_account", name.length ? name : @"");
    BaseAuthenticator.current = name.length ? [BaseAuthenticator loadSavedName:name] : nil;
}

#pragma mark - 网络工具

/// 局域网 IPv4：优先 en0，否则第一个非 loopback 地址。
static NSString *XYLocalIPv4(void) {
    struct ifaddrs *addrs = NULL;
    if (getifaddrs(&addrs) != 0 || !addrs) return @"";
    NSString *fallback = @"";
    NSString *result = @"";
    for (struct ifaddrs *ifa = addrs; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        char text[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, text, sizeof(text))) continue;
        NSString *ip = [NSString stringWithUTF8String:text];
        if (!ip.length || [ip hasPrefix:@"127."]) continue;
        NSString *name = ifa->ifa_name ? [NSString stringWithUTF8String:ifa->ifa_name] : @"";
        if ([name isEqualToString:@"en0"]) { result = ip; break; }
        if (!fallback.length) fallback = ip;
    }
    freeifaddrs(addrs);
    return result.length ? result : fallback;
}

/// 非阻塞 connect + select 测端口（等价安卓 testPort 的 Socket.connect 超时语义）。
/// 成功返回 YES；失败时 error 给出 timeout / refused / 其他 errno 文本（去掉单引号）。
static BOOL XYConnectCheck(NSString *host, NSInteger port, NSTimeInterval timeout, NSString **error) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *head = NULL;
    NSString *portText = [NSString stringWithFormat:@"%ld", (long)port];
    int rc = getaddrinfo(host.UTF8String, portText.UTF8String, &hints, &head);
    if (rc != 0 || !head) {
        if (error) *error = @"unknown host";
        return NO;
    }
    BOOL connected = NO;
    NSString *failure = @"timeout";
    for (struct addrinfo *ai = head; ai && !connected; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) {
            failure = [NSString stringWithFormat:@"socket %s", strerror(errno)];
            continue;
        }
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int ret = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (ret == 0) {
            connected = YES;
        } else if (errno != EINPROGRESS) {
            failure = [NSString stringWithFormat:@"%s", strerror(errno)];
        } else {
            fd_set writeSet;
            fd_set errorSet;
            FD_ZERO(&writeSet);
            FD_ZERO(&errorSet);
            FD_SET(fd, &writeSet);
            FD_SET(fd, &errorSet);
            struct timeval tv;
            tv.tv_sec = (time_t)timeout;
            tv.tv_usec = (suseconds_t)((timeout - (NSTimeInterval)tv.tv_sec) * 1000000.0);
            int selected = select(fd + 1, NULL, &writeSet, &errorSet, &tv);
            if (selected > 0) {
                int socketError = 0;
                socklen_t length = sizeof(socketError);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 && socketError == 0) {
                    connected = YES;
                } else {
                    failure = [NSString stringWithFormat:@"%s", strerror(socketError)];
                }
            } else if (selected == 0) {
                failure = @"timeout";
            } else {
                failure = [NSString stringWithFormat:@"%s", strerror(errno)];
            }
        }
        close(fd);
    }
    freeaddrinfo(head);
    if (!connected && error) {
        NSString *text = [failure stringByReplacingOccurrencesOfString:@"'" withString:@""];
        *error = text.length ? text : @"unknown";
    }
    return connected;
}

#pragma mark - 房间状态（读 MC 日志里的局域网端口 + UPnP 映射，语义同安卓 RoomManager）

static NSObject *XYRoomLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSInteger gXYRoomPort = 0;      // 已映射的局域网端口，0 表示未开房
static NSString *gXYRoomWan = @"";     // UPnP 映射到的公网地址，未映射为空
static BOOL gXYRoomMapped = NO;

/// 组装 {} 与安卓 getRoomStatus/startRoom 相同的字段：
/// {"port":n,"lan":"ip:port","wan":"ip:port|","mapped":0|1}
static NSString *XYRoomStatusJSON(void) {
    NSInteger port = 0;
    NSString *wan = @"";
    BOOL mapped = NO;
    @synchronized (XYRoomLock()) {
        port = gXYRoomPort;
        wan = gXYRoomWan;
        mapped = gXYRoomMapped;
    }
    NSString *lan = port > 0 ? [NSString stringWithFormat:@"%@:%ld", XYLocalIPv4(), (long)port] : @"";
    return XYJSONString(@{ @"port": @(port), @"lan": lan, @"wan": wan, @"mapped": mapped ? @1 : @0 });
}

#pragma mark - 下载批量聚合（等价安卓 dlPending + notifyComplete）

static NSObject *XYDownloadLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSMutableArray *gXYDownloadPending = nil;
static BOOL gXYDownloadFlushScheduled = NO;

/// 累积一个下载结果，稍后一次性回调 onDownloadBatch([[name, ok, msg], ...])。
static void XYDownloadNotify(NSString *filename, BOOL success, NSString *message) {
    NSString *name = filename.length ? filename : @"";
    NSArray *item = @[ name, @(success), (message.length ? message : @"") ];
    @synchronized (XYDownloadLock()) {
        if (!gXYDownloadPending) gXYDownloadPending = [NSMutableArray array];
        [gXYDownloadPending addObject:item];
        if (gXYDownloadFlushScheduled) return;
        gXYDownloadFlushScheduled = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *batch = nil;
        @synchronized (XYDownloadLock()) {
            batch = [gXYDownloadPending copy];
            [gXYDownloadPending removeAllObjects];
            gXYDownloadFlushScheduled = NO;
        }
        if (batch.count) XYJS(@"onDownloadBatch", @[ batch ]);
    });
}

static NSURLSession *XYDownloadSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 15;      // 安卓 read timeout
        config.timeoutIntervalForResource = 600;
        config.HTTPAdditionalHeaders = @{ @"Accept-Encoding": @"identity", @"User-Agent": @"XYCL-iOS/2.0.0" };
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

static void XYDownloadAttempt(NSURL *url, NSString *filename, NSString *target, NSInteger attempt, unsigned long long existingSize);

/// 单文件下载：先写 <target>.part，再改名为 target；失败重试 3 次。
/// 语义照安卓 downloadFile：失败但目标已存在且非空 → kept-existing（HTML 也靠 size 兜底）。
static void XYDownloadAttempt(NSURL *url, NSString *filename, NSString *target, NSInteger attempt, unsigned long long existingSize) {
    NSURLSessionDownloadTask *task = [XYDownloadSession() downloadTaskWithURL:url
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        NSInteger status = 0;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) status = ((NSHTTPURLResponse *)response).statusCode;
        BOOL httpOK = (status == 0 || (status >= 200 && status < 300));
        NSString *failure = nil;
        if (error) failure = error.localizedDescription ?: @"download failed";
        else if (!httpOK) failure = [NSString stringWithFormat:@"http %ld", (long)status];
        else if (!location) failure = @"empty response";

        if (failure) {
            if (attempt < 3) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    XYDownloadAttempt(url, filename, target, attempt + 1, existingSize);
                });
            } else {
                XYDownloadNotify(filename, existingSize > 0, existingSize > 0 ? @"kept-existing" : failure);
            }
            return;
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *part = [target stringByAppendingString:@".part"];
        [fm removeItemAtPath:part error:nil];
        NSError *moveError = nil;
        if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:part] error:&moveError]) {
            XYDownloadNotify(filename, existingSize > 0,
                             existingSize > 0 ? @"rename-kept-existing" : (moveError.localizedDescription ?: @"rename failed"));
            return;
        }
        NSDictionary *attributes = [fm attributesOfItemAtPath:part error:nil];
        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        if (size == 0) {
            [fm removeItemAtPath:part error:nil];
            if (attempt < 3) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    XYDownloadAttempt(url, filename, target, attempt + 1, existingSize);
                });
            } else {
                XYDownloadNotify(filename, existingSize > 0, existingSize > 0 ? @"kept-existing" : @"empty response");
            }
            return;
        }
        [fm removeItemAtPath:target error:nil];
        NSError *renameError = nil;
        if (![fm moveItemAtPath:part toPath:target error:&renameError]) {
            [fm removeItemAtPath:part error:nil];
            XYDownloadNotify(filename, existingSize > 0,
                             existingSize > 0 ? @"rename-kept-existing" : (renameError.localizedDescription ?: @"rename failed"));
            return;
        }
        XYDownloadNotify(filename, YES, target);   // 成功消息就是目标绝对路径，与安卓一致
    }];
    [task resume];
}

#pragma mark - 控制布局路径

static NSString *XYControlMapDirectory(void) {
    return [XYHomeDir() stringByAppendingPathComponent:@"controlmap"];
}

/// 当前布局文件名（偏好键 control.default_ctrl，PLPreferences 默认 default.json）。
static NSString *XYCurrentControlLayoutName(void) {
    id value = getPrefObject(@"control.default_ctrl");
    NSString *name = ([value isKindOfClass:NSString.class] && [(NSString *)value length]) ? (NSString *)value : @"default.json";
    // ControlLayout 的 loadControlFile: 直接拼文件名，不带扩展名会找不到文件
    if (!name.pathExtension.length) name = [name stringByAppendingPathExtension:@"json"];
    return name;
}

static NSString *XYDocumentsDirectory(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

#pragma mark - 账户

@implementation XYBridge (XYSystem)

/// listAccounts：返回 {"ok":true,"current":...,"accounts":[{name,type}]}。
- (id)xyListAccounts:(NSArray *)args {
    @try {
        return XYAccountsJSON();
    } @catch (NSException *e) {
        return XYErrorJSON(e.reason ?: e.name);
    }
}

/// createAccount(name)：trim、空名报错、超过 16 字符截断，写入离线账户并设为当前。
- (id)xyCreateAccount:(NSArray *)args {
    @try {
        NSString *raw = XYValueString(args.count > 0 ? args[0] : nil);
        NSString *name = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) return XYErrorJSON(@"名字不能为空");
        if (name.length > 16) name = [name substringToIndex:16];
        if (![NSFileManager.defaultManager createDirectoryAtPath:XYAccountsDirectory() withIntermediateDirectories:YES attributes:nil error:nil]) {
            return XYErrorJSON(@"创建账户目录失败");
        }
        // 与安卓 createAccount 落盘的字段保持一致
        NSDictionary *json = @{
            @"username": name,
            @"accessToken": @"0",
            @"clientToken": @"0",
            @"profileId": @"00000000-0000-0000-0000-000000000000",
            @"isMicrosoft": @NO,
            @"msaRefreshToken": @"0",
            @"selectedVersion": @""
        };
        if (!XYWriteJSONDictionary(json, XYAccountPath(name))) return XYErrorJSON(@"写入账户失败");
        XYSelectAccount(name);
        return XYAccountsJSON();
    } @catch (NSException *e) {
        return XYErrorJSON(e.reason ?: e.name);
    }
}

/// selectAccount(name)：账户文件存在才切换当前账户。
- (id)xySelectAccount:(NSArray *)args {
    @try {
        NSString *name = [XYValueString(args.count > 0 ? args[0] : nil)
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (name.length && [NSFileManager.defaultManager fileExistsAtPath:XYAccountPath(name)]) {
            XYSelectAccount(name);
        }
        return XYAccountsJSON();
    } @catch (NSException *e) {
        return XYErrorJSON(e.reason ?: e.name);
    }
}

/// deleteAccount(name)：删账户文件；删的是当前账户则把 current 置空。
- (id)xyDeleteAccount:(NSArray *)args {
    @try {
        NSString *name = [XYValueString(args.count > 0 ? args[0] : nil)
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) return XYAccountsJSON();
        NSDictionary *json = XYReadJSONDictionary(XYAccountPath(name));
        if (json[@"xuid"]) [MicrosoftAuthenticator clearTokenDataOfProfile:XYValueString(json[@"xuid"])];
        [NSFileManager.defaultManager removeItemAtPath:XYAccountPath(name) error:nil];
        if ([name isEqualToString:XYCurrentAccountName()]) XYSelectAccount(@"");
        return XYAccountsJSON();
    } @catch (NSException *e) {
        return XYErrorJSON(e.reason ?: e.name);
    }
}

/// microsoftLogin：iOS 版未接微软 OAuth 流程，按任务约定返回错误并弹提示
///（HTML 忽略返回值，所以必须自己让用户看见原因）。失败即失败，不回调 loadAccount。
- (id)xyMicrosoftLogin:(NSArray *)args {
    @try {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *top = XYSystemTopViewController();
            if (!top || [top isKindOfClass:UIAlertController.class]) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"微软登录"
                                                                          message:@"iOS 版暂不支持微软登录，请使用离线账户。"
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [top presentViewController:alert animated:YES completion:nil];
        });
        return XYErrorJSON(@"iOS 版暂不支持微软登录，请使用离线账户");
    } @catch (NSException *e) {
        return XYErrorJSON(e.reason ?: e.name);
    }
}

#pragma mark - 多人房间

/// startRoom：从 latest.log 里找 MC 的局域网端口，做 UPnP 映射，然后回调
/// onRoomResult({"lan":"ip:port","ok":bool,"wan":"ip:port|","msg":"错误码"})。
/// 与安卓 RoomManager.startRoom 完全同语义（含错误码 no_port/no_router/no_upnp_service/no_public_ip/cg_nat）。
- (id)xyStartRoom:(NSArray *)args {
    @try {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSInteger port = 0;
            @synchronized (XYRoomLock()) { port = gXYRoomPort; }
            if (port <= 0) port = XYFindLanPortFromLog(XYGameDir());
            if (port <= 0) {
                XYJS(@"onRoomResult", @[ XYJSONString(@{ @"lan": @"", @"ok": @NO, @"wan": @"", @"msg": @"no_port" }) ]);
                return;
            }
            NSString *ip = XYLocalIPv4();
            NSString *lan = [NSString stringWithFormat:@"%@:%ld", ip, (long)port];
            NSString *wan = XYUPnPMap(port, ip);   // 阻塞，最多约 10 秒
            NSString *msg = wan.length ? @"" : XYUPnPLastError();
            if (!msg.length) msg = @"no_router";
            @synchronized (XYRoomLock()) {
                gXYRoomPort = port;
                gXYRoomWan = wan ?: @"";
                gXYRoomMapped = wan.length > 0;
            }
            XYJS(@"onRoomResult", @[ XYJSONString(@{ @"lan": lan, @"ok": @(wan.length > 0),
                                                    @"wan": wan ?: @"", @"msg": msg }) ]);
        });
        return nil;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] startRoom failed: %@", e.reason ?: e.name);
        return nil;
    }
}

/// stopRoom：删除 UPnP 映射并清空房态（对齐安卓 stopRoom：无回调）。
/// 注意不能发 onRoomResult，否则 HTML 的 mpStopRoom 会误弹「房间已创建」。
- (id)xyStopRoom:(NSArray *)args {
    @try {
        NSInteger port = 0;
        @synchronized (XYRoomLock()) {
            port = gXYRoomPort;
            gXYRoomPort = 0;
            gXYRoomWan = @"";
            gXYRoomMapped = NO;
        }
        if (port > 0) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                XYUPnPUnmap(port);
                XYUPnPReset();
            });
        }
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

/// roomStatus：{"port":..,"lan":"ip:port","wan":"..","mapped":0|1}（对应安卓 getRoomStatus）。
- (id)xyRoomStatus:(NSArray *)args {
    @try {
        return XYRoomStatusJSON();
    } @catch (NSException *e) {
        return @"{}";
    }
}

/// joinRoom(address)：只把地址暂存起来（安卓也是只存 RoomManager.sJoinAddress），
/// 随后 HTML 会调 launchGame()，由 XYBridge 转成 -Dxycl.joinAddress → --quickPlayMultiplayer。
- (id)xyJoinRoom:(NSArray *)args {
    @try {
        NSString *address = [XYValueString(args.count > 0 ? args[0] : nil)
                             stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!address.length) return nil;
        [NSUserDefaults.standardUserDefaults setObject:address forKey:@"xycl.joinAddress"];
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

/// testPort(host, port)：4 秒超时测端口，回调 onPortTest(host, port, ok, msg)，
/// msg 语义同安卓：成功是 "<耗时>ms"，失败是 timeout / refused / unknown host。
- (id)xyTestPort:(NSArray *)args {
    @try {
        NSString *host = XYValueString(args.count > 0 ? args[0] : nil);
        NSInteger port = args.count > 1 ? XYIntValue(args[1]) : 0;
        if (!host.length || port <= 0 || port > 65535) {
            XYJS(@"onPortTest", @[ host, @(port), @NO, @"invalid address" ]);
            return nil;
        }
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSDate *start = [NSDate date];
            NSString *error = nil;
            BOOL ok = XYConnectCheck(host, port, kXYPortTestTimeout, &error);
            NSInteger elapsed = (NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0);
            NSString *msg = nil;
            if (ok) {
                msg = [NSString stringWithFormat:@"%ldms", (long)elapsed];
            } else {
                NSString *raw = (error ?: @"timeout").lowercaseString;
                if ([raw rangeOfString:@"refused"].location != NSNotFound) msg = @"refused";
                else if ([raw rangeOfString:@"timed out"].location != NSNotFound ||
                         [raw rangeOfString:@"timeout"].location != NSNotFound) msg = @"timeout";
                else if ([raw rangeOfString:@"host"].location != NSNotFound) msg = @"unknown host";
                else msg = error ?: @"timeout";
            }
            XYJS(@"onPortTest", @[ host, @(port), @(ok), msg ]);
        });
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

/// getLocalIp：en0 的 IPv4，取不到时退回第一个非 loopback 地址。
- (id)xyGetLocalIp:(NSArray *)args {
    @try {
        return XYLocalIPv4();
    } @catch (NSException *e) {
        return @"";
    }
}

#pragma mark - 下载与文件

/// downloadFile(url, filename)：后台下载到 .minecraft/<filename>，结果批量回调 onDownloadBatch。
- (id)xyDownloadFile:(NSArray *)args {
    @try {
        NSString *urlString = XYValueString(args.count > 0 ? args[0] : nil);
        NSString *filename = XYValueString(args.count > 1 ? args[1] : nil);
        if (!urlString.length || !filename.length) {
            XYDownloadNotify(filename, NO, @"bad request");
            return nil;
        }
        NSURL *url = [NSURL URLWithString:urlString];
        if (!url.scheme) {
            XYDownloadNotify(filename, NO, @"invalid url");
            return nil;
        }
        NSString *target = XYPathInGame(filename);
        NSString *parent = target.stringByDeletingLastPathComponent;
        [NSFileManager.defaultManager createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
        unsigned long long existing = 0;
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:target error:nil];
        if (attributes) existing = [attributes[NSFileSize] unsignedLongLongValue];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            XYDownloadAttempt(url, filename, target, 0, existing);
        });
        return nil;
    } @catch (NSException *e) {
        XYDownloadNotify(XYValueString(args.count > 1 ? args[1] : nil), NO, e.reason ?: e.name);
        return nil;
    }
}

/// playSoundFile(name)：对应安卓 playSoundFile，只播 mp4/wav/mp3；
/// 依次找 App 包 sounds/<name>、$AME_HOME/resources/sounds/<name>、包内同名文件，找不到静默。
- (id)xyPlaySoundFile:(NSArray *)args {
    @try {
        NSString *requested = XYValueString(args.count > 0 ? args[0] : nil);
        NSString *name = requested.lastPathComponent;
        if (!name.length) return nil;
        NSString *ext = name.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"mp4"] && ![ext isEqualToString:@"wav"] && ![ext isEqualToString:@"mp3"]) return nil;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = name.stringByDeletingPathExtension;
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        NSString *bundleSound = [NSBundle.mainBundle pathForResource:name ofType:nil inDirectory:@"sounds"];
        if (bundleSound) [candidates addObject:bundleSound];
        NSString *homeSounds = [[XYHomeDir() stringByAppendingPathComponent:@"resources"] stringByAppendingPathComponent:
                                [@"sounds" stringByAppendingPathComponent:name]];
        [candidates addObject:homeSounds];
        [candidates addObject:[[XYHomeDir() stringByAppendingPathComponent:@"resources"] stringByAppendingPathComponent:name]];
        NSString *bundleNested = [NSBundle.mainBundle pathForResource:base ofType:ext inDirectory:@"resources/sounds"];
        if (bundleNested) [candidates addObject:bundleNested];
        NSString *bundleRoot = [NSBundle.mainBundle pathForResource:base ofType:ext];
        if (bundleRoot) [candidates addObject:bundleRoot];
        NSString *path = nil;
        for (NSString *candidate in candidates) {
            if ([fm fileExistsAtPath:candidate]) { path = candidate; break; }
        }
        if (!path.length) return nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil];
        if (!player) return nil;
        gXYSoundPlayer = player;   // 静态强引用，避免播到一半被释放
        [player prepareToPlay];
        [player play];
        return nil;
    } @catch (NSException *e) {
        return nil;
    }
}

/// openSkinFolder：创建 .minecraft/skins 并用弹窗暴露路径。
/// iOS 沙盒不能像安卓 SAF 那样打开文件夹，这里返回 YES 并提示，失败返回 NO。
- (id)xyOpenSkinFolder:(NSArray *)args {
    @try {
        NSString *skins = XYPathInGame(@"skins");
        NSError *error = nil;
        BOOL ok = [NSFileManager.defaultManager createDirectoryAtPath:skins withIntermediateDirectories:YES attributes:nil error:&error];
        if (!ok && ![NSFileManager.defaultManager fileExistsAtPath:skins]) {
            XYLog(@"[XYSystem] openSkinFolder failed: %@", error.localizedDescription ?: @"unknown");
            return @NO;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *top = XYSystemTopViewController();
            if (!top || [top isKindOfClass:UIAlertController.class]) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"皮肤文件夹"
                                                                          message:skins
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"拷贝路径" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = skins;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
            [top presentViewController:alert animated:YES completion:nil];
        });
        return @YES;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] openSkinFolder exception: %@", e.reason ?: e.name);
        return @NO;
    }
}

#pragma mark - 控制布局

/// openControlsEditor：主线程模态呈现 Amethyst 的按键编辑器。
- (id)xyOpenControlsEditor:(NSArray *)args {
    @try {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *top = XYSystemTopViewController();
            if (!top || [top isKindOfClass:CustomControlsViewController.class]) return;
            generateAndSaveDefaultControl();   // 保证 default.json 存在
            CustomControlsViewController *editor = [[CustomControlsViewController alloc] init];
            editor.modalPresentationStyle = UIModalPresentationOverFullScreen;
            editor.getDefaultCtrl = ^NSString *{
                return XYCurrentControlLayoutName();
            };
            editor.setDefaultCtrl = ^(NSString *name) {
                if (name.length) setPrefObject(@"control.default_ctrl", name);
            };
            [top presentViewController:editor animated:NO completion:nil];
        });
        return nil;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] openControlsEditor exception: %@", e.reason ?: e.name);
        return nil;
    }
}

/// resetControlLayout：删掉 controlmap/default.json 与偏好后重新生成默认布局。
- (id)xyResetControlLayout:(NSArray *)args {
    @try {
        NSString *defaultPath = [XYControlMapDirectory() stringByAppendingPathComponent:@"default.json"];
        [NSFileManager.defaultManager removeItemAtPath:defaultPath error:nil];
        setPrefObject(@"control.default_ctrl", @"default.json");
        generateAndSaveDefaultControl();
        return @YES;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] resetControlLayout exception: %@", e.reason ?: e.name);
        return @NO;
    }
}

/// exportControls：把当前布局复制到 Documents 并返回其绝对路径（失败返回空串）。
- (id)xyExportControls:(NSArray *)args {
    @try {
        generateAndSaveDefaultControl();
        NSString *name = XYCurrentControlLayoutName();
        NSString *source = [XYControlMapDirectory() stringByAppendingPathComponent:name];
        if (![NSFileManager.defaultManager fileExistsAtPath:source]) {
            NSString *fallback = [XYControlMapDirectory() stringByAppendingPathComponent:@"default.json"];
            if ([NSFileManager.defaultManager fileExistsAtPath:fallback]) source = fallback;
        }
        if (![NSFileManager.defaultManager fileExistsAtPath:source]) return @"";
        NSString *documents = XYDocumentsDirectory();
        NSString *destination = [documents stringByAppendingPathComponent:source.lastPathComponent];
        [NSFileManager.defaultManager removeItemAtPath:destination error:nil];
        NSError *error = nil;
        if (![NSFileManager.defaultManager copyItemAtPath:source toPath:destination error:&error]) {
            XYLog(@"[XYSystem] exportControls failed: %@", error.localizedDescription ?: @"unknown");
            return @"";
        }
        return destination;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] exportControls exception: %@", e.reason ?: e.name);
        return @"";
    }
}

/// importControlPath(path)：把外部 json 拷进 controlmap/ 并设为当前布局，返回 YES/NO。
- (id)xyImportControlPath:(NSArray *)args {
    @try {
        NSString *path = XYValueString(args.count > 0 ? args[0] : nil);
        if ([path hasPrefix:@"file://"]) {
            NSString *decoded = [[NSURL URLWithString:path] path];
            if (decoded.length) path = decoded;
        }
        if (!path.length) return @NO;
        NSURL *sourceURL = [NSURL fileURLWithPath:path];
        BOOL scoped = [sourceURL startAccessingSecurityScopedResource];   // 文件选择器给的路径需要授权
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (scoped) [sourceURL stopAccessingSecurityScopedResource];
        if (!data.length) return @NO;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![parsed isKindOfClass:NSDictionary.class]) return @NO;

        NSString *base = path.lastPathComponent.stringByDeletingPathExtension;
        if (!base.length) base = @"imported";
        NSString *fileName = [base stringByAppendingPathExtension:@"json"];
        NSString *destination = [XYControlMapDirectory() stringByAppendingPathComponent:fileName];
        if (![NSFileManager.defaultManager createDirectoryAtPath:XYControlMapDirectory() withIntermediateDirectories:YES attributes:nil error:nil]) {
            return @NO;
        }
        [NSFileManager.defaultManager removeItemAtPath:destination error:nil];
        NSError *error = nil;
        if (![data writeToFile:destination options:NSDataWritingAtomic error:&error]) {
            XYLog(@"[XYSystem] importControlPath failed: %@", error.localizedDescription ?: @"unknown");
            return @NO;
        }
        setPrefObject(@"control.default_ctrl", fileName);
        return @YES;
    } @catch (NSException *e) {
        XYLog(@"[XYSystem] importControlPath exception: %@", e.reason ?: e.name);
        return @NO;
    }
}

@end

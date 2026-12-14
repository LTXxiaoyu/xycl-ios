#import "XYBridge.h"
#import "XYCommon.h"
#import "XYLoader.h"
#import "XYModsLocal.h"
#import "XYModsNet.h"
#import "XYSystem.h"
#import "XYWebViewController.h"
#import "XYLauncher.h"
#import "utils.h"
#import "ios_uikit_bridge.h"
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString *const kXYDefaultsCurrentVersion = @"xycl.currentVersion";
static NSString *const kXYDefaultsRenderer = @"renderer";
static NSString *const kXYDefaultsJavaArgs = @"javaArgs";
static NSString *const kXYDefaultsLang = @"langMode";
static NSString *const kXYDefaultsDark = @"darkMode";
static NSString *const kXYDefaultsSource = @"downloadSource";
static NSString *const kXYDefaultsIsolate = @"versionIsolation";
static NSString *const kXYDefaultsAllocation = @"allocation";
static NSString *const kXYDefaultsThreads = @"xy_download_threads";
static NSString *const kXYDefaultsGameLang = @"xy_game_lang";
static NSString *const kXYDefaultsDevMode = @"xy_dev_mode";
static NSString *const kXYDefaultsBackground = @"xy_background_path";
static NSString *const kXYDefaultsBackgroundKind = @"xy_background_kind";
static NSString *const kXYDefaultsGpuDriver = @"xy_gpu_driver";
static NSString *const kXYDefaultsJoinAddress = @"xycl.joinAddress";

@interface XYBridge () <UIDocumentPickerDelegate>
@property(nonatomic, weak) XYWebViewController *controller;
@property(nonatomic, copy) NSString *pendingBackgroundKind;
// 启动时的原生 HUD（HTML 只显示一个 toast，实际下载/起 JVM 都在原生侧）。
@property(nonatomic) UIView *launchHUD;
@property(nonatomic) UILabel *launchLabel;
@property(nonatomic) UIProgressView *launchProgress;
- (void)fetchTextAsync:(NSString *)urlString token:(id)token;
@end

@implementation XYBridge

- (instancetype)initWithController:(XYWebViewController *)controller {
    if ((self = [super init])) {
        _controller = controller;
        XYSetWebTarget(controller);
    }
    return self;
}

#pragma mark - Paths

#pragma mark - Paths

// XYHomeDir / XYGameDir / XYPathInGame / XYJSONString / XYParseJSON / XYDefaults /
// XYStringDefault live in XYCommon.m because the bridge categories share them.

- (void)bootstrap {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *dirs = @[XYGameDir(),
                                  [XYGameDir() stringByAppendingPathComponent:@"versions"],
                                  [XYGameDir() stringByAppendingPathComponent:@"mods"],
                                  [XYGameDir() stringByAppendingPathComponent:@"logs"],
                                  [XYGameDir() stringByAppendingPathComponent:@"background"],
                                  [XYGameDir() stringByAppendingPathComponent:@"shaderpacks"],
                                  [XYGameDir() stringByAppendingPathComponent:@"saves"]];
    for (NSString *dir in dirs) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if (![XYDefaults() objectForKey:kXYDefaultsThreads]) [XYDefaults() setInteger:8 forKey:kXYDefaultsThreads];
    if (![XYDefaults() objectForKey:kXYDefaultsRenderer]) [XYDefaults() setObject:@"mobileglues" forKey:kXYDefaultsRenderer];
    [XYDefaults() synchronize];
}

#pragma mark - Logging

- (void)appendUILog:(NSString *)line {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"MM-dd HH:mm:ss.SSS";
    });
    NSString *entry = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:NSDate.date], line ?: @""];
    NSString *path = [XYHomeDir() stringByAppendingPathComponent:@"xy_ui.log"];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (NSException *e) {
        NSLog(@"[XYCL] ui log failed: %@", e);
    }
}

#pragma mark - JS callbacks

- (void)callJS:(NSString *)function, ... NS_REQUIRES_NIL_TERMINATION {
    NSMutableArray *args = [NSMutableArray array];
    va_list ap;
    va_start(ap, function);
    id arg;
    while ((arg = va_arg(ap, id)) != nil) {
        [args addObject:arg];
    }
    va_end(ap);
    NSMutableString *js = [NSMutableString stringWithFormat:@"if(window.%@)window.%@(", function, function];
    for (NSUInteger i = 0; i < args.count; i++) {
        if (i) [js appendString:@","];
        id value = args[i];
        if ([value isKindOfClass:NSString.class]) {
            NSData *data = [NSJSONSerialization dataWithJSONObject:@[value] options:0 error:nil];
            NSString *encoded = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
            [js appendString:[encoded substringWithRange:NSMakeRange(1, encoded.length - 2)]];
        } else if ([value isKindOfClass:NSNumber.class]) {
            [js appendFormat:@"%@", value];
        } else {
            NSString *json = XYJSONString(value);
            [js appendString:json.length ? json : @"null"];
        }
    }
    [js appendString:@");"];
    [self.controller evalJS:js];
}

#pragma mark - Dispatch

- (id)call:(NSString *)method args:(NSArray *)args {
    if (![method isKindOfClass:NSString.class]) return nil;
    NSString *m = method;

    // storage mirror for the localStorage shim
    if ([m isEqualToString:@"__storage_load"]) return [self storageSnapshot];
    if ([m isEqualToString:@"__storage_set"]) { [self storageSet:args]; return @YES; }
    if ([m isEqualToString:@"__storage_del"]) { [self storageRemove:args]; return @YES; }
    if ([m isEqualToString:@"__storage_clear"]) { [self storageClear]; return @YES; }

    if ([m isEqualToString:@"getDownloadPath"]) return XYGameDir();
    if ([m isEqualToString:@"fileExists"]) return @([self xyIsFile:XYPathInGame(args.firstObject ?: @"")]);
    if ([m isEqualToString:@"fileSize"]) {
        NSString *path = XYPathInGame(args.firstObject ?: @"");
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        return attrs ? @([attrs[NSFileSize] longLongValue]) : @(-1);
    }
    if ([m isEqualToString:@"readFile"]) return [self readFile:args.firstObject ?: @""];
    if ([m isEqualToString:@"saveFile"]) return @([self saveFile:args]);
    if ([m isEqualToString:@"deleteFile"]) return @([NSFileManager.defaultManager removeItemAtPath:XYPathInGame(args.firstObject ?: @"") error:nil]);
    if ([m isEqualToString:@"listVersionDir"]) return [self listVersionDir:args.firstObject];
    if ([m isEqualToString:@"listDir"]) return [self listDirJSON:args.firstObject ext:nil];
    if ([m isEqualToString:@"listDirExt"]) return [self listDirJSON:args.firstObject ext:(args.count > 1 ? args[1] : nil)];
    if ([m isEqualToString:@"getAppVersion"]) return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"2.0.0";
    if ([m isEqualToString:@"uiLog"]) { [self appendUILog:args.firstObject]; return nil; }
    if ([m isEqualToString:@"fetchText"]) return [self fetchTextSync:args.firstObject ?: @""];
    if ([m isEqualToString:@"copyText"]) { UIPasteboard.generalPasteboard.string = args.firstObject; return nil; }
    if ([m isEqualToString:@"openUrl"]) { [self openURL:args.firstObject]; return nil; }
    if ([m isEqualToString:@"readExitTrace"]) {
        NSString *trace = [self readTextAt:[XYHomeDir() stringByAppendingPathComponent:@"xy_jvm_exit.txt"] maxLength:8000];
        trace = [trace stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        return trace.length > 200 ? [trace substringToIndex:200] : trace;
    }

    if ([m isEqualToString:@"getInstalledVersions"]) return [self installedVersions];
    if ([m isEqualToString:@"deleteVersion"]) return @([self deleteVersion:args.firstObject]);
    if ([m isEqualToString:@"setCurrentVersion"]) { [self setCurrentVersion:args.firstObject]; return nil; }
    if ([m isEqualToString:@"getRenderer"]) return XYStringDefault(kXYDefaultsRenderer, @"mobileglues");
    if ([m isEqualToString:@"setRenderer"]) { [XYDefaults() setObject:(args.firstObject ?: @"mobileglues") forKey:kXYDefaultsRenderer]; return @YES; }
    if ([m isEqualToString:@"getRendererOptions"]) return [self rendererOptions];
    if ([m isEqualToString:@"getDownloadThreads"]) {
        NSInteger threads = [XYDefaults() integerForKey:kXYDefaultsThreads];
        return @(threads > 0 ? threads : 4);
    }
    if ([m isEqualToString:@"setDownloadThreads"]) { [XYDefaults() setInteger:[args.firstObject integerValue] forKey:kXYDefaultsThreads]; return @YES; }
    if ([m isEqualToString:@"getGpuDriver"]) return XYStringDefault(kXYDefaultsGpuDriver, @"system");
    if ([m isEqualToString:@"setGpuDriver"]) {
        // 安卓只认 turnip / system（LauncherActivity.java:2132-2140）；iOS 没有 turnip 驱动，保留偏好以免设置页报错。
        NSString *mode = [XYValueString(args.firstObject) isEqualToString:@"turnip"] ? @"turnip" : @"system";
        [XYDefaults() setObject:mode forKey:kXYDefaultsGpuDriver];
        return @YES;
    }

    if ([m isEqualToString:@"getSettings"]) return [self settings];
    if ([m isEqualToString:@"setJvmArgs"]) { [XYDefaults() setObject:(args.firstObject ?: @"") forKey:kXYDefaultsJavaArgs]; return @YES; }
    if ([m isEqualToString:@"setLang"]) { [XYDefaults() setObject:(args.firstObject ?: @"auto") forKey:kXYDefaultsLang]; return @YES; }
    if ([m isEqualToString:@"setDark"]) { [XYDefaults() setObject:(args.firstObject ?: @"auto") forKey:kXYDefaultsDark]; return @YES; }
    if ([m isEqualToString:@"setSource"]) { [XYDefaults() setObject:(args.firstObject ?: @"auto") forKey:kXYDefaultsSource]; return @YES; }
    if ([m isEqualToString:@"setIsolate"]) { [XYDefaults() setBool:[args.firstObject boolValue] forKey:kXYDefaultsIsolate]; return @YES; }
    if ([m isEqualToString:@"setGameLanguage"]) { [XYDefaults() setObject:([@"zh" isEqualToString:args.firstObject] ? @"zh" : @"en") forKey:kXYDefaultsGameLang]; return nil; }
    if ([m isEqualToString:@"getSystemLang"]) return [self systemLang];
    if ([m isEqualToString:@"isSystemDark"]) return @([self systemDark]);
    if ([m isEqualToString:@"getMemoryInfo"]) return [self memoryInfo];
    if ([m isEqualToString:@"setMemory"]) { [XYDefaults() setInteger:[args.firstObject integerValue] forKey:kXYDefaultsAllocation]; return @YES; }
    if ([m isEqualToString:@"isDevModeUnlocked"]) return @([XYDefaults() boolForKey:kXYDefaultsDevMode]);
    if ([m isEqualToString:@"unlockDevMode"]) { [XYDefaults() setBool:YES forKey:kXYDefaultsDevMode]; return @YES; }
    if ([m isEqualToString:@"lockDevMode"]) { [XYDefaults() setBool:NO forKey:kXYDefaultsDevMode]; return @YES; }

    if ([m isEqualToString:@"getBackground"]) return [self backgroundJSON];
    if ([m isEqualToString:@"clearBackground"]) {
        [XYDefaults() removeObjectForKey:kXYDefaultsBackground];
        [XYDefaults() removeObjectForKey:kXYDefaultsBackgroundKind];
        [[NSFileManager defaultManager] removeItemAtPath:[XYHomeDir() stringByAppendingPathComponent:@"bg"] error:nil];
        return nil;
    }
    if ([m isEqualToString:@"useBuiltinBackground"]) { [XYDefaults() setObject:(args.firstObject ?: @"") forKey:kXYDefaultsBackground]; return nil; }
    if ([m isEqualToString:@"pickBackground"]) { [self pickBackground:args.firstObject]; return nil; }

    if ([m isEqualToString:@"listLogs"]) return [self listLogs];
    if ([m isEqualToString:@"readLog"]) return [self readLog:args.firstObject];
    if ([m isEqualToString:@"shareLog"]) { [self shareLog:args.firstObject]; return nil; }

    if ([m isEqualToString:@"launchGame"]) { [self launchGame]; return nil; }
    if ([m isEqualToString:@"consumeAbnormalExit"]) return @([self consumeAbnormalExit]);
    if ([m isEqualToString:@"consumeStartupFailure"]) return [self consumeStartupFailure];
    if ([m isEqualToString:@"updateDownload"]) { [self appendUILog:@"updateDownload ignored on iOS"]; return nil; }
    if ([m isEqualToString:@"showNativeUI"]) {
        // 切到 Amethyst 原生的版本列表界面（等价于安卓隐藏 WebView 露出原生层）。
        dispatch_async(dispatch_get_main_queue(), ^{ if (self.controller.view.window) launchInitialViewController(self.controller.view.window); });
        return nil;
    }
    if ([m isEqualToString:@"hideNativeUI"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *window = self.controller.view.window;
            if (window) window.rootViewController = [[XYWebViewController alloc] init];
        });
        return nil;
    }

    // 模组 / 账户 / 房间 / 下载等分类实现见 XYModsLocal.m、XYModsNet.m、XYSystem.m、XYLoader.m。
    if ([m isEqualToString:@"listMods"]) return [self xyListMods:args];
    if ([m isEqualToString:@"getModsDir"]) return [self xyGetModsDir:args];
    if ([m isEqualToString:@"deleteMod"]) return [self xyDeleteMod:args];
    if ([m isEqualToString:@"setModEnabled"]) return [self xySetModEnabled:args];
    if ([m isEqualToString:@"importMod"]) return [self xyImportMod:args];
    if ([m isEqualToString:@"importModPath"]) return [self xyImportModPath:args];
    if ([m isEqualToString:@"getModGameVersion"]) return [self modGameVersion];

    // 模组网络（Modrinth）：XYModsNet.m
    if ([m isEqualToString:@"searchMods"]) return [self xySearchMods:args];
    if ([m isEqualToString:@"searchModsAsync"]) { [self xySearchModsAsync:args]; return nil; }
    if ([m isEqualToString:@"installModWith"]) { [self xyInstallModWith:args]; return nil; }
    if ([m isEqualToString:@"installModWithType"]) { [self xyInstallModWithType:args]; return nil; }
    if ([m isEqualToString:@"installModFromModrinth"]) return [self xyInstallModFromModrinth:args];
    if ([m isEqualToString:@"getModVersions"]) { [self xyGetModVersions:args]; return nil; }
    if ([m isEqualToString:@"getModDeps"]) { [self xyGetModDeps:args]; return nil; }
    if ([m isEqualToString:@"cancelModCheck"]) { [self xyCancelModCheck:args]; return nil; }
    if ([m isEqualToString:@"checkModConflicts"]) return [self xyCheckModConflicts:args];

    // 账户 / 多人 / 下载 / 控制布局：见 XYSystem.m
    if ([m isEqualToString:@"listAccounts"]) return [self xyListAccounts:args];
    if ([m isEqualToString:@"createAccount"]) return [self xyCreateAccount:args];
    if ([m isEqualToString:@"selectAccount"]) return [self xySelectAccount:args];
    if ([m isEqualToString:@"deleteAccount"]) return [self xyDeleteAccount:args];
    if ([m isEqualToString:@"microsoftLogin"]) return [self xyMicrosoftLogin:args];
    if ([m isEqualToString:@"startRoom"]) return [self xyStartRoom:args];
    if ([m isEqualToString:@"stopRoom"]) return [self xyStopRoom:args];
    if ([m isEqualToString:@"roomStatus"]) return [self xyRoomStatus:args];
    if ([m isEqualToString:@"joinRoom"]) return [self xyJoinRoom:args];
    if ([m isEqualToString:@"testPort"]) return [self xyTestPort:args];
    if ([m isEqualToString:@"getLocalIp"]) return [self xyGetLocalIp:args];
    if ([m isEqualToString:@"downloadFile"]) return [self xyDownloadFile:args];
    if ([m isEqualToString:@"playSoundFile"]) { [self xyPlaySoundFile:args]; return nil; }
    if ([m isEqualToString:@"openSkinFolder"]) return [self xyOpenSkinFolder:args];
    if ([m isEqualToString:@"openControlsEditor"]) return [self xyOpenControlsEditor:args];
    if ([m isEqualToString:@"resetControlLayout"]) return [self xyResetControlLayout:args];
    if ([m isEqualToString:@"exportControls"]) return [self xyExportControls:args];
    if ([m isEqualToString:@"importControlPath"]) return [self xyImportControlPath:args];
    if ([m isEqualToString:@"hasAllFiles"]) return @YES;   // iOS 沙盒没有「所有文件权限」概念
    if ([m isEqualToString:@"requestAllFiles"]) return nil;
    if ([m isEqualToString:@"isLoaderInstalling"]) return @(XYLoaderIsInstalling());
    if ([m isEqualToString:@"installLoader"]) { [self xyInstallLoader:args]; return nil; }
    if ([m isEqualToString:@"getLoaderVersions"]) { [self xyGetLoaderVersions:args]; return nil; }

    return nil;
}

#pragma mark - File helpers

- (NSString *)readFile:(NSString *)relative {
    NSString *path = XYPathInGame(relative);
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @"";
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

- (NSString *)readTextAt:(NSString *)path maxLength:(NSUInteger)maxLength {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @"";
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    return text.length > maxLength ? [text substringToIndex:maxLength] : text;
}

- (BOOL)saveFile:(NSArray *)args {
    NSString *relative = args.count > 0 ? args[0] : @"";
    NSString *content = args.count > 1 ? args[1] : @"";
    NSString *path = XYPathInGame(relative);
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    return [content writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (NSString *)listVersionDir:(NSString *)relative {
    NSString *dir = XYPathInGame(relative ?: @"");
    NSArray *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray *out = [NSMutableArray array];
    BOOL isDir = NO;
    for (NSString *name in items) {
        if (out.count >= 40) break;
        NSString *full = [dir stringByAppendingPathComponent:name];
        [NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isDir];
        if (isDir) [out addObject:[name stringByAppendingString:@"/"]];
        else {
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:full error:nil];
            [out addObject:[NSString stringWithFormat:@"%@:%lld", name, [attrs[NSFileSize] longLongValue]]];
        }
    }
    return XYJSONString(out);
}

// 对应安卓 listDir / listDirExt（LauncherActivity.java:2381-2491）：
// 返回 {"ok":true,"path":...,"parent":...,"dirs":[..],"files":[..]}，跳过点开头的名字。
- (NSString *)listDirJSON:(NSString *)relative ext:(NSString *)ext {
    NSString *dir = XYPathInGame(relative ?: @"");
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        return XYJSONString(@{@"ok": @NO});
    }
    NSArray<NSString *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    if (![items isKindOfClass:NSArray.class]) return XYJSONString(@{@"ok": @NO});
    items = [items sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    NSString *suffix = ext.length ? [ext lowercaseString] : nil;
    BOOL isChildDir = NO;
    for (NSString *name in items) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        [NSFileManager.defaultManager fileExistsAtPath:full isDirectory:&isChildDir];
        if (isChildDir) {
            [dirs addObject:name];
        } else if (suffix.length) {
            if ([[name lowercaseString] hasSuffix:suffix]) [files addObject:name];
        } else {
            NSString *low = [name lowercaseString];
            if ([low hasSuffix:@".jar"] || [low hasSuffix:@".zip"] || [low hasSuffix:@".jar.disabled"]) {
                [files addObject:name];
            }
        }
    }
    return XYJSONString(@{@"ok": @YES,
                          @"path": dir,
                          @"parent": dir.stringByDeletingLastPathComponent ?: @"",
                          @"dirs": dirs,
                          @"files": files});
}

- (BOOL)xyIsFile:(NSString *)path {
    BOOL isDir = NO;
    BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir];
    return exists && !isDir;
}

- (NSString *)backgroundJSON {
    NSString *path = XYStringDefault(kXYDefaultsBackground, @"");
    if (!path.length || ![self xyIsFile:path]) return @"{}";
    return XYJSONString(@{@"path": path, @"kind": XYStringDefault(kXYDefaultsBackgroundKind, @"image")});
}

- (NSString *)modGameVersion {
    NSString *version = [self currentVersion];
    if (!version.length) version = @"latest-release";
    NSString *loader = @"vanilla";
    NSString *low = version.lowercaseString;
    if ([low hasPrefix:@"fabric-loader"] || [low containsString:@"fabric"]) loader = @"fabric";
    else if ([low hasPrefix:@"quilt-loader"] || [low containsString:@"quilt"]) loader = @"quilt";
    else if ([low hasPrefix:@"neoforge"]) loader = @"neoforge";
    else if ([low hasPrefix:@"forge"]) loader = @"forge";
    return [NSString stringWithFormat:@"%@ / %@", version, loader];
}

- (BOOL)consumeAbnormalExit {
    // 对应 LauncherActivity.java:1525-1546：.xy_abnormal / .xy_running 残留即异常，
    // 但 xy_jvm_exit.txt 里 code=0 signal=0 视为正常退出。
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = XYHomeDir();
    BOOL bad = [fm fileExistsAtPath:[home stringByAppendingPathComponent:@".xy_abnormal"]] ||
               [fm fileExistsAtPath:[home stringByAppendingPathComponent:@".xy_running"]];
    NSString *trace = [self readTextAt:[home stringByAppendingPathComponent:@"xy_jvm_exit.txt"] maxLength:8000];
    if ([trace containsString:@"code=0"] && [trace containsString:@"signal=0"]) bad = NO;
    [fm removeItemAtPath:[home stringByAppendingPathComponent:@".xy_abnormal"] error:nil];
    [fm removeItemAtPath:[home stringByAppendingPathComponent:@".xy_running"] error:nil];
    return bad;
}

- (NSString *)consumeStartupFailure {
    // 对应 LauncherActivity.java:1550-1592：只在最近 6 小时的 latestlog.txt 里找 Fabric 的不兼容清单。
    NSArray<NSString *> *candidates = @[[XYGameDir() stringByAppendingPathComponent:@"latestlog.txt"],
                                        [XYHomeDir() stringByAppendingPathComponent:@"latestlog.txt"]];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-21600];
    for (NSString *path in candidates) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        if ([attrs[NSFileSize] longLongValue] > 8388608LL) continue;
        NSDate *mtime = attrs[NSFileModificationDate];
        if (mtime && [mtime compare:cutoff] == NSOrderedAscending) continue;
        NSString *text = [self readTextAt:path maxLength:20000];
        if (!text.length || ![text containsString:@"Incompatible mods found!"]) continue;
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
            NSString *line = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (!line.length) continue;
            BOOL hit = [line hasPrefix:@"- Mod '"] || [line hasPrefix:@"- Replace mod"] ||
                       [line containsString:@"requires any"] || [line containsString:@"only the wrong version is present"] ||
                       [line containsString:@"is incompatible with"] || [line hasPrefix:@"Immediate reason:"] ||
                       [line hasPrefix:@"Reason: ["];
            if (!hit) continue;
            if (lines.count >= 6) break;
            [lines addObject:[line hasPrefix:@"- "] ? [@"· " stringByAppendingString:[line substringFromIndex:2]] : line];
        }
        if (!lines.count) return @"有模组互相不兼容，Fabric 拒绝启动。请到「检测模组」查看冲突项。";
        return [lines componentsJoinedByString:@"\n"];
    }
    return @"";
}

#pragma mark - Versions

- (NSArray<NSString *> *)installedVersionNames {
    NSString *dir = [XYGameDir() stringByAppendingPathComponent:@"versions"];
    NSArray *items = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    NSMutableArray *out = [NSMutableArray array];
    BOOL isDir = NO;
    for (NSString *name in items) {
        if ([NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:name] isDirectory:&isDir] && isDir) {
            [out addObject:name];
        }
    }
    [out sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    return out;
}

- (NSString *)installedVersions { return XYJSONString([self installedVersionNames]); }

- (BOOL)deleteVersion:(NSString *)version {
    if (![version isKindOfClass:NSString.class] || !version.length) return NO;
    NSString *dir = [[XYGameDir() stringByAppendingPathComponent:@"versions"] stringByAppendingPathComponent:version];
    return [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

- (NSString *)currentVersion { return XYStringDefault(kXYDefaultsCurrentVersion, @""); }

- (void)setCurrentVersion:(NSString *)version {
    if (![version isKindOfClass:NSString.class] || !version.length) return;
    [XYDefaults() setObject:version forKey:kXYDefaultsCurrentVersion];
    [XYDefaults() synchronize];
    [self appendUILog:[@"setCurrentVersion: " stringByAppendingString:version]];
}

#pragma mark - Renderer

- (NSString *)rendererOptions {
    NSArray *options = @[@{@"id": @"mobileglues", @"name": @"MobileGlues"},
                         @{@"id": @"mtl_angle", @"name": @"ANGLE (Metal)"},
                         @{@"id": @"gl4es", @"name": @"gl4es"},
                         @{@"id": @"vk_zink", @"name": @"Zink"}];
    return XYJSONString(options);
}

#pragma mark - Settings

- (NSString *)settings {
    NSDictionary *dict = @{@"jvmArgs": XYStringDefault(kXYDefaultsJavaArgs, @""),
                           @"lang": XYStringDefault(kXYDefaultsLang, @"auto"),
                           @"dark": XYStringDefault(kXYDefaultsDark, @"auto"),
                           @"source": XYStringDefault(kXYDefaultsSource, @"auto"),
                           @"isolate": @([XYDefaults() boolForKey:kXYDefaultsIsolate])};
    return XYJSONString(dict);
}

- (NSString *)systemLang {
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"en";
    if ([lang.lowercaseString hasPrefix:@"zh"]) return @"zh";
    if ([lang.lowercaseString hasPrefix:@"en"]) return @"en";
    return lang;
}

- (BOOL)systemDark {
    if (@available(iOS 12.0, *)) {
        return UITraitCollection.currentTraitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    }
    return NO;
}

- (NSString *)memoryInfo {
    unsigned long long total = [NSProcessInfo.processInfo physicalMemory] / 1048576ULL;
    int minMb = 512;
    int maxMb = (int)MAX(1024, MIN(8192, (long long)total - 1024));
    int recommended = (int)MAX(1024, MIN((long long)maxMb, (long long)total / 4));
    NSInteger current = [XYDefaults() integerForKey:kXYDefaultsAllocation];
    if (current <= 0) current = recommended;
    NSDictionary *dict = @{@"min": @(minMb), @"max": @(maxMb), @"recommended": @(recommended),
                           @"current": @(current), @"total": @(total), @"free": @(total / 2),
                           @"auto": @(![XYDefaults() objectForKey:kXYDefaultsAllocation])};
    return XYJSONString(dict);
}

#pragma mark - Network

- (NSString *)fetchTextSync:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.scheme) return @"";
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 15;
    [request setValue:@"XYCL-iOS/2.0.0" forHTTPHeaderField:@"User-Agent"];
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block NSString *result = @"";
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data.length) result = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_semaphore_signal(sema);
    }];
    [task resume];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
    return result;
}

- (void)openURL:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString ?: @""];
    if (!url || !url.scheme) return;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
}

#pragma mark - Background / logs

- (void)pickBackground:(NSString *)kind {
    // 对应安卓 backgroundPickerLauncher（LauncherActivity.java:2143-2154）：kind 只有 image / video。
    self.pendingBackgroundKind = [XYValueString(kind) isEqualToString:@"video"] ? @"video" : @"image";
    BOOL video = [self.pendingBackgroundKind isEqualToString:@"video"];
    NSArray<UTType *> *types = video ? @[UTTypeMovie] : @[UTTypeImage];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    [self.controller presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSString *kind = self.pendingBackgroundKind ?: @"image";
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *dir = [XYHomeDir() stringByAppendingPathComponent:@"bg"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = [NSString stringWithFormat:@"bg_%lld.%@", (long long)(NSDate.date.timeIntervalSince1970 * 1000),
                      url.pathExtension.length ? url.pathExtension : (kind ? @"png" : @"png")];
    NSString *dst = [dir stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] removeItemAtPath:dst error:nil];
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtURL:url toURL:[NSURL fileURLWithPath:dst] error:&error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (ok) {
        [XYDefaults() setObject:dst forKey:kXYDefaultsBackground];
        [XYDefaults() setObject:kind forKey:kXYDefaultsBackgroundKind];
        XYLog(@"background picked kind=%@ path=%@", kind, dst);
    } else {
        XYLog(@"background copy failed: %@", error);
    }
    XYJS(@"onBackgroundPicked", @[kind, ok ? dst : @""]);
}

static NSString *XYFormatSize(long long bytes) {
    if (bytes < 1024) return [NSString stringWithFormat:@"%lld B", bytes];
    if (bytes < 1048576) return [NSString stringWithFormat:@"%lld KB", bytes / 1024];
    return [NSString stringWithFormat:@"%.1f MB", bytes / 1048576.0];
}

static NSString *XYFormatTime(NSDate *date) {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    return date ? [fmt stringFromDate:date] : @"";
}

// 对应安卓 listLogs（LauncherActivity.java:3383+ 与 logEntry:3754）：
// 返回 7 字段对象数组 name/path/kind/size/sizeText/time/timeText。
// iOS 没有 logcat，用启动器自己的 xy_ui.log 顶上 kind=logcat 的位置。
- (NSString *)listLogs {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = XYHomeDir();
    NSString *game = XYGameDir();

    void (^add)(NSString *, NSString *, NSString *) = ^(NSString *name, NSString *relative, NSString *kind) {
        NSString *abs = [relative isEqualToString:@"LOGCAT"] ? [home stringByAppendingPathComponent:@"xy_ui.log"]
                                                             : [game stringByAppendingPathComponent:relative];
        if (![fm fileExistsAtPath:abs]) {
            abs = [home stringByAppendingPathComponent:relative.lastPathComponent];
            if (![fm fileExistsAtPath:abs]) return;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:abs error:nil];
        long long size = [attrs[NSFileSize] longLongValue];
        NSDate *mtime = attrs[NSFileModificationDate] ?: NSDate.date;
        [out addObject:@{@"name": name, @"path": relative, @"kind": kind,
                         @"size": @(size), @"sizeText": XYFormatSize(size),
                         @"time": @((long long)(mtime.timeIntervalSince1970 * 1000)),
                         @"timeText": XYFormatTime(mtime)}];
    };

    add(@"启动器日志", @"LOGCAT", @"logcat");
    add(@"游戏日志 (latestlog.txt)", @"latestlog.txt", @"jvm");
    add(@"启动跟踪 (boot_trace.txt)", @"boot_trace.txt", @"boot");
    add(@"原生日志 (xy_sdl.log)", @"xy_sdl.log", @"native");
    add(@"JVM 日志 (xy_java.log)", @"xy_java.log", @"jvm");

    for (NSString *name in [fm contentsOfDirectoryAtPath:game error:nil]) {
        if ([name hasPrefix:@"hs_err_pid"] && [name hasSuffix:@".log"]) add(name, name, @"hs_err");
    }
    NSString *crashDir = [game stringByAppendingPathComponent:@"crash-reports"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:crashDir error:nil]) {
        if ([name hasSuffix:@".txt"]) add(name, [@"crash-reports/" stringByAppendingString:name], @"crash");
    }
    return XYJSONString(out);
}

- (NSString *)logPathForRelative:(NSString *)relative {
    if (![relative isKindOfClass:NSString.class] || !relative.length) return nil;
    if ([relative isEqualToString:@"LOGCAT"]) return [XYHomeDir() stringByAppendingPathComponent:@"xy_ui.log"];
    if ([relative hasPrefix:@"/"]) return relative;
    NSArray<NSString *> *dirs = @[XYGameDir(),
                                  [XYGameDir() stringByAppendingPathComponent:@"logs"],
                                  XYHomeDir()];
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:relative];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return path;
        // 传入的是纯文件名时也要能找到 logs/<name> 与 home/<name>。
        path = [dir stringByAppendingPathComponent:relative.lastPathComponent];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return path;
    }
    return nil;
}

- (NSString *)readLog:(NSString *)name {
    NSString *path = [self logPathForRelative:name];
    if (!path) return [NSString stringWithFormat:@"读取失败: 找不到 %@", name ?: @""];
    return [self readTextAt:path maxLength:600000];
}

- (void)shareLog:(NSString *)name {
    NSString *text = @"";
    NSString *fileName = @"xy_log.txt";
    if ([[name uppercaseString] isEqualToString:@"ALL"]) {
        NSMutableString *combined = [NSMutableString string];
        for (NSDictionary *entry in XYParseJSON([self listLogs]) ?: @[]) {
            NSString *path = [self logPathForRelative:entry[@"path"]];
            if (!path) continue;
            [combined appendFormat:@"\n===== %@ (%@) =====\n%@\n", entry[@"name"], path, [self readTextAt:path maxLength:400000]];
        }
        text = combined;
        fileName = @"xy_all_logs.txt";
    } else {
        text = [self readLog:name];
        NSString *base = [name lastPathComponent];
        if (!base.length) base = @"xy_log.txt";
        fileName = base;
        NSString *ext = [fileName pathExtension];
        if (!ext.length) fileName = [fileName stringByAppendingString:@".txt"];
    }
    if (!text.length) {
        XYJS(@"onLogShared", @[@NO, @"日志为空"]);
        return;
    }
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    BOOL ok = [text writeToFile:tmp atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (!ok) {
        XYJS(@"onLogShared", @[@NO, @"写入临时文件失败"]);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:tmp]] applicationActivities:nil];
        vc.popoverPresentationController.sourceView = self.controller.view;
        [self.controller presentViewController:vc animated:YES completion:nil];
    });
    XYJS(@"onLogShared", @[@YES, tmp]);
}

#pragma mark - Launch

#pragma mark - Launch HUD

- (void)showLaunchHUD:(NSString *)text {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *host = self.controller.view ?: UIApplication.sharedApplication.windows.firstObject;
        if (!host) return;
        if (!self.launchHUD) {
            UIView *hud = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 260, 132)];
            hud.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
            hud.layer.cornerRadius = 16;
            hud.clipsToBounds = YES;

            UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16, 18, 228, 44)];
            label.textColor = UIColor.whiteColor;
            label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
            label.textAlignment = NSTextAlignmentCenter;
            label.numberOfLines = 3;
            [hud addSubview:label];

            UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
            bar.frame = CGRectMake(20, 76, 220, 4);
            bar.progressTintColor = UIColor.systemGreenColor;
            [hud addSubview:bar];

            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            spinner.color = UIColor.whiteColor;
            spinner.frame = CGRectMake(114, 92, 32, 32);
            [spinner startAnimating];
            [hud addSubview:spinner];

            hud.center = CGPointMake(CGRectGetMidX(host.bounds), CGRectGetMidY(host.bounds));
            hud.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin
                                 | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
            [host addSubview:hud];
            self.launchHUD = hud;
            self.launchLabel = label;
            self.launchProgress = bar;
        }
        self.launchHUD.hidden = NO;
        self.launchLabel.text = text ?: @"";
    });
}

- (void)updateLaunchHUD:(double)fraction label:(NSString *)label {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.launchHUD) return;
        if (label.length) self.launchLabel.text = label;
        if (fraction > 0) self.launchProgress.progress = (float)MIN(MAX(fraction, 0.0), 1.0);
    });
}

- (void)hideLaunchHUD {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.launchHUD removeFromSuperview];
        self.launchHUD = nil;
        self.launchLabel = nil;
        self.launchProgress = nil;
    });
}

- (void)launchGame {
    if (XYLoaderIsInstalling()) {
        // 与安卓一致：加载器还在装就拒绝启动（LauncherActivity.java launchGame）。
        XYJS(@"xyUpdateBusyHint", @[]);
        [self appendUILog:@"launchGame rejected: loader installing"];
        return;
    }
    NSString *version = [self currentVersion];
    if (!version.length) {
        [self appendUILog:@"launchGame: no version selected"];
        return;
    }
    NSString *renderer = XYStringDefault(kXYDefaultsRenderer, @"mobileglues");
    NSInteger memory = [XYDefaults() integerForKey:kXYDefaultsAllocation];
    NSString *jvmArgs = XYStringDefault(kXYDefaultsJavaArgs, @"");
    __weak typeof(self) weakSelf = self;
    [self appendUILog:[NSString stringWithFormat:@"launchGame: %@ renderer=%@ mem=%ld", version, renderer, (long)memory]];
    [self showLaunchHUD:[NSString stringWithFormat:@"正在启动 %@\n%@", version, renderer]];

    // 多人页「加入房间」：地址由 joinRoom() 暂存，这里转成进程环境变量，JavaLauncher 再塞 JVM 参数。
    NSString *joinAddress = XYStringDefault(kXYDefaultsJoinAddress, @"");
    if (joinAddress.length) {
        setenv("XYCL_JOIN_ADDRESS", joinAddress.UTF8String, 1);
        [XYDefaults() removeObjectForKey:kXYDefaultsJoinAddress];
        [self appendUILog:[@"launchGame joinAddress=" stringByAppendingString:joinAddress]];
    }
    [XYLauncher launchVersion:version
                     renderer:renderer
                       memory:memory
                      jvmArgs:jvmArgs
                     progress:^(double fraction, NSString *label) {
        [weakSelf updateLaunchHUD:fraction label:label];
    } completion:^(BOOL ok, NSString *message) {
        [weakSelf hideLaunchHUD];
        if (!ok) {
            NSString *text = message.length ? message : @"未知错误";
            [weakSelf appendUILog:[@"launch failed: " stringByAppendingString:text]];
            dispatch_async(dispatch_get_main_queue(), ^{
                UIViewController *top = weakSelf.controller;
                if (!top) return;
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"启动失败"
                                                                               message:text
                                                                        preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
                [top presentViewController:alert animated:YES completion:nil];
            });
        } else {
            [weakSelf appendUILog:@"launch ok: surface presented"];
        }
    }];
}

#pragma mark - Storage mirror

- (NSDictionary *)storageSnapshot {
    // 只回传 shim 自己的键（去掉前缀），并把非 JSON 类型转成字符串，
    // 否则 NSUserDefaults 里的 NSDate/NSData 会让 NSJSONSerialization 整体失败。
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *all = [XYDefaults() dictionaryRepresentation];
    for (NSString *key in all) {
        if (![key hasPrefix:@"xyweb."]) continue;
        id value = all[key];
        NSString *name = [key substringFromIndex:6];
        if ([value isKindOfClass:NSString.class]) out[name] = value;
        else if ([value isKindOfClass:NSNumber.class]) out[name] = [(NSNumber *)value stringValue];
        else if ([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class]) {
            NSData *data = [NSJSONSerialization isValidJSONObject:value] ? [NSJSONSerialization dataWithJSONObject:value options:0 error:nil] : nil;
            out[name] = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : [value description];
        } else {
            out[name] = [value description];
        }
    }
    return out;
}

- (void)storageSet:(NSArray *)args {
    if (args.count < 2) return;
    id value = args[1];
    if (!value || value == NSNull.null) return;
    [XYDefaults() setObject:value forKey:[@"xyweb." stringByAppendingString:XYValueString(args[0])]];
}

- (void)storageRemove:(NSArray *)args {
    if (!args.count) return;
    [XYDefaults() removeObjectForKey:[@"xyweb." stringByAppendingString:args[0]]];
}

- (void)storageClear {
    for (NSString *key in [XYDefaults() dictionaryRepresentation].allKeys) {
        if ([key hasPrefix:@"xyweb."]) [XYDefaults() removeObjectForKey:key];
    }
}

static dispatch_queue_t xyBridgeStorageQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.xycl.storage", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

- (void)fetchTextAsync:(NSString *)urlString token:(id)token {
    NSURL *url = [NSURL URLWithString:urlString ?: @""];
    if (!url || !url.scheme) {
        XYJS(@"__xyFetchDone", @[token ?: @0, @0, @""]);
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 20;
    [request setValue:@"XYCL-iOS/2.0.3" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = 0;
        NSString *text = @"";
        if ([response isKindOfClass:NSHTTPURLResponse.class]) status = [(NSHTTPURLResponse *)response statusCode];
        if (data.length && !error) {
            text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        }
        if (error) status = 0;
        XYJS(@"__xyFetchDone", @[token ?: @0, @(status), text]);
    }];
    [task resume];
}

- (void)handleAsyncMessage:(NSDictionary *)body {
    if (![body isKindOfClass:NSDictionary.class]) return;
    NSString *method = body[@"m"];
    NSArray *args = [body[@"a"] isKindOfClass:NSArray.class] ? body[@"a"] : @[];
    if (![method isKindOfClass:NSString.class]) return;
    if ([method isEqualToString:@"__fetchAsync"]) {
        [self fetchTextAsync:(args.count > 0 ? XYValueString(args[0]) : @"") token:(args.count > 1 ? args[1] : @0)];
        return;
    }
    if ([method isEqualToString:@"__storage_set"] || [method isEqualToString:@"__storage_del"] || [method isEqualToString:@"__storage_clear"]) {
        dispatch_async(xyBridgeStorageQueue(), ^{
            if ([method isEqualToString:@"__storage_set"]) [self storageSet:args];
            else if ([method isEqualToString:@"__storage_del"]) [self storageRemove:args];
            else [self storageClear];
        });
        return;
    }
    NSLog(@"[XYCL] async message: %@", body);
}

@end

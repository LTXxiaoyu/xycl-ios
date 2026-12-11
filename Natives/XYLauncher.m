#import "XYLauncher.h"

#import <UIKit/UIKit.h>

#import "MinecraftResourceDownloadTask.h"
#import "PLProfiles.h"
#import "LauncherPreferences.h"
#import "ios_uikit_bridge.h"
#import "UIKit+hook.h"
#import "utils.h"

#import "authenticator/BaseAuthenticator.h"
#import "authenticator/LocalAuthenticator.h"

static MinecraftResourceDownloadTask *XYTask;
static dispatch_source_t XYTimer;
static XYLaunchCompletion XYCompletion;
static XYProgressHandler XYProgress;
static NSString *XYVersion;
static double XYLastFraction = -1;
static BOOL XYDidFinish;

@implementation XYLauncher

#pragma mark - Paths

+ (NSString *)ameHome {
    const char *home = getenv("AME_HOME");
    if (home && strlen(home) > 0) {
        return @(home);
    }
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

+ (NSString *)gameDir {
    const char *dir = getenv("GAME_DIR");
    if (dir && strlen(dir) > 0) {
        return @(dir);
    }
    return [[self ameHome] stringByAppendingPathComponent:@".minecraft"];
}

+ (NSString *)dylibNameForRenderer:(NSString *)renderer {
    NSString *value = renderer.length ? renderer : @"mobileglues";
    if ([value hasSuffix:@".dylib"]) {
        return value;
    }
    if ([value containsString:@"mobileglues"]) return @(RENDERER_NAME_MOBILEGLUES);
    if ([value containsString:@"angle"]) return @(RENDERER_NAME_MTL_ANGLE);
    if ([value containsString:@"gl4es"]) return @(RENDERER_NAME_GL4ES);
    if ([value containsString:@"zink"] || [value containsString:@"osmesa"]) return @(RENDERER_NAME_VK_ZINK);
    return @(RENDERER_NAME_MOBILEGLUES);
}

#pragma mark - Public entry point

+ (void)launchVersion:(NSString *)version
             renderer:(NSString *)renderer
               memory:(NSInteger)memoryMB
              jvmArgs:(NSString *)jvmArgs
             progress:(nullable XYProgressHandler)progress
           completion:(nullable XYLaunchCompletion)completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self cancelPendingLaunch];

        XYVersion = version.length ? version : @"";
        XYProgress = [progress copy];
        XYCompletion = [completion copy];
        XYLastFraction = -1;
        XYDidFinish = NO;

        // Make the UI settings take effect: JavaLauncher reads these from the profile/prefs.
        [self applyConfigurationWithVersion:XYVersion renderer:renderer memory:memoryMB jvmArgs:jvmArgs];

        [self ensureAccount:^(BOOL ok) {
            if (!ok) {
                [self finishWithSuccess:NO message:@"没有可用的离线账户"];
                return;
            }
            [self ensureJIT:^{
                [self beginDownload];
            }];
        }];
    });
}

#pragma mark - Configuration

+ (void)applyConfigurationWithVersion:(NSString *)version renderer:(NSString *)renderer memory:(NSInteger)memoryMB jvmArgs:(NSString *)jvmArgs {
    NSString *dylib = [self dylibNameForRenderer:renderer];

    setPrefObject(@"video.renderer", dylib);
    setPrefObject(@"renderer", dylib);
    if (memoryMB > 0) {
        setPrefBool(@"java.auto_ram", NO);
        setPrefInt(@"java.allocated_memory", memoryMB);
    }

    PLProfiles *profiles = [PLProfiles current];
    NSString *name = profiles.selectedProfileName.length ? profiles.selectedProfileName : @"(Default)";
    NSMutableDictionary *profile = [(profiles.profiles[name] ?: @{}) mutableCopy];
    if (!profile[@"name"]) profile[@"name"] = name;
    if (version.length) profile[@"lastVersionId"] = version;
    profile[@"renderer"] = dylib;
    if (jvmArgs.length) profile[@"javaArgs"] = jvmArgs;
    profiles.profiles[name] = profile;
    profiles.selectedProfileName = name;
    [profiles save];

    NSLog(@"[XYCL] launch config: version=%@ renderer=%@ ram=%ld jvmArgs=%@", version, dylib, (long)memoryMB, jvmArgs);
}

#pragma mark - Account

+ (void)ensureAccount:(void (^)(BOOL ok))handler {
    BaseAuthenticator *current = BaseAuthenticator.current;
    if (current && current.authData[@"username"]) {
        handler(YES);
        return;
    }

    NSString *name = getPrefObject(@"internal.selected_account");
    if (name.length == 0) name = @"XYCL";

    BaseAuthenticator *auth = getPrefObject(@"internal.selected_account") ?
        [BaseAuthenticator loadSavedName:name] : nil;
    if (!auth) {
        auth = [[LocalAuthenticator alloc] initWithInput:name];
    }
    [auth loginWithCallback:^(id status, BOOL success) {
        if (!success) {
            handler(NO);
            return;
        }
        BaseAuthenticator.current = auth;
        setPrefObject(@"internal.selected_account", auth.authData[@"username"]);
        NSLog(@"[XYCL] signed in as %@ (offline)", auth.authData[@"username"]);
        handler(YES);
    }];
}

#pragma mark - JIT

+ (UIViewController *)topViewController {
    UIWindow *window = UIWindow.mainWindow ?: UIApplication.sharedApplication.windows.firstObject;
    UIViewController *vc = window.rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

+ (void)ensureJIT:(void (^)(void))handler {
    if (isJITEnabled(false)) {
        handler();
        return;
    }

    BOOL hasTrollStoreJIT = getEntitlementValue(@"jb.pmap_cs.custom_trust");
    if (hasTrollStoreJIT) {
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"apple-magnifier://enable-jit?bundle-id=%@", NSBundle.mainBundle.bundleIdentifier]];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    } else if (getPrefBool(@"debug.debug_skip_wait_jit")) {
        NSLog(@"[XYCL] JIT wait skipped by debug pref, Java may not work");
        handler();
        return;
    } else if (@available(iOS 17.4, *)) {
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"stikjit://enable-jit?bundle-id=%@&pid=%d", NSBundle.mainBundle.bundleIdentifier, getpid()]];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    } else {
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"sidestore://sidejit-enable?pid=%d", getpid()]];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"正在等待 JIT"
                                                                  message:@"请在 StikDebug / SideStore / TrollStore 中启用 JIT，完成后会自动继续启动。"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [[self topViewController] presentViewController:alert animated:YES completion:nil];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        while (!isJITEnabled(false)) {
            usleep(1000 * 200);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [alert dismissViewControllerAnimated:YES completion:handler];
        });
    });
}

#pragma mark - Download task

+ (void)beginDownload {
    NSString *versionJson = [[[self gameDir] stringByAppendingPathComponent:@"versions"]
                             stringByAppendingPathComponent:[XYVersion stringByAppendingPathComponent:[XYVersion stringByAppendingPathExtension:@"json"]]];
    BOOL installed = [NSFileManager.defaultManager fileExistsAtPath:versionJson];

    NSMutableDictionary *target = [NSMutableDictionary dictionaryWithObject:XYVersion forKey:@"id"];
    if (installed) {
        target[@"type"] = @"custom";
    }

    XYTask = [MinecraftResourceDownloadTask new];
    __weak typeof(self) weakSelf = self;
    XYTask.handleError = ^{
        __strong typeof(weakSelf) self = weakSelf;
        [self finishWithSuccess:NO message:@"版本文件下载失败，请检查网络后重试"];
    };

    NSLog(@"[XYCL] downloading version %@ (installed=%@)", XYVersion, installed ? @"YES" : @"NO");
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [XYTask downloadVersion:target];
    });

    [self startProgressPolling];
}

+ (void)startProgressPolling {
    [self stopProgressPolling];
    XYTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(XYTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 250ull * NSEC_PER_MSEC, 50ull * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(XYTimer, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        MinecraftResourceDownloadTask *task = XYTask;
        if (!task) return;

        NSProgress *progress = task.progress;
        double fraction = progress ? progress.fractionCompleted : 0;
        if (fraction != XYLastFraction) {
            XYLastFraction = fraction;
            NSString *label = task.textProgress.localizedDescription ?: @"正在下载游戏文件";
            if (XYProgress) XYProgress(fraction, label);
        }

        BOOL done = progress.isFinished || (fraction >= 0.999 && task.metadata.count > 0);
        if (done && task.metadata.count > 0) {
            [self stopProgressPolling];
            [self launchSurfaceWithMetadata:task.metadata];
        }
    });
    dispatch_resume(XYTimer);
}

+ (void)stopProgressPolling {
    if (XYTimer) {
        dispatch_source_cancel(XYTimer);
        XYTimer = nil;
    }
}

+ (void)launchSurfaceWithMetadata:(NSDictionary *)metadata {
    NSLog(@"[XYCL] launching surface for version %@", XYVersion);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = UIWindow.mainWindow ?: UIApplication.sharedApplication.windows.firstObject;
        UIKit_launchMinecraftSurfaceVC(window, metadata);
        [self finishWithSuccess:YES message:nil];
    });
}

#pragma mark - Teardown

+ (void)cancelPendingLaunch {
    [self stopProgressPolling];
    XYTask = nil;
    XYCompletion = nil;
    XYProgress = nil;
}

+ (void)finishWithSuccess:(BOOL)ok message:(NSString *)message {
    if (XYDidFinish) return;
    XYDidFinish = YES;
    [self stopProgressPolling];
    XYTask = nil;

    XYLaunchCompletion completion = XYCompletion;
    XYCompletion = nil;
    XYProgress = nil;
    if (completion) {
        completion(ok, message);
    }
    if (!ok && message.length) {
        showDialog(@"启动失败", message);
    }
}

@end

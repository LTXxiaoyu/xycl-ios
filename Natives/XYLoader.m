#import "XYLoader.h"
#import "XYBridge.h"
#import "XYCommon.h"
#import "JavaGUIViewController.h"
#import "LauncherPreferences.h"
#import "utils.h"
#import <UIKit/UIKit.h>

// Fabric/Quilt 安装只需要写 versions/<id>/<id>.json：
// 启动时 Amethyst 的 MinecraftResourceDownloadTask 会把缺失的 libraries/assets 补齐。
// Forge/NeoForge 需要跑官方 installer.jar，这里退化为打开 Amethyst 自带的 Java GUI 安装器。

static BOOL gXYLoaderInstalling = NO;

BOOL XYLoaderIsInstalling(void) { return gXYLoaderInstalling; }

#pragma mark - HTTP helpers

static NSData *XYHTTPGet(NSString *urlString, NSTimeInterval timeout) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.scheme) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    [request setValue:@"XYCL-iOS/2.0.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block NSData *result = nil;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 200;
        if (!error && data.length && code >= 200 && code < 300) result = data;
        dispatch_semaphore_signal(sema);
    }];
    [task resume];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 1) * NSEC_PER_SEC)));
    return result;
}

static NSData *XYHTTPGetRetry(NSArray<NSString *> *urls, NSTimeInterval timeout) {
    for (NSString *url in urls) {
        NSData *data = XYHTTPGet(url, timeout);
        if (data.length) return data;
    }
    return nil;
}

static NSArray<NSString *> *XYRegexGroup1(NSString *text, NSString *pattern) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    if (!regex) return out;
    [regex enumerateMatchesInString:text ?: @"" options:0 range:NSMakeRange(0, text.length) usingBlock:^(NSTextCheckingResult *m, NSMatchingFlags flags, BOOL *stop) {
        if (m.numberOfRanges > 1) {
            NSString *value = [text substringWithRange:[m rangeAtIndex:1]];
            if (value.length) [out addObject:value];
        }
    }];
    return out;
}

/// NeoForge 版本号与 MC 版本的换算规则，照抄 LauncherActivity.java:2899-2904。
static NSString *XYNeoForgeBase(NSString *mc) {
    if (![mc hasPrefix:@"1."]) return mc;
    NSString *rest = [mc substringFromIndex:2];
    return [rest containsString:@"."] ? rest : [rest stringByAppendingString:@".0"];
}

#pragma mark - Loader metadata

static NSArray<NSString *> *XYFabricLikeLoaderVersions(NSString *loader, NSString *mc) {
    NSString *base = [loader isEqualToString:@"quilt"] ? @"https://meta.quiltmc.org/v3/versions/loader" : @"https://meta.fabricmc.net/v2/versions/loader";
    NSString *url = [NSString stringWithFormat:@"%@/%@", base, mc];
    NSArray *mirrors = @[url,
                         [url stringByReplacingOccurrencesOfString:@"https://meta.fabricmc.net" withString:@"https://bmclapi2.bangbang93.com/fabric-meta"]];
    NSData *data = XYHTTPGetRetry(mirrors, 20);
    id json = data ? XYParseJSON([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) : nil;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if ([json isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)json) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            id loaderInfo = ((NSDictionary *)item)[@"loader"];
            NSString *version = [loaderInfo isKindOfClass:NSDictionary.class] ? ((NSDictionary *)loaderInfo)[@"version"] : nil;
            if ([version isKindOfClass:NSString.class] && version.length) [out addObject:version];
        }
    }
    return out;
}

static NSArray<NSString *> *XYForgeLoaderVersions(NSString *mc) {
    NSData *data = XYHTTPGetRetry(@[@"https://maven.minecraftforge.net/net/minecraftforge/forge/maven-metadata.xml",
                                    @"https://bmclapi2.bangbang93.com/maven/net/minecraftforge/forge/maven-metadata.xml"], 25);
    NSString *xml = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *version in XYRegexGroup1(xml, @"<version>([^<]+)</version>")) {
        if ([version hasPrefix:[mc stringByAppendingString:@"-"]]) [out addObject:version];
    }
    // 安卓按从新到旧返回（:2867 反向遍历原顺序）。
    return [[out reverseObjectEnumerator] allObjects];
}

static NSArray<NSString *> *XYNeoForgeLoaderVersions(NSString *mc) {
    NSData *data = XYHTTPGetRetry(@[@"https://maven.neoforged.net/releases/net/neoforged/neoforge/maven-metadata.xml",
                                    @"https://bmclapi2.bangbang93.com/maven/net/neoforged/neoforge/maven-metadata.xml"], 25);
    NSString *xml = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    NSString *base = [XYNeoForgeBase(mc) stringByAppendingString:@"."];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *version in XYRegexGroup1(xml, @"<version>([^<]+)</version>")) {
        if (![version hasPrefix:base]) continue;
        // 跳过 sources/javadoc/userdev 之类的非安装器构件（ForgeInstallViewController.m:866-872 同款过滤）。
        BOOL skip = NO;
        for (NSString *pattern in @[@"sources", @"userdev", @"javadoc", @"universal", @"slim", @"-mdk", @"-changelog"]) {
            if ([version containsString:pattern]) { skip = YES; break; }
        }
        if (!skip) [out addObject:version];
    }
    return [[out reverseObjectEnumerator] allObjects];
}

static NSString *XYFabricLikeProfileURL(NSString *loader, NSString *mc, NSString *ver) {
    if ([loader isEqualToString:@"quilt"]) {
        return [NSString stringWithFormat:@"https://meta.quiltmc.org/v3/versions/loader/%@/%@/profile/json", mc, ver];
    }
    return [NSString stringWithFormat:@"https://meta.fabricmc.net/v2/versions/loader/%@/%@/profile/json", mc, ver];
}

static NSString *XYInstallerJarURL(NSString *loader, NSString *ver) {
    if ([loader isEqualToString:@"neoforge"]) {
        return [NSString stringWithFormat:@"https://maven.neoforged.net/releases/net/neoforged/neoforge/%@/neoforge-%@-installer.jar", ver, ver];
    }
    return [NSString stringWithFormat:@"https://maven.minecraftforge.net/net/minecraftforge/forge/%@/forge-%@-installer.jar", ver, ver];
}

#pragma mark - Bridge category

@implementation XYBridge (XYLoader)

- (void)xyGetLoaderVersions:(NSArray *)args {
    NSString *loader = [XYValueString(args.count > 0 ? args[0] : nil) lowercaseString];
    NSString *mc = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *seq = XYValueString(args.count > 2 ? args[2] : nil);
    if (!loader.length || !mc.length) {
        XYJS(@"onLoaderVersions", @[seq, loader, @[]]);
        return;
    }
    XYLog(@"getLoaderVersions loader=%@ mc=%@", loader, mc);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *versions = @[];
        @try {
            if ([loader isEqualToString:@"fabric"] || [loader isEqualToString:@"quilt"]) {
                versions = XYFabricLikeLoaderVersions(loader, mc) ?: @[];
            } else if ([loader isEqualToString:@"forge"]) {
                versions = XYForgeLoaderVersions(mc) ?: @[];
            } else if ([loader isEqualToString:@"neoforge"]) {
                versions = XYNeoForgeLoaderVersions(mc) ?: @[];
            }
        } @catch (NSException *e) {
            XYLog(@"getLoaderVersions failed: %@", e);
        }
        XYJS(@"onLoaderVersions", @[seq, loader, versions ?: @[]]);
    });
}

- (void)xyInstallLoader:(NSArray *)args {
    NSString *loader = [XYValueString(args.count > 0 ? args[0] : nil) lowercaseString];
    NSString *mc = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *ver = XYValueString(args.count > 2 ? args[2] : nil);
    NSString *seq = XYValueString(args.count > 3 ? args[3] : nil);
    if (!loader.length || !mc.length) {
        XYJS(@"onLoaderInstalled", @[seq, @NO, @"参数不完整"]);
        return;
    }
    if (gXYLoaderInstalling) {
        XYJS(@"onLoaderInstalled", @[seq, @NO, @"已有安装任务在进行"]);
        return;
    }
    gXYLoaderInstalling = YES;
    XYJS(@"onLoaderProgress", @[seq, @3, @"准备中"]);
    XYLog(@"installLoader loader=%@ mc=%@ ver=%@", loader, mc, ver);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        NSString *msg = @"";
        @try {
            if ([loader isEqualToString:@"fabric"] || [loader isEqualToString:@"quilt"] ||
                [loader isEqualToString:@"vanilla"]) {
                if ([loader isEqualToString:@"vanilla"]) {
                    // 原版由 JS 下载队列完成（xyapp.html:4907-4910 不会走到这里），保持幂等。
                    ok = YES;
                    msg = mc;
                } else {
                    XYJS(@"onLoaderProgress", @[seq, @10, @"获取加载器信息"]);
                    NSData *data = XYHTTPGetRetry(@[XYFabricLikeProfileURL(loader, mc, ver)], 25);
                    if (!data.length) {
                        msg = @"无法连接加载器服务器";
                    } else {
                        id profile = XYParseJSON([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
                        if (![profile isKindOfClass:NSDictionary.class]) {
                            msg = @"加载器返回了无法解析的数据";
                        } else {
                            // UI 里版本名固定是 "<mc>-<loader>-<ver>"（xyapp.html:4722 buildVersionName），
                            // 安装完成后的轮询与选中项都按这个名字找目录（xyapp.html:4731 instNorm 前缀匹配），
                            // 所以目录名必须照它来，而不是加载器元数据里的 "fabric-loader-<ver>-<mc>"。
                            NSString *lv = ver;
                            if (mc.length && [lv hasPrefix:[mc stringByAppendingString:@"-"]]) {
                                lv = [lv substringFromIndex:mc.length + 1];
                            }
                            NSString *ident = [NSString stringWithFormat:@"%@-%@-%@", mc, loader, lv];
                            NSMutableDictionary *json = [profile mutableCopy];
                            json[@"id"] = ident;
                            if (![json[@"inheritsFrom"] isKindOfClass:NSString.class] || ![json[@"inheritsFrom"] length]) {
                                json[@"inheritsFrom"] = mc;
                            }
                            NSString *dir = [XYGameDir() stringByAppendingPathComponent:@"versions"];
                            dir = [dir stringByAppendingPathComponent:ident];
                            [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                            NSString *jsonPath = [dir stringByAppendingPathComponent:[ident stringByAppendingString:@".json"]];
                            BOOL saved = [XYJSONString(json) writeToFile:jsonPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                            XYJS(@"onLoaderProgress", @[seq, @60, @"写入版本配置"]);
                            if (saved) {
                                ok = YES;
                                msg = ident;
                            } else {
                                msg = @"写入版本文件失败";
                            }
                        }
                    }
                }
            } else if ([loader isEqualToString:@"forge"] || [loader isEqualToString:@"neoforge"]) {
                XYJS(@"onLoaderProgress", @[seq, @10, @"下载安装器"]);
                NSData *jar = XYHTTPGetRetry(@[XYInstallerJarURL(loader, ver)], 90);
                if (!jar.length) {
                    msg = @"下载安装器失败";
                } else {
                    NSString *tmpDir = NSTemporaryDirectory();
                    NSString *jarPath = [tmpDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@-installer.jar", loader, ver]];
                    [[NSFileManager defaultManager] removeItemAtPath:jarPath error:nil];
                    if ([jar writeToFile:jarPath atomically:YES]) {
                        ok = YES;
                        msg = @"started";
                        dispatch_async(dispatch_get_main_queue(), ^{
                            JavaGUIViewController *vc = [[JavaGUIViewController alloc] init];
                            vc.filepath = jarPath;
                            [vc setHitEnterAfterWindowShown:YES];
                            UIWindow *window = nil;
                            for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
                                if (candidate.isKeyWindow) { window = candidate; break; }
                            }
                            UIViewController *root = window.rootViewController;
                            while (root.presentedViewController) root = root.presentedViewController;
                            vc.modalPresentationStyle = UIModalPresentationFullScreen;
                            [root presentViewController:vc animated:YES completion:nil];
                        });
                    } else {
                        msg = @"写入安装器失败";
                    }
                }
            } else {
                msg = @"unsupported";
            }
        } @catch (NSException *e) {
            ok = NO;
            msg = e.reason ?: e.name;
        }

        NSString *finalMsg = [msg stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        gXYLoaderInstalling = NO;
        XYJS(@"onLoaderInstalled", @[seq, @(ok), finalMsg ?: @""]);
        if (ok) XYJS(@"reloadInstalledVersions", @[]);
    });
}

@end

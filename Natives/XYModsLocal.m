#import "XYModsLocal.h"
#import "XYBridge.h"
#import "XYCommon.h"
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// 当前版本 id 存在 NSUserDefaults（与 XYBridge.m 的 kXYDefaultsCurrentVersion 同键）。
static NSString *const kXYModsCurrentVersionKey = @"xycl.currentVersion";

#pragma mark - Paths

static NSString *XYMLModsDir(void) {
    NSString *dir = [XYGameDir() stringByAppendingPathComponent:@"mods"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *XYMLTypeDir(NSString *type) {
    if ([type isEqualToString:@"shader"]) return [XYGameDir() stringByAppendingPathComponent:@"shaderpacks"];
    if ([type isEqualToString:@"resourcepack"]) return [XYGameDir() stringByAppendingPathComponent:@"resourcepacks"];
    return XYMLModsDir();
}

// 对应 LauncherActivity.java:715-735：优先 inheritsFrom，其次版本 json 的 id，最后按 '-' 截断。
static NSString *XYMLGameVersion(void) {
    NSString *ident = XYStringDefault(kXYModsCurrentVersionKey, @"");
    if (!ident.length) return @"";
    NSString *jsonPath = [[[XYGameDir() stringByAppendingPathComponent:@"versions"]
                            stringByAppendingPathComponent:ident]
                           stringByAppendingPathComponent:[ident stringByAppendingString:@".json"]];
    NSData *data = [NSData dataWithContentsOfFile:jsonPath];
    if (data.length) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) {
            NSString *base = XYValueString(((NSDictionary *)json)[@"inheritsFrom"]);
            if (base.length) return base;
            NSString *own = XYValueString(((NSDictionary *)json)[@"id"]);
            if (own.length) return own;
        }
    }
    NSRange dash = [ident rangeOfString:@"-"];
    if (dash.location != NSNotFound && dash.location > 0) return [ident substringToIndex:dash.location];
    return ident;
}

// 对应 LauncherActivity.java:737-750：从当前版本 id 推断加载器。
static NSString *XYMLLoaderName(void) {
    NSString *low = [XYStringDefault(kXYModsCurrentVersionKey, @"") lowercaseString];
    if ([low containsString:@"neoforge"]) return @"neoforge";
    if ([low containsString:@"forge"]) return @"forge";
    if ([low containsString:@"fabric"]) return @"fabric";
    if ([low containsString:@"quilt"]) return @"quilt";
    return @"vanilla";
}

// 对应 LauncherActivity.java:651-660：最多 3 个用 '/' 连接，超 3 加 '/…'。
static NSString *XYMLJoinShort(NSArray *list) {
    if (!list.count) return @"";
    NSUInteger limit = MIN(list.count, (NSUInteger)3);
    NSMutableArray<NSString *> *items = [NSMutableArray arrayWithCapacity:limit];
    for (NSUInteger i = 0; i < limit; i++) [items addObject:XYValueString(list[i])];
    NSString *joined = [items componentsJoinedByString:@"/"];
    if (list.count > 3) joined = [joined stringByAppendingString:@"/…"];
    return joined;
}

static long long XYMLFileSize(NSString *path) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return [attrs[NSFileSize] longLongValue];
}

static BOOL XYMLIsFile(NSString *path) {
    BOOL isDir = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
    return exists && !isDir;
}

// 对应 LauncherActivity.java:666-674：meta 缺失或损坏时返回空字典。
static NSDictionary *XYMLReadMeta(void) {
    NSString *path = [XYMLModsDir() stringByAppendingPathComponent:@"xy_modmeta.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? (NSDictionary *)json : @{};
}

// 对应 LauncherActivity.java:1164-1184 appendTypeMods。
static void XYMLAppendTypeMods(NSMutableArray<NSDictionary *> *out, NSString *dir, NSString *type) {
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    if (!names.count) return;
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (!XYMLIsFile(path)) continue;
        NSString *low = [name lowercaseString];
        BOOL disabled = [low hasSuffix:@".disabled"];
        if (!disabled && ![low hasSuffix:@".zip"] && ![low hasSuffix:@".jar"]) continue;
        [out addObject:@{@"name": name,
                         @"enabled": @(!disabled),
                         @"size": @(XYMLFileSize(path)),
                         @"title": disabled ? [name substringToIndex:name.length - 9] : name,
                         @"type": type,
                         @"compatible": @YES,
                         @"deps": @[]}];
    }
}

// 对应 LauncherActivity.java:1186-1195 findContentFile。
static NSString *XYMLFindContentFile(NSString *name) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in @[XYMLModsDir(), XYMLTypeDir(@"shader"), XYMLTypeDir(@"resourcepack")]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        if (XYMLIsFile(path)) return path;
        NSString *altName = [name hasSuffix:@".disabled"] ? [name substringToIndex:name.length - 9]
                                                          : [name stringByAppendingString:@".disabled"];
        NSString *alt = [dir stringByAppendingPathComponent:altName];
        if (XYMLIsFile(alt)) return alt;
    }
    return nil;
}

// 拷进 mods 目录，同名覆盖（Java FileOutputStream 语义）。
static NSString *XYMLCopyIntoMods(NSString *src, NSString *name) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = XYMLModsDir();
    NSString *dst = [dir stringByAppendingPathComponent:name];
    if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
    NSError *error = nil;
    if (![fm copyItemAtPath:src toPath:dst error:&error]) {
        XYLog(@"import mod copy failed %@ -> %@: %@", src, dst, error);
        return nil;
    }
    return dst;
}

#pragma mark - Document picker

// UIDocumentPicker 的代理单独放一个小对象，避免和 XYBridge 的背景选择器抢代理。
@interface XYMLImportPicker : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, copy) void (^completion)(NSURL * _Nullable url);
+ (instancetype)shared;
- (void)presentFrom:(UIViewController *)controller completion:(void (^)(NSURL * _Nullable url))completion;
@end

@implementation XYMLImportPicker

+ (instancetype)shared {
    static XYMLImportPicker *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [XYMLImportPicker new]; });
    return shared;
}

- (void)presentFrom:(UIViewController *)controller completion:(void (^)(NSURL * _Nullable url))completion {
    self.completion = completion;
    NSMutableArray<UTType *> *types = [NSMutableArray array];
    for (NSString *ext in @[@"jar", @"zip"]) {
        UTType *type = [UTType typeWithFilenameExtension:ext];
        if (type) [types addObject:type];
    }
    if (!types.count) [types addObject:UTTypeData];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    [controller presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    void (^completion)(NSURL * _Nullable) = self.completion;
    self.completion = nil;
    if (completion) completion(urls.firstObject);
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.completion = nil;
}

@end

static UIViewController *XYMLTopViewController(void) {
    UIWindow *window = nil;
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
        if (candidate.isKeyWindow) { window = candidate; break; }
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController) controller = controller.presentedViewController;
    return controller;
}

#pragma mark - Bridge category

@implementation XYBridge (XYModsLocal)

// 对应 LauncherActivity.java:2038-2089：mods 目录 + shaderpacks/resourcepacks 的对象数组。
- (id)xyListMods:(NSArray *)args {
    (void)args;
    @try {
        NSString *dir = XYMLModsDir();
        NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        NSDictionary *meta = XYMLReadMeta();
        NSString *curVer = XYMLGameVersion();
        NSString *curLoader = XYMLLoaderName();
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
            NSString *path = [dir stringByAppendingPathComponent:name];
            if (!XYMLIsFile(path)) continue;
            BOOL disabled = [name hasSuffix:@".jar.disabled"];
            if (!disabled && ![name hasSuffix:@".jar"]) continue;
            NSString *bare = disabled ? [name substringToIndex:name.length - 9] : name;
            NSMutableDictionary *item = [@{@"name": name,
                                           @"enabled": @(!disabled),
                                           @"size": @(XYMLFileSize(path))} mutableCopy];
            NSDictionary *m = meta[name];
            if (![m isKindOfClass:NSDictionary.class]) m = meta[bare];
            if ([m isKindOfClass:NSDictionary.class]) {
                id titleValue = m[@"title"];
                item[@"title"] = titleValue ? XYValueString(titleValue) : bare;
                NSString *loader = XYValueString(m[@"loader"]);
                item[@"loader"] = loader;
                NSArray *games = [m[@"game"] isKindOfClass:NSArray.class] ? m[@"game"] : @[];
                BOOL ok = YES;
                if (games.count && curVer.length) {
                    BOOL match = NO;
                    for (id game in games) {
                        if ([XYValueString(game) isEqualToString:curVer]) { match = YES; break; }
                    }
                    if (!match) ok = NO;
                }
                if (ok && loader.length && curLoader.length && ![loader isEqualToString:curLoader]) ok = NO;
                item[@"compatible"] = @(ok);
                item[@"game"] = XYMLJoinShort(games);
                item[@"deps"] = [m[@"deps"] isKindOfClass:NSArray.class] ? m[@"deps"] : @[];
            } else {
                item[@"title"] = bare;
                item[@"compatible"] = @YES;
                item[@"deps"] = @[];
            }
            item[@"type"] = @"mod";
            [out addObject:item];
        }
        XYMLAppendTypeMods(out, XYMLTypeDir(@"shader"), @"shader");
        XYMLAppendTypeMods(out, XYMLTypeDir(@"resourcepack"), @"resourcepack");
        XYLog(@"list-mods dir=%@ count=%lu", dir, (unsigned long)out.count);
        NSString *json = XYJSONString(out);
        return json.length ? json : @"[]";
    } @catch (NSException *e) {
        XYLog(@"listMods failed: %@", e);
        return @"[]";
    }
}

// 对应 LauncherActivity.java:2092-2098：mods 目录绝对路径（顺手创建）。
- (id)xyGetModsDir:(NSArray *)args {
    (void)args;
    @try {
        return XYMLModsDir();
    } @catch (NSException *e) {
        return @"";
    }
}

// 对应 LauncherActivity.java:2528-2536：按名字删，找不到返回 NO。
- (id)xyDeleteMod:(NSArray *)args {
    @try {
        NSString *name = XYValueString(args.count > 0 ? args[0] : nil);
        if (!name.length) return @NO;
        NSString *path = XYMLFindContentFile(name);
        if (!path) return @NO;
        BOOL ok = [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        XYLog(@"deleteMod %@ -> %d", name, ok);
        return @(ok);
    } @catch (NSException *e) {
        XYLog(@"deleteMod failed: %@", e);
        return @NO;
    }
}

// 对应 LauncherActivity.java:2539-2550：用 .disabled 后缀重命名开关。
- (id)xySetModEnabled:(NSArray *)args {
    @try {
        NSString *name = XYValueString(args.count > 0 ? args[0] : nil);
        BOOL enabled = XYBoolValue(args.count > 1 ? args[1] : nil);
        if (!name.length) return @NO;
        NSString *src = XYMLFindContentFile(name);
        if (!src) return @NO;
        NSString *target = enabled
            ? ([name hasSuffix:@".disabled"] ? [name substringToIndex:name.length - 9] : name)
            : ([name hasSuffix:@".disabled"] ? name : [name stringByAppendingString:@".disabled"]);
        NSString *dir = [src stringByDeletingLastPathComponent];
        NSString *dst = [dir stringByAppendingPathComponent:target];
        if ([dst isEqualToString:src]) return @YES;
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:dst]) [fm removeItemAtPath:dst error:nil];
        BOOL ok = [fm moveItemAtPath:src toPath:dst error:nil];
        XYLog(@"setModEnabled %@ -> %d (%@)", name, ok, target);
        return @(ok);
    } @catch (NSException *e) {
        XYLog(@"setModEnabled failed: %@", e);
        return @NO;
    }
}

// 对应 LauncherActivity.java:2299-2310 + 561-592：选择 .jar/.zip 后拷进 mods。
- (id)xyImportMod:(NSArray *)args {
    (void)args;
    @try {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIViewController *host = XYMLTopViewController();
            if (!host) {
                XYLog(@"importMod: no view controller");
                return;
            }
            [[XYMLImportPicker shared] presentFrom:host completion:^(NSURL *url) {
                if (!url) return;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @try {
                        NSString *name = url.lastPathComponent ?: @"";
                        NSString *low = [name lowercaseString];
                        if (![low hasSuffix:@".jar"] && ![low hasSuffix:@".zip"]) {
                            name = [NSString stringWithFormat:@"mod_%lld.jar", (long long)(NSDate.date.timeIntervalSince1970 * 1000)];
                        }
                        BOOL scoped = [url startAccessingSecurityScopedResource];
                        NSString *dst = XYMLCopyIntoMods(url.path, name);
                        if (scoped) [url stopAccessingSecurityScopedResource];
                        XYLog(@"importMod %@ -> %@", name, dst ?: @"failed");
                    } @catch (NSException *e) {
                        XYLog(@"importMod failed: %@", e);
                    }
                    XYJS(@"loadMods", @[]);
                });
            }];
        });
    } @catch (NSException *e) {
        XYLog(@"importMod present failed: %@", e);
    }
    return @"";
}

// 对应 LauncherActivity.java:2493-2525：从绝对路径拷进 mods，去掉 .disabled 后缀。
- (id)xyImportModPath:(NSArray *)args {
    @try {
        NSString *raw = XYValueString(args.count > 0 ? args[0] : nil);
        if (!raw.length) return @"";
        NSString *path = XYPathInGame(raw);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @try {
                if (!XYMLIsFile(path)) {
                    XYLog(@"importModPath: not a file %@", path);
                } else {
                    NSString *name = path.lastPathComponent;
                    if ([name.lowercaseString hasSuffix:@".disabled"]) {
                        name = [name substringToIndex:name.length - 9];
                    }
                    NSString *dst = XYMLCopyIntoMods(path, name);
                    XYLog(@"importModPath %@ -> %@", name, dst ?: @"failed");
                }
            } @catch (NSException *e) {
                XYLog(@"importModPath failed: %@", e);
            }
            XYJS(@"loadMods", @[]);
        });
    } @catch (NSException *e) {
        XYLog(@"importModPath failed: %@", e);
    }
    return @"";
}

@end

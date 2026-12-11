#import "XYModsNet.h"
#import "XYBridge.h"
#import "XYCommon.h"
#import "XYWebViewController.h"

// Modrinth 相关网络实现：搜索 / 安装 / 版本列表 / 前置 / 冲突检测。
// 契约见 docs/bridge-spec.md B.11、B.12、B.13 与 C.1、C.2。

static NSString *const kXYMNBase = @"https://api.modrinth.com/v2";
static NSString *const kXYMNVersionKey = @"xycl.currentVersion";
static volatile BOOL gXYMNCheckCancelled = NO;

#pragma mark - JS 字面量 / 裸回调

static NSString *XYMNQuote(NSString *text) {
    if (!text.length) return @"\"\"";
    NSMutableString *out = [NSMutableString stringWithString:@"\""];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        switch (c) {
            case '"': [out appendString:@"\\\""]; break;
            case '\\': [out appendString:@"\\\\"]; break;
            case '\n': [out appendString:@"\\n"]; break;
            case '\r': [out appendString:@"\\r"]; break;
            case '\t': [out appendString:@"\\t"]; break;
            default:
                if (c < 0x20) [out appendFormat:@"\\u%04x", c];
                else [out appendFormat:@"%C", c];
        }
    }
    [out appendString:@"\""];
    return out;
}

static NSString *XYMNLiteral(id value) {
    if (!value || value == NSNull.null) return @"null";
    if ([value isKindOfClass:NSNumber.class]) {
        NSNumber *number = (NSNumber *)value;
        if (CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()) return number.boolValue ? @"true" : @"false";
        return number.stringValue;
    }
    if ([value isKindOfClass:NSString.class]) return XYMNQuote((NSString *)value);
    if ([value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class]) return XYJSONString(value);
    return XYMNQuote(XYValueString(value));
}

// 无 if(window.fn) 保护的裸调用（C.2 第 7/8/9 条）。
static void XYMNRawJS(XYBridge *bridge, NSString *function, NSArray *args) {
    if (!bridge || !function.length) return;
    NSMutableString *js = [NSMutableString stringWithFormat:@"%@(", function];
    for (NSUInteger i = 0; i < args.count; i++) {
        if (i) [js appendString:@","];
        [js appendString:XYMNLiteral(args[i])];
    }
    [js appendString:@");"];
    XYWebViewController *controller = nil;
    @try { controller = [bridge valueForKey:@"controller"]; } @catch (NSException *e) { controller = nil; }
    if ([controller isKindOfClass:XYWebViewController.class]) [controller evalJS:js];
}

#pragma mark - HTTP

static NSString *XYMNURLEncode(NSString *text) {
    static NSCharacterSet *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._*"].mutableCopy;
        allowed = set.copy;
    });
    return [text stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSData *XYMNHTTPGet(NSString *pathOrURL, NSTimeInterval timeout) {
    NSString *full = [pathOrURL hasPrefix:@"http"] ? pathOrURL : [kXYMNBase stringByAppendingString:pathOrURL];
    NSURL *url = [NSURL URLWithString:full];
    if (!url.scheme) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    [request setValue:@"XYCL-iOS/2.0.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block NSData *result = nil;
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (!error && data.length && code >= 200 && code < 300) result = data;
        dispatch_semaphore_signal(sema);
    }] resume];
    if (dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2) * NSEC_PER_SEC))) != 0) return nil;
    return result;
}

static id XYMNGetJSON(NSString *pathOrURL, NSTimeInterval timeout) {
    NSData *data = XYMNHTTPGet(pathOrURL, timeout);
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return json;
}

static NSString *XYMNJSONArrayParam(NSString *value) {
    return XYJSONString(@[value ?: @""]);
}

#pragma mark - 路径 / 版本 / 加载器

static NSString *XYMNVersionIdent(void) {
    return XYStringDefault(kXYMNVersionKey, @"");
}

// 对应 LauncherActivity.java:715-735：inheritsFrom → id → 按加载器前缀 / '-' 截断。
static NSString *XYMNGameVersion(void) {
    NSString *ident = XYMNVersionIdent();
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
    NSString *low = ident.lowercaseString;
    if ([low hasPrefix:@"fabric-loader-"] || [low hasPrefix:@"quilt-loader-"]) {
        NSRange dash = [ident rangeOfString:@"-" options:NSBackwardsSearch];
        if (dash.location != NSNotFound && dash.location + 1 < ident.length) return [ident substringFromIndex:dash.location + 1];
    }
    if ([low hasPrefix:@"forge-"]) {
        NSArray<NSString *> *parts = [ident componentsSeparatedByString:@"-"];
        if (parts.count >= 2 && parts[1].length) return parts[1];
    }
    // neoforge 版本号无法反推 MC 版本，宁可不过滤。
    if ([low hasPrefix:@"neoforge-"]) return @"";
    NSRange dash = [ident rangeOfString:@"-"];
    if (dash.location != NSNotFound && dash.location > 0) return [ident substringToIndex:dash.location];
    return ident;
}

// 对应 LauncherActivity.java:737-750。
static NSString *XYMNLoaderName(void) {
    NSString *low = [XYMNVersionIdent() lowercaseString];
    if (!low.length) return @"vanilla";
    if ([low hasPrefix:@"neoforge-"] || [low containsString:@"neoforge"]) return @"neoforge";
    if ([low hasPrefix:@"forge-"] || [low containsString:@"forge"]) return @"forge";
    if ([low hasPrefix:@"fabric-loader-"] || [low containsString:@"fabric"]) return @"fabric";
    if ([low hasPrefix:@"quilt-loader-"] || [low containsString:@"quilt"]) return @"quilt";
    return @"vanilla";
}

static NSString *XYMNModsDir(void) {
    NSString *dir = [XYGameDir() stringByAppendingPathComponent:@"mods"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

// 对应 LauncherActivity.java:1156-1162。
static NSString *XYMNTypeDir(NSString *type) {
    NSString *dir = XYMNModsDir();
    if ([type isEqualToString:@"shader"]) dir = [XYGameDir() stringByAppendingPathComponent:@"shaderpacks"];
    else if ([type isEqualToString:@"resourcepack"]) dir = [XYGameDir() stringByAppendingPathComponent:@"resourcepacks"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

// 文件名推断模组 id（无 meta.modId 时的兜底，等价于解包 fabric.mod.json 的降级方案）。
static NSString *XYMNModIdFromName(NSString *name) {
    NSString *bare = name;
    if ([bare hasSuffix:@".disabled"]) bare = [bare substringToIndex:bare.length - 9];
    if ([bare hasSuffix:@".jar"]) bare = [bare substringToIndex:bare.length - 4];
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithArray:[bare componentsSeparatedByString:@"-"]];
    while (parts.count > 1) {
        NSString *last = parts.lastObject;
        unichar c = last.length ? [last characterAtIndex:0] : 0;
        if ((c >= '0' && c <= '9') || ((c == 'v' || c == 'V') && last.length > 1 && [last characterAtIndex:1] >= '0' && [last characterAtIndex:1] <= '9')) {
            [parts removeLastObject];
        } else {
            break;
        }
    }
    return [[parts componentsJoinedByString:@"-"] lowercaseString];
}

static NSString *XYMNMetaPath(void) {
    return [XYMNModsDir() stringByAppendingPathComponent:@"xy_modmeta.json"];
}

// 对应 LauncherActivity.java:662-682：缺失或损坏返回空字典。
static NSDictionary *XYMNReadMeta(void) {
    NSData *data = [NSData dataWithContentsOfFile:XYMNMetaPath()];
    if (!data.length) return @{};
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:NSDictionary.class] ? (NSDictionary *)json : @{};
}

static void XYMNWriteMeta(NSDictionary *meta) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:meta ?: @{} options:0 error:nil];
    if (data) [data writeToFile:XYMNMetaPath() atomically:YES];
}

// 对应 LauncherActivity.java:684-713：/projects?ids=[...] → {id:{title,icon}}。
static NSDictionary<NSString *, NSDictionary *> *XYMNProjectIndex(NSArray<NSString *> *ids) {
    NSMutableDictionary<NSString *, NSDictionary *> *out = [NSMutableDictionary dictionary];
    if (!ids.count) return out;
    NSString *path = [NSString stringWithFormat:@"/projects?ids=%@", XYMNURLEncode(XYJSONString(ids))];
    id json = XYMNGetJSON(path, 20);
    if (![json isKindOfClass:NSArray.class]) return out;
    for (id item in (NSArray *)json) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *projectId = XYValueString(((NSDictionary *)item)[@"id"]);
        if (!projectId.length) continue;
        out[projectId] = @{@"title": XYValueString(((NSDictionary *)item)[@"title"]),
                           @"icon": XYValueString(((NSDictionary *)item)[@"icon_url"])};
    }
    return out;
}

#pragma mark - 搜索

static NSArray *XYMNFacets(NSString *type, NSString *loader, NSString *gameVersion) {
    NSMutableArray *facets = [NSMutableArray array];
    [facets addObject:@[[NSString stringWithFormat:@"project_type:%@", type]]];
    if ([type isEqualToString:@"mod"] && loader.length && ![loader isEqualToString:@"vanilla"]) {
        [facets addObject:@[[NSString stringWithFormat:@"categories:%@", loader]]];
    }
    if (gameVersion.length) {
        [facets addObject:@[[NSString stringWithFormat:@"versions:%@", gameVersion]]];
    }
    return facets;
}

// 对应 LauncherActivity.java:770-817：B.12 的 {ok,exact,version,loader,hits}。
static NSString *XYMNSearchJSON(NSString *query, NSString *type) {
    NSString *cat = type.length ? type : @"mod";
    NSMutableString *path = [NSMutableString stringWithFormat:@"/search?limit=20&index=relevance&query=%@", XYMNURLEncode(query ?: @"")];
    [path appendFormat:@"&facets=%@", XYMNURLEncode(XYJSONString(XYMNFacets(cat, XYMNLoaderName(), XYMNGameVersion())))];
    id json = XYMNGetJSON(path, 25);
    if (![json isKindOfClass:NSDictionary.class]) return XYJSONString(@{@"ok": @NO, @"err": @"request failed"});
    NSArray *raw = ((NSDictionary *)json)[@"hits"];
    if (![raw isKindOfClass:NSArray.class]) raw = @[];
    NSMutableArray<NSDictionary *> *hits = [NSMutableArray arrayWithCapacity:raw.count];
    for (id item in raw) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *hit = (NSDictionary *)item;
        NSNumber *downloads = [hit[@"downloads"] isKindOfClass:NSNumber.class] ? hit[@"downloads"] : @0;
        [hits addObject:@{@"id": XYValueString(hit[@"project_id"]),
                          @"title": XYValueString(hit[@"title"]),
                          @"desc": XYValueString(hit[@"description"]),
                          @"author": XYValueString(hit[@"author"]),
                          @"downloads": downloads,
                          @"icon": XYValueString(hit[@"icon_url"])}];
    }
    return XYJSONString(@{@"ok": @YES,
                          @"exact": @YES,
                          @"version": XYMNGameVersion(),
                          @"loader": XYMNLoaderName(),
                          @"hits": hits});
}

#pragma mark - 下载

@interface XYMNDownloader : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) NSString *urlString;
@property (nonatomic, copy) NSString *destPath;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) void (^progressBlock)(NSString *name, NSInteger pct);
@property (nonatomic, copy) void (^completionBlock)(BOOL ok);
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSError *failure;
@property (nonatomic, assign) NSInteger lastBucket;
@property (nonatomic, assign) BOOL finished;
@end

@implementation XYMNDownloader

- (BOOL)run:(NSTimeInterval)timeout {
    NSURL *url = [NSURL URLWithString:self.urlString];
    if (!url.scheme) {
        self.failure = [NSError errorWithDomain:@"XYModsNet" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"bad url"}];
        return NO;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    [request setValue:@"XYCL-iOS/2.0.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    self.lastBucket = -1;
    self.completionBlock = ^(BOOL ok) { (void)ok; dispatch_semaphore_signal(sema); };
    self.session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration
                                                 delegate:self
                                            delegateQueue:nil];
    [[self.session downloadTaskWithRequest:request] resume];
    if (dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2) * NSEC_PER_SEC))) != 0) {
        [self.session invalidateAndCancel];
        self.failure = [NSError errorWithDomain:@"XYModsNet" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"timeout"}];
        return NO;
    }
    [self.session finishTasksAndInvalidate];
    return self.failure == nil;
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (totalBytesExpectedToWrite <= 0 || !self.progressBlock) return;
    NSInteger pct = (NSInteger)((totalBytesWritten * 100) / totalBytesExpectedToWrite);
    NSInteger bucket = MAX(0, MIN(100, pct)) / 20 * 20;
    if (bucket == self.lastBucket) return;
    self.lastBucket = bucket;
    void (^block)(NSString *, NSInteger) = self.progressBlock;
    NSString *name = self.displayName;
    dispatch_async(dispatch_get_main_queue(), ^{ block(name, bucket); });
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    NSInteger code = [downloadTask.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)downloadTask.response).statusCode : 0;
    if (code < 200 || code >= 300) {
        self.failure = [NSError errorWithDomain:@"XYModsNet" code:code
                                      userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)code]}];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *part = [self.destPath stringByAppendingString:@".part"];
    [fm removeItemAtPath:part error:nil];
    NSError *error = nil;
    if (![fm moveItemAtPath:location.path toPath:part error:&error]) {
        self.failure = error;
        return;
    }
    if ([fm fileExistsAtPath:self.destPath]) [fm removeItemAtPath:self.destPath error:nil];
    if (![fm moveItemAtPath:part toPath:self.destPath error:&error]) self.failure = error;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && !self.failure) self.failure = error;
    if (self.finished) return;
    self.finished = YES;
    if (self.completionBlock) self.completionBlock(self.failure == nil);
}

@end

#pragma mark - 安装

// 对应 LauncherActivity.java:949-956：按游戏版本 / 加载器过滤版本列表。
static NSArray *XYMNVersionList(NSString *projectId, NSString *gameVersion, NSString *loader, NSString *type) {
    NSMutableArray<NSString *> *params = [NSMutableArray array];
    if (gameVersion.length) [params addObject:[@"game_versions=" stringByAppendingString:XYMNURLEncode(XYMNJSONArrayParam(gameVersion))]];
    if ([type isEqualToString:@"mod"] && loader.length && ![loader isEqualToString:@"vanilla"]) {
        [params addObject:[@"loaders=" stringByAppendingString:XYMNURLEncode(XYMNJSONArrayParam(loader))]];
    }
    NSString *path = [NSString stringWithFormat:@"/project/%@/version", projectId];
    if (params.count) path = [path stringByAppendingFormat:@"?%@", [params componentsJoinedByString:@"&"]];
    id json = XYMNGetJSON(path, 25);
    return [json isKindOfClass:NSArray.class] ? (NSArray *)json : @[];
}

// 对应 LauncherActivity.java:961-971：优先 release 且 game_versions 含当前版本，最多看前 12 个。
static NSDictionary *XYMNChooseVersion(NSArray *versions, NSString *gameVersion) {
    NSDictionary *release = nil;
    NSDictionary *any = nil;
    NSUInteger limit = MIN(versions.count, (NSUInteger)12);
    for (NSUInteger i = 0; i < limit; i++) {
        id item = versions[i];
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *candidate = (NSDictionary *)item;
        BOOL fits = !gameVersion.length;
        if (!fits) {
            NSArray *games = [candidate[@"game_versions"] isKindOfClass:NSArray.class] ? candidate[@"game_versions"] : @[];
            for (id game in games) {
                if ([XYValueString(game) isEqualToString:gameVersion]) { fits = YES; break; }
            }
        }
        if (!any) any = candidate;
        if (![XYValueString(candidate[@"version_type"]) isEqualToString:@"release"]) continue;
        if (!release) release = candidate;
        if (fits) return candidate;
    }
    return release ?: any;
}

// 对应 LauncherActivity.java:1028-1046：primary 文件优先，否则 files[0]。
static NSDictionary *XYMNPrimaryFile(NSDictionary *version) {
    NSArray *files = [version[@"files"] isKindOfClass:NSArray.class] ? version[@"files"] : @[];
    NSDictionary *first = nil;
    for (id item in files) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        if (!first) first = (NSDictionary *)item;
        if (XYBoolValue(((NSDictionary *)item)[@"primary"])) return (NSDictionary *)item;
    }
    return first;
}

// 下载到对应目录并写 meta，返回 B.13 的纯文本结果。
static NSString *XYMNInstallProject(XYBridge *bridge, NSString *projectId, NSString *gameVersion, NSString *loader, NSString *type) {
    if (!projectId.length) return @"err no project";
    NSArray *versions = XYMNVersionList(projectId, gameVersion, loader, type);
    if (!versions.count) return @"incompatible";
    NSDictionary *version = XYMNChooseVersion(versions, gameVersion);
    if (!version) return @"no-file";
    NSDictionary *file = XYMNPrimaryFile(version);
    NSString *fileURL = XYValueString(file[@"url"]);
    NSString *fileName = [XYValueString(file[@"filename"]) lastPathComponent];
    if (!fileURL.length || !fileName.length) return @"no-file";
    NSString *dest = [XYMNTypeDir(type) stringByAppendingPathComponent:fileName];
    BOOL ok = NO;
    NSString *lastError = @"download failed";
    for (NSInteger attempt = 0; attempt < 3 && !ok; attempt++) {
        XYMNDownloader *downloader = [XYMNDownloader new];
        downloader.urlString = fileURL;
        downloader.destPath = dest;
        downloader.displayName = fileName;
        downloader.progressBlock = ^(NSString *name, NSInteger pct) {
            XYMNRawJS(bridge, @"modProgress", @[name, @(pct)]);
        };
        ok = [downloader run:180];
        if (!ok) lastError = downloader.failure.localizedDescription ?: @"download failed";
    }
    if (!ok) return [@"err " stringByAppendingString:lastError];

    // 安装成功后写 xy_modmeta.json（字段与 LauncherActivity.java:1230-1250 一致）。
    NSMutableArray<NSString *> *depIds = [NSMutableArray array];
    NSArray *deps = [version[@"dependencies"] isKindOfClass:NSArray.class] ? version[@"dependencies"] : @[];
    for (id item in deps) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        if (![XYValueString(((NSDictionary *)item)[@"dependency_type"]) isEqualToString:@"required"]) continue;
        NSString *depId = XYValueString(((NSDictionary *)item)[@"project_id"]);
        if (depId.length && ![depIds containsObject:depId]) [depIds addObject:depId];
    }
    NSMutableArray<NSString *> *indexIds = [NSMutableArray arrayWithObject:projectId];
    for (NSString *depId in depIds) {
        if (![indexIds containsObject:depId]) [indexIds addObject:depId];
    }
    NSDictionary<NSString *, NSDictionary *> *index = XYMNProjectIndex(indexIds);
    NSDictionary *projectInfo = index[projectId];
    NSString *title = XYValueString(projectInfo[@"title"]);
    if (!title.length) title = projectId;
    NSMutableArray<NSDictionary *> *depObjects = [NSMutableArray array];
    for (NSString *depId in depIds) {
        NSDictionary *info = index[depId];
        [depObjects addObject:@{@"id": depId,
                                @"title": info ? XYValueString(info[@"title"]) : depId,
                                @"icon": info ? XYValueString(info[@"icon"]) : @""}];
    }
    NSArray *games = [version[@"game_versions"] isKindOfClass:NSArray.class] ? version[@"game_versions"] : @[];
    NSMutableDictionary *meta = [XYMNReadMeta() mutableCopy];
    meta[fileName] = @{@"title": title,
                       @"project": projectId,
                       @"loader": loader ?: @"",
                       @"game": games,
                       @"deps": depObjects};
    XYMNWriteMeta(meta);
    return @"ok";
}

#pragma mark - 桥分类实现

@implementation XYBridge (XYModsNet)

// 对应 LauncherActivity.java:1930-1933：同步搜索，返回 B.12 JSON。
- (id)xySearchMods:(NSArray *)args {
    NSString *query = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *type = XYValueString(args.count > 1 ? args[1] : nil);
    @try {
        return XYMNSearchJSON(query, type.length ? type : @"mod");
    } @catch (NSException *e) {
        return XYJSONString(@{@"ok": @NO, @"err": (e.reason ?: @"exception")});
    }
}

// 对应 LauncherActivity.java:1935-1948：后台搜索后裸调用 onModSearchResult(json)。
- (id)xySearchModsAsync:(NSArray *)args {
    NSString *query = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *second = XYValueString(args.count > 1 ? args[1] : nil);
    BOOL numeric = second.length > 0;
    for (NSUInteger i = 0; i < second.length; i++) {
        unichar c = [second characterAtIndex:i];
        if (c < '0' || c > '9') { numeric = NO; break; }
    }
    NSString *type = (second.length && !numeric) ? second : @"mod";
    __weak XYBridge *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            NSString *json = XYMNSearchJSON(query, type);
            XYMNRawJS(weakSelf, @"onModSearchResult", @[json]);
        } @catch (NSException *e) {
            XYMNRawJS(weakSelf, @"onModSearchResult", @[XYJSONString(@{@"ok": @NO, @"err": (e.reason ?: @"exception")})]);
        }
    });
    return nil;
}

// 对应 LauncherActivity.java:1950-1953：installModWith(projectId, ver, loader)。
- (id)xyInstallModWith:(NSArray *)args {
    NSString *projectId = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *gameVersion = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *loader = XYValueString(args.count > 2 ? args[2] : nil);
    if (!gameVersion.length) gameVersion = XYMNGameVersion();
    if (!loader.length) loader = XYMNLoaderName();
    __weak XYBridge *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *result = @"err exception";
        @try {
            result = XYMNInstallProject(weakSelf, projectId, gameVersion, loader, @"mod");
        } @catch (NSException *e) {
            result = [@"err " stringByAppendingString:(e.reason ?: @"exception")];
        }
        XYMNRawJS(weakSelf, @"onModInstallResult", @[result, projectId, @"mod"]);
    });
    return nil;
}

// 对应 LauncherActivity.java:1955-1970：installModWithType(projectId, ver, loader, type)。
- (id)xyInstallModWithType:(NSArray *)args {
    NSString *projectId = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *gameVersion = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *loader = XYValueString(args.count > 2 ? args[2] : nil);
    NSString *type = XYValueString(args.count > 3 ? args[3] : nil);
    if (!type.length) type = @"mod";
    if (!gameVersion.length) gameVersion = XYMNGameVersion();
    if (!loader.length && [type isEqualToString:@"mod"]) loader = XYMNLoaderName();
    __weak XYBridge *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *result = @"err exception";
        @try {
            result = XYMNInstallProject(weakSelf, projectId, gameVersion, loader, type);
        } @catch (NSException *e) {
            result = [@"err " stringByAppendingString:(e.reason ?: @"exception")];
        }
        XYMNRawJS(weakSelf, @"onModInstallResult", @[result, projectId, type]);
    });
    return nil;
}

// 对应 LauncherActivity.java:1972-1975：同步安装，返回 B.13 纯文本。
- (id)xyInstallModFromModrinth:(NSArray *)args {
    NSString *projectId = XYValueString(args.count > 0 ? args[0] : nil);
    @try {
        return XYMNInstallProject(self, projectId, XYMNGameVersion(), XYMNLoaderName(), @"mod");
    } @catch (NSException *e) {
        return [@"err " stringByAppendingString:(e.reason ?: @"exception")];
    }
}

// 对应 LauncherActivity.java:1983-2035：onModVersions(seq, loader, {v,o})。
- (id)xyGetModVersions:(NSArray *)args {
    NSString *projectId = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *loader = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *seq = XYValueString(args.count > 3 ? args[3] : (args.count > 2 ? args[2] : nil));
    BOOL filtered = loader.length && ![loader isEqualToString:@"vanilla"];
    __weak XYBridge *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSString *> *versions = [NSMutableArray array];
        NSMutableArray<NSString *> *others = [NSMutableArray array];
        @try {
            NSMutableString *path = [NSMutableString stringWithFormat:@"/project/%@/version", projectId];
            if (filtered) [path appendFormat:@"?loaders=%@", XYMNURLEncode(XYMNJSONArrayParam(loader))];
            id json = XYMNGetJSON(path, 25);
            NSArray *list = [json isKindOfClass:NSArray.class] ? (NSArray *)json : @[];
            NSMutableOrderedSet<NSString *> *set = [NSMutableOrderedSet orderedSet];
            for (id item in list) {
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSArray *games = ((NSDictionary *)item)[@"game_versions"];
                if (![games isKindOfClass:NSArray.class]) continue;
                for (id game in games) {
                    NSString *name = XYValueString(game);
                    if (name.length) [set addObject:name];
                }
            }
            [versions addObjectsFromArray:set.array];
            if (filtered && !versions.count) {
                id all = XYMNGetJSON([NSString stringWithFormat:@"/project/%@/version", projectId], 25);
                NSMutableOrderedSet<NSString *> *loaderSet = [NSMutableOrderedSet orderedSet];
                for (id item in ([all isKindOfClass:NSArray.class] ? (NSArray *)all : @[])) {
                    if (![item isKindOfClass:NSDictionary.class]) continue;
                    NSArray *loaders = ((NSDictionary *)item)[@"loaders"];
                    if (![loaders isKindOfClass:NSArray.class]) continue;
                    for (id name in loaders) {
                        NSString *value = XYValueString(name);
                        if (value.length) [loaderSet addObject:value];
                    }
                }
                [others addObjectsFromArray:loaderSet.array];
            }
        } @catch (NSException *e) {
            (void)e;
        }
        NSDictionary *payload = @{@"v": versions, @"o": others};
        XYMNRawJS(weakSelf, @"onModVersions", @[seq, loader ?: @"", payload]);
    });
    return nil;
}

// 对应 LauncherActivity.java:2246-2297：onModDeps(seq, [{id,title,icon}])。
- (id)xyGetModDeps:(NSArray *)args {
    NSString *projectId = XYValueString(args.count > 0 ? args[0] : nil);
    NSString *loader = XYValueString(args.count > 1 ? args[1] : nil);
    NSString *game = XYValueString(args.count > 2 ? args[2] : nil);
    NSString *seq = XYValueString(args.count > 3 ? args[3] : (args.count > 2 ? args[2] : nil));
    __weak XYBridge *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *out = @[];
        @try {
            NSMutableArray<NSString *> *params = [NSMutableArray array];
            if (game.length) [params addObject:[@"game_versions=" stringByAppendingString:XYMNURLEncode(XYMNJSONArrayParam(game))]];
            if (loader.length && ![loader isEqualToString:@"vanilla"]) {
                [params addObject:[@"loaders=" stringByAppendingString:XYMNURLEncode(XYMNJSONArrayParam(loader))]];
            }
            NSMutableString *path = [NSMutableString stringWithFormat:@"/project/%@/version", projectId];
            if (params.count) [path appendFormat:@"?%@", [params componentsJoinedByString:@"&"]];
            id json = XYMNGetJSON(path, 25);
            NSArray *list = [json isKindOfClass:NSArray.class] ? (NSArray *)json : @[];
            NSMutableOrderedSet<NSString *> *ids = [NSMutableOrderedSet orderedSet];
            if (list.count && [list[0] isKindOfClass:NSDictionary.class]) {
                NSArray *deps = ((NSDictionary *)list[0])[@"dependencies"];
                if ([deps isKindOfClass:NSArray.class]) {
                    for (id item in deps) {
                        if (![item isKindOfClass:NSDictionary.class]) continue;
                        if (![XYValueString(((NSDictionary *)item)[@"dependency_type"]) isEqualToString:@"required"]) continue;
                        NSString *depId = XYValueString(((NSDictionary *)item)[@"project_id"]);
                        if (depId.length) [ids addObject:depId];
                    }
                }
            }
            NSDictionary<NSString *, NSDictionary *> *index = XYMNProjectIndex(ids.array);
            NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
            for (NSString *depId in ids) {
                NSDictionary *info = index[depId];
                [items addObject:@{@"id": depId,
                                   @"title": info ? XYValueString(info[@"title"]) : depId,
                                   @"icon": info ? XYValueString(info[@"icon"]) : @""}];
            }
            out = items;
        } @catch (NSException *e) {
            (void)e;
        }
        XYMNRawJS(weakSelf, @"onModDeps", @[seq, out]);
    });
    return nil;
}

// 对应 LauncherActivity.java:3150-3155：取消冲突检测。
- (id)xyCancelModCheck:(NSArray *)args {
    (void)args;
    gXYMNCheckCancelled = YES;
    return nil;
}

// 对应 LauncherActivity.java:3228-3363：扫描 mods 目录找冲突/缺前置（B.11）。
- (id)xyCheckModConflicts:(NSArray *)args {
    (void)args;
    gXYMNCheckCancelled = NO;
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = XYMNModsDir();
        NSArray<NSString *> *names = [[fm contentsOfDirectoryAtPath:dir error:nil] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray<NSString *> *jars = [NSMutableArray array];
        for (NSString *name in names ?: @[]) {
            if (![name hasSuffix:@".jar"]) continue;
            BOOL isDir = NO;
            if ([fm fileExistsAtPath:[dir stringByAppendingPathComponent:name] isDirectory:&isDir] && !isDir) [jars addObject:name];
        }
        NSDictionary *meta = XYMNReadMeta();
        NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *owners = [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *allDeps = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *depOwner = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *installed = [NSMutableSet set];
        NSInteger total = (NSInteger)jars.count;
        for (NSUInteger i = 0; i < jars.count; i++) {
            if (gXYMNCheckCancelled) break;
            NSString *name = jars[i];
            NSDictionary *entry = [meta[name] isKindOfClass:NSDictionary.class] ? meta[name] : nil;
            NSString *modId = XYValueString(entry[@"modId"]);
            if (!modId.length) modId = XYMNModIdFromName(name);
            if (modId.length) {
                NSMutableArray<NSString *> *list = owners[modId];
                if (!list) { list = [NSMutableArray array]; owners[modId] = list; }
                [list addObject:name];
            }
            NSString *project = XYValueString(entry[@"project"]);
            if (project.length) [installed addObject:project];
            NSArray *deps = [entry[@"deps"] isKindOfClass:NSArray.class] ? entry[@"deps"] : @[];
            for (id item in deps) {
                NSString *depId = [item isKindOfClass:NSDictionary.class]
                    ? XYValueString(((NSDictionary *)item)[@"id"]) : XYValueString(item);
                if (!depId.length) continue;
                [allDeps addObject:depId];
                if (!depOwner[depId]) depOwner[depId] = name;
            }
            NSInteger pct = total == 0 ? 100 : (NSInteger)((i + 1) * 100 / (NSUInteger)total);
            XYMNRawJS(self, @"modCheckProgress", @[@(pct)]);
        }

        NSMutableArray<NSString *> *conflicts = [NSMutableArray array];
        for (NSString *modId in [owners.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSArray<NSString *> *list = owners[modId];
            if (list.count < 2) continue;
            [conflicts addObject:[NSString stringWithFormat:@"%@ 与 %@ 冲突：两个模组使用了相同的模组 ID（%@），只能保留其中一个", list[0], list[1], modId]];
        }

        NSMutableArray<NSString *> *missing = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        NSSet<NSString *> *ignored = [NSSet setWithArray:@[@"minecraft", @"forge", @"neoforge", @"fabricloader",
                                                           @"fabric", @"java", @"cloth-config", @"cloth_config"]];
        for (NSString *depId in allDeps) {
            NSString *low = depId.lowercaseString;
            if ([ignored containsObject:low]) continue;
            if (owners[depId] || [installed containsObject:depId] || [seen containsObject:depId]) continue;
            [seen addObject:depId];
            NSString *owner = depOwner[depId] ?: @"某个模组";
            [missing addObject:[NSString stringWithFormat:@"%@ 缺少前置模组：%@（未安装）", owner, depId]];
        }

        return XYJSONString(@{@"ok": @YES,
                              @"conflicts": conflicts,
                              @"missing": missing,
                              @"cancelled": @(gXYMNCheckCancelled),
                              @"total": @(total)});
    } @catch (NSException *e) {
        return XYJSONString(@{@"ok": @NO, @"err": (e.reason ?: @"exception")});
    }
}

@end

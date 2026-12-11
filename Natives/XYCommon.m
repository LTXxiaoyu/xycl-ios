#import "XYCommon.h"
#import "XYWebViewController.h"
#import <UIKit/UIKit.h>

static __weak XYWebViewController *gXYWebTarget = nil;

void XYSetWebTarget(XYWebViewController *controller) {
    gXYWebTarget = controller;
}

NSString *XYHomeDir(void) {
    const char *home = getenv("AME_HOME");
    if (home && strlen(home) > 0) return [NSString stringWithUTF8String:home];
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject copy];
}

NSString *XYGameDir(void) {
    const char *gameDir = getenv("GAME_DIR");
    if (gameDir && strlen(gameDir) > 0) return [NSString stringWithUTF8String:gameDir];
    return [XYHomeDir() stringByAppendingPathComponent:@".minecraft"];
}

NSString *XYPathInGame(NSString *relative) {
    if (relative.length == 0) return XYGameDir();
    if ([relative hasPrefix:@"/"]) return relative;
    return [XYGameDir() stringByAppendingPathComponent:relative];
}

NSString *XYJSONString(id object) {
    if (!object) return @"";
    if ([object isKindOfClass:NSString.class]) return object;
    if (![NSJSONSerialization isValidJSONObject:object]) return @"";
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (!data) return @"";
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

id XYParseJSON(NSString *text) {
    if (![text isKindOfClass:NSString.class] || !text.length) return nil;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingAllowFragments error:nil] : nil;
}

NSUserDefaults *XYDefaults(void) { return NSUserDefaults.standardUserDefaults; }

NSString *XYStringDefault(NSString *key, NSString *fallback) {
    id value = [XYDefaults() objectForKey:key];
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return fallback ?: @"";
}

NSString *XYValueString(id value) {
    if (!value || value == NSNull.null) return @"";
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value stringValue];
    return XYJSONString(value);
}

BOOL XYBoolValue(id value) {
    if (!value || value == NSNull.null) return NO;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:NSString.class]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"] || [lower integerValue] != 0;
    }
    return NO;
}

NSInteger XYIntValue(id value) {
    if (!value || value == NSNull.null) return 0;
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value integerValue];
    return [(NSString *)value integerValue];
}

static NSString *XYJSLiteral(id value) {
    if (!value || value == NSNull.null) return @"null";
    if ([value isKindOfClass:NSNumber.class]) {
        // @YES/@NO 是 NSNumber，但必须序列化成 true/false，否则 HTML 收到 1/0。
        if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
            return [(NSNumber *)value boolValue] ? @"true" : @"false";
        }
        double d = [(NSNumber *)value doubleValue];
        if (d == (double)(long long)d) return [NSString stringWithFormat:@"%lld", (long long)d];
        return [NSString stringWithFormat:@"%.6f", d];
    }
    if ([value isKindOfClass:NSString.class]) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:@[value] options:0 error:nil];
        NSString *wrapped = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (wrapped.length >= 2) return [wrapped substringWithRange:NSMakeRange(1, wrapped.length - 2)];
        return @"\"\"";
    }
    NSString *json = XYJSONString(value);
    return json.length > 0 ? json : @"null";
}

void XYJS(NSString *function, NSArray *args) {
    NSMutableString *js = [NSMutableString stringWithFormat:@"if(window.%@)window.%@(", function, function];
    for (NSUInteger i = 0; i < args.count; i++) {
        if (i) [js appendString:@","];
        [js appendString:XYJSLiteral(args[i])];
    }
    [js appendString:@");"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [gXYWebTarget evalJS:js];
    });
}

void XYLog(NSString *format, ...) {
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    NSLog(@"[XYCL] %@", message);
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"MM-dd HH:mm:ss.SSS";
    });
    NSString *entry = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:NSDate.date], message ?: @""];
    static NSLock *lock = nil;
    static dispatch_once_t once2;
    dispatch_once(&once2, ^{ lock = [NSLock new]; });
    [lock lock];
    NSString *path = [XYHomeDir() stringByAppendingPathComponent:@"xy_ui.log"];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        } @catch (NSException *e) {
            NSLog(@"[XYCL] log write failed: %@", e);
        }
    }
    [lock unlock];
}

//
//  XYUPnP.m
//  Amethyst-iOS
//
//  UPnP（IGD）端口映射，语义逐条对齐安卓 net.kdt.pojavlaunch.utils.UpnpPortMapper：
//  SSDP 发现 -> 拉设备描述找 WANIPConnection/WANPPPConnection -> SOAP GetExternalIPAddress
//  -> AddPortMapping；Unmap 走 DeletePortMapping。只依赖 Foundation + BSD socket。
//

#import "XYUPnP.h"

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <netdb.h>
#import <netinet/in.h>
#import <string.h>
#import <sys/select.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <sys/types.h>
#import <unistd.h>

#pragma mark - 常量

static const int kXYUPnPDiscoverTimeoutMs = 2500;   // SSDP 总等待，与安卓一致
static const int kXYUPnPConnectTimeoutMs  = 4000;   // HTTP 连接超时
static const int kXYUPnPReadTimeoutMs     = 6000;   // SOAP 读超时
static const int kXYUPnPGETReadTimeoutMs  = 5000;   // 设备描述 GET 读超时
static const NSUInteger kXYUPnPMaxResponseBytes = 8 * 1024 * 1024;
static const NSUInteger kXYUPnPLogTailBytes = 250000;

#pragma mark - 共享状态与锁

/// 仅用作 @synchronized 的锁对象（类对象全局唯一，不额外引头文件）
@interface XYUPnPLock : NSObject
@end
@implementation XYUPnPLock
@end

static NSString *gXYServiceType = nil;   // 如 urn:schemas-upnp-org:service:WANIPConnection:1
static NSString *gXYControlURL  = nil;   // 已解析成绝对地址的 controlURL
static NSString *gXYLastError   = @"";   // 最近一次 Map 失败原因

/// 写 lastError；nil 视作 @""
static void XYUPnPSetLastError(NSString *err) {
    NSString *value = err.length ? [err copy] : @"";
    @synchronized ([XYUPnPLock class]) {
        gXYLastError = value;
    }
}

/// 抛 Java 风格异常名；Map 外层 catch 会把 e.name 写进 lastError
static void XYUPnPThrow(NSString *name, NSString *reason) __attribute__((noreturn));
static void XYUPnPThrow(NSString *name, NSString *reason) {
    @throw [NSException exceptionWithName:(name.length ? name : @"IOException")
                                   reason:(reason ?: name)
                                 userInfo:nil];
}

#pragma mark - URL / XML 小工具

/// 解析 http URL（不支持 TLS）。成功写 host/port/path 并返回 YES。
static BOOL XYUPnPParseURL(NSString *url, NSString **outHost, int *outPort, NSString **outPath) {
    if (url.length == 0) return NO;
    NSRange schemeSep = [url rangeOfString:@"://"];
    if (schemeSep.location == NSNotFound) return NO;
    NSString *scheme = [[url substringToIndex:schemeSep.location] lowercaseString];
    if (![scheme isEqualToString:@"http"]) return NO;   // 设备描述基本是 http，https 不做

    NSString *rest = [url substringFromIndex:NSMaxRange(schemeSep)];
    NSRange slash = [rest rangeOfString:@"/"];
    NSString *authority = slash.location == NSNotFound ? rest : [rest substringToIndex:slash.location];
    NSString *path = slash.location == NSNotFound ? @"/" : [rest substringFromIndex:slash.location];
    if (path.length == 0) path = @"/";

    // 去掉可能存在的 userinfo（user:pass@host）
    NSRange at = [authority rangeOfString:@"@" options:NSBackwardsSearch];
    if (at.location != NSNotFound) authority = [authority substringFromIndex:NSMaxRange(at)];

    NSString *host = authority;
    int port = 80;
    NSRange colon = [authority rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.location != NSNotFound) {
        host = [authority substringToIndex:colon.location];
        NSString *portStr = [authority substringFromIndex:NSMaxRange(colon)];
        if (portStr.length) port = portStr.intValue;
    }
    // 去掉 IPv6 方括号（当前只走 AF_INET，保留兼容）
    if (host.length >= 2 && [host hasPrefix:@"["] && [host hasSuffix:@"]"]) {
        host = [host substringWithRange:NSMakeRange(1, host.length - 2)];
    }
    if (host.length == 0 || port <= 0 || port > 65535) return NO;

    if (outHost) *outHost = host;
    if (outPort) *outPort = port;
    if (outPath) *outPath = path;
    return YES;
}

/// 把 controlURL 相对路径按 LOCATION 的 scheme/host/port/目录解析成绝对地址（对齐安卓 resolve）
static NSString *XYUPnPResolve(NSString *base, NSString *path) {
    if (path.length == 0) return path;
    if ([path hasPrefix:@"http"]) return path;   // 安卓用区分大小写的 startsWith("http")

    NSString *host = nil;
    NSString *basePath = nil;
    int port = 80;
    if (!XYUPnPParseURL(base, &host, &port, &basePath)) return path;

    NSMutableString *out = [NSMutableString stringWithFormat:@"http://%@", host];
    if (port != 80) [out appendFormat:@":%d", port];
    if ([path hasPrefix:@"/"]) {
        [out appendString:path];
    } else {
        NSRange slash = [basePath rangeOfString:@"/" options:NSBackwardsSearch];
        NSString *dir = slash.location == NSNotFound ? @"/" : [basePath substringToIndex:NSMaxRange(slash)];
        [out appendString:dir];
        [out appendString:path];
    }
    return out;
}

/// 严格十进制整数；非纯数字返回 -1（对应安卓 parseInt 失败后返回 false 的行为）
static NSInteger XYUPnPStrictInt(NSString *text) {
    if (text.length == 0) return -1;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < '0' || c > '9') return -1;
    }
    return text.integerValue;
}

/// 私有地址判定，逐条对齐安卓 isPrivate
static BOOL XYUPnPIsPrivateIPv4(NSString *ip) {
    if (ip.length == 0) return NO;
    if ([ip hasPrefix:@"10."] || [ip hasPrefix:@"192.168."] ||
        [ip hasPrefix:@"127."] || [ip hasPrefix:@"0."]) return YES;

    NSArray<NSString *> *parts = [ip componentsSeparatedByString:@"."];
    if (parts.count < 2) return NO;
    if ([ip hasPrefix:@"100."]) {                 // CGNAT 100.64.0.0/10
        NSInteger second = XYUPnPStrictInt(parts[1]);
        if (second >= 64 && second <= 127) return YES;
    }
    if ([ip hasPrefix:@"172."]) {                 // 172.16.0.0/12
        NSInteger second = XYUPnPStrictInt(parts[1]);
        return (second >= 16 && second <= 31);
    }
    return NO;
}

/// 取正则第一个匹配的第 1 个捕获组
static NSString *XYUPnPFirstGroup(NSString *text, NSString *pattern, NSRegularExpressionOptions options) {
    if (text.length == 0 || pattern.length == 0) return nil;
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:options error:&error];
    if (!regex) return nil;
    NSTextCheckingResult *m = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (!m || m.numberOfRanges < 2) return nil;
    NSRange r = [m rangeAtIndex:1];
    if (r.location == NSNotFound) return nil;
    return [text substringWithRange:r];
}

/// 取第一个 <name>...</name> 的内容并 trim（对齐安卓 tag()）
static NSString *XYUPnPTag(NSString *text, NSString *name) {
    if (text.length == 0 || name.length == 0) return nil;
    NSString *escaped = [NSRegularExpression escapedPatternForString:name];
    NSString *pattern = [NSString stringWithFormat:@"<%@(?:\\s[^>]*)?>([^<]*)</%@>", escaped, escaped];
    NSString *value = XYUPnPFirstGroup(text, pattern, 0);
    if (!value) return nil;
    return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - HTTP（裸 socket，支持连接/读取超时）

/// 建立 TCP 连接；成功返回 fd，失败返回 -1 并写 outErr（Java 风格异常名）
static int XYUPnPConnect(NSString *host, int port, int timeoutMs, NSString **outErr) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    char service[16];
    snprintf(service, sizeof(service), "%d", port);

    struct addrinfo *result = NULL;
    int gai = getaddrinfo(host.UTF8String, service, &hints, &result);
    if (gai != 0 || result == NULL) {
        if (outErr) *outErr = @"UnknownHostException";
        return -1;
    }

    int fd = -1;
    NSString *lastErr = @"ConnectException";
    for (struct addrinfo *ai = result; ai != NULL; ai = ai->ai_next) {
        int s = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (s < 0) {
            lastErr = @"SocketException";
            continue;
        }

        // 非阻塞 connect + select 实现连接超时
        int flags = fcntl(s, F_GETFL, 0);
        fcntl(s, F_SETFL, flags | O_NONBLOCK);
        int rc = connect(s, ai->ai_addr, ai->ai_addrlen);
        if (rc < 0 && errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(s, &wfds);
            struct timeval tv;
            tv.tv_sec = timeoutMs / 1000;
            tv.tv_usec = (timeoutMs % 1000) * 1000;
            rc = select(s + 1, NULL, &wfds, NULL, &tv);
            if (rc == 0) {
                lastErr = @"SocketTimeoutException";
                close(s);
                continue;
            }
            if (rc < 0) {
                lastErr = (errno == EINTR) ? @"SocketTimeoutException" : @"SocketException";
                close(s);
                continue;
            }
            int soErr = 0;
            socklen_t soLen = sizeof(soErr);
            if (getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &soLen) < 0 || soErr != 0) {
                lastErr = (soErr == ETIMEDOUT) ? @"SocketTimeoutException" : @"ConnectException";
                close(s);
                continue;
            }
        } else if (rc < 0) {
            lastErr = (errno == ECONNREFUSED) ? @"ConnectException" : @"SocketException";
            close(s);
            continue;
        }

        fcntl(s, F_SETFL, flags);   // 还原阻塞模式，超时交给 SO_RCVTIMEO / SO_SNDTIMEO
        fd = s;
        break;
    }
    freeaddrinfo(result);

    if (fd < 0 && outErr) *outErr = lastErr;
    return fd;
}

/// chunked 响应体是否已收全（见到 0 长度块）
static BOOL XYUPnPChunkedComplete(NSData *data) {
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger i = 0;
    while (i < len) {
        NSUInteger lineEnd = i;
        while (lineEnd + 1 < len && !(p[lineEnd] == '\r' && p[lineEnd + 1] == '\n')) lineEnd++;
        if (lineEnd + 1 >= len) return NO;      // 块长度行还没收完

        NSUInteger chunkSize = 0;
        BOOL hasDigit = NO;
        for (NSUInteger k = i; k < lineEnd; k++) {
            uint8_t c = p[k];
            int v = -1;
            if (c >= '0' && c <= '9') v = c - '0';
            else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
            else break;                          // ';' 扩展直接忽略
            chunkSize = chunkSize * 16 + (NSUInteger)v;
            hasDigit = YES;
        }
        if (!hasDigit) return NO;

        i = lineEnd + 2;
        if (chunkSize == 0) return YES;          // 结束块
        if (i + chunkSize > len) return NO;
        i += chunkSize;
        if (i + 1 < len && p[i] == '\r' && p[i + 1] == '\n') {
            i += 2;
        } else if (i >= len) {
            return NO;
        }
    }
    return NO;
}

/// 按 chunked 编码解码
static NSData *XYUPnPDechunk(NSData *data) {
    NSMutableData *out = [NSMutableData data];
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSUInteger i = 0;
    while (i < len) {
        NSUInteger lineEnd = i;
        while (lineEnd + 1 < len && !(p[lineEnd] == '\r' && p[lineEnd + 1] == '\n')) lineEnd++;
        if (lineEnd + 1 >= len) break;

        NSUInteger chunkSize = 0;
        BOOL hasDigit = NO;
        for (NSUInteger k = i; k < lineEnd; k++) {
            uint8_t c = p[k];
            int v = -1;
            if (c >= '0' && c <= '9') v = c - '0';
            else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
            else break;
            chunkSize = chunkSize * 16 + (NSUInteger)v;
            hasDigit = YES;
        }
        if (!hasDigit) break;

        i = lineEnd + 2;
        if (chunkSize == 0) break;
        if (i + chunkSize > len) chunkSize = len - i;
        [out appendBytes:(p + i) length:chunkSize];
        i += chunkSize;
        if (i + 1 < len && p[i] == '\r' && p[i + 1] == '\n') i += 2;
    }
    return out;
}

/// 解析响应头；头完整返回 YES，并写 bodyStart/status/contentLength/chunked
static BOOL XYUPnPParseHead(NSData *response, NSUInteger *bodyStart, NSInteger *status,
                            NSInteger *contentLength, BOOL *chunked) {
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    if (response.length < sep.length) return NO;
    NSRange headRange = [response rangeOfData:sep options:0 range:NSMakeRange(0, response.length)];
    if (headRange.location == NSNotFound) return NO;

    NSData *headData = [response subdataWithRange:NSMakeRange(0, headRange.location)];
    NSString *head = [[NSString alloc] initWithData:headData encoding:NSUTF8StringEncoding];
    if (!head) head = [[NSString alloc] initWithData:headData encoding:NSISOLatin1StringEncoding];
    if (!head) return NO;

    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
    NSInteger code = 0;
    if (lines.count > 0) {
        NSArray<NSString *> *statusParts = [lines[0] componentsSeparatedByString:@" "];
        if (statusParts.count >= 2) code = statusParts[1].integerValue;
    }

    NSInteger cl = -1;
    BOOL isChunked = NO;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:NSMaxRange(colon)]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([name isEqualToString:@"content-length"]) {
            cl = value.integerValue;
        } else if ([name isEqualToString:@"transfer-encoding"] &&
                   [value.lowercaseString containsString:@"chunked"]) {
            isChunked = YES;
        }
    }

    if (bodyStart) *bodyStart = NSMaxRange(headRange);
    if (status) *status = code;
    if (contentLength) *contentLength = cl;
    if (chunked) *chunked = isChunked;
    return YES;
}

/// 发一次 HTTP 请求并读完整响应体；失败抛异常（名字即 lastError 取值）
static NSString *XYUPnPHTTPRequest(NSString *url, NSString *method, NSArray<NSString *> *extraHeaders,
                                   NSString *body, int connectTimeoutMs, int readTimeoutMs) {
    NSString *host = nil;
    NSString *path = nil;
    int port = 80;
    if (!XYUPnPParseURL(url, &host, &port, &path)) {
        XYUPnPThrow(@"MalformedURLException", url);
    }

    NSString *connErr = nil;
    int fd = XYUPnPConnect(host, port, connectTimeoutMs, &connErr);
    if (fd < 0) {
        XYUPnPThrow(connErr ?: @"ConnectException", url);
    }

    struct timeval tv;
    tv.tv_sec = readTimeoutMs / 1000;
    tv.tv_usec = (readTimeoutMs % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));   // 对端提前关闭时不要 SIGPIPE
#endif

    // 组装请求
    NSMutableString *head = [NSMutableString string];
    [head appendFormat:@"%@ %@ HTTP/1.1\r\n", method, path];
    NSString *hostHeader = [host containsString:@":"] ? [NSString stringWithFormat:@"[%@]", host] : host;
    if (port == 80) {
        [head appendFormat:@"Host: %@\r\n", hostHeader];
    } else {
        [head appendFormat:@"Host: %@:%d\r\n", hostHeader, port];
    }
    [head appendString:@"Connection: close\r\n"];
    [head appendString:@"Accept: */*\r\n"];
    [head appendString:@"User-Agent: XYCL-UPnP/1.0\r\n"];
    for (NSString *header in extraHeaders) [head appendFormat:@"%@\r\n", header];

    NSData *bodyData = body ? [body dataUsingEncoding:NSUTF8StringEncoding] : nil;
    // POST 一律带 Content-Length（空 body 也要 0），与 HttpURLConnection 行为一致
    if ([method isEqualToString:@"POST"]) {
        [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)bodyData.length];
    }
    [head appendString:@"\r\n"];

    NSMutableData *requestData = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (bodyData.length) [requestData appendData:bodyData];

    // 发送（SO_SNDTIMEO 兜底）
    const uint8_t *sendBytes = (const uint8_t *)requestData.bytes;
    NSUInteger total = requestData.length;
    NSUInteger sent = 0;
    while (sent < total) {
        ssize_t n = send(fd, sendBytes + sent, total - sent, 0);
        if (n > 0) {
            sent += (NSUInteger)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        BOOL timeout = (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK));
        close(fd);
        XYUPnPThrow(timeout ? @"SocketTimeoutException" : @"SocketException", url);
    }

    // 接收：见到完整响应就提前停，避免等 keep-alive 超时
    NSMutableData *response = [NSMutableData data];
    uint8_t buffer[16384];
    BOOL headerReady = NO;
    BOOL timedOut = NO;
    BOOL chunked = NO;
    NSUInteger bodyStart = 0;
    NSInteger status = 0;
    NSInteger contentLength = -1;

    while (response.length < kXYUPnPMaxResponseBytes) {
        if (!headerReady) {
            headerReady = XYUPnPParseHead(response, &bodyStart, &status, &contentLength, &chunked);
        }
        if (headerReady) {
            NSUInteger bodyLength = response.length > bodyStart ? response.length - bodyStart : 0;
            if (chunked) {
                NSData *tail = [response subdataWithRange:NSMakeRange(bodyStart, bodyLength)];
                if (XYUPnPChunkedComplete(tail)) break;
            } else if (contentLength >= 0 && (NSInteger)bodyLength >= contentLength) {
                break;
            }
        }

        ssize_t n = recv(fd, buffer, sizeof(buffer), 0);
        if (n > 0) {
            [response appendBytes:buffer length:(NSUInteger)n];
            continue;
        }
        if (n == 0) break;                       // 对端关闭
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            timedOut = YES;
            break;
        }
        break;                                   // 其它错误：先把已收到的解析掉
    }
    close(fd);

    if (response.length == 0) {
        XYUPnPThrow(timedOut ? @"SocketTimeoutException" : @"IOException", url);
    }
    if (!headerReady) {
        XYUPnPThrow(@"IOException", url);
    }
    if (status < 100) {
        XYUPnPThrow(@"IOException", url);
    }
    // 读超时且响应体不完整：按安卓 SocketTimeoutException 处理
    if (timedOut) {
        NSUInteger got = response.length > bodyStart ? response.length - bodyStart : 0;
        BOOL complete = NO;
        if (chunked) {
            NSData *tail = [response subdataWithRange:NSMakeRange(bodyStart, got)];
            complete = XYUPnPChunkedComplete(tail);
        } else if (contentLength >= 0) {
            complete = ((NSInteger)got >= contentLength);
        }
        if (!complete) XYUPnPThrow(@"SocketTimeoutException", url);
    }

    NSUInteger bodyOffset = bodyStart <= response.length ? bodyStart : response.length;
    NSData *responseBody = [response subdataWithRange:NSMakeRange(bodyOffset, response.length - bodyOffset)];
    if (chunked) {
        responseBody = XYUPnPDechunk(responseBody);
    } else if (contentLength >= 0 && (NSInteger)responseBody.length > contentLength) {
        responseBody = [responseBody subdataWithRange:NSMakeRange(0, (NSUInteger)contentLength)];
    }

    NSString *text = [[NSString alloc] initWithData:responseBody encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:responseBody encoding:NSISOLatin1StringEncoding];
    return text ?: @"";
}

/// GET 设备描述（连接 4s / 读 5s）
static NSString *XYUPnPHTTPGet(NSString *url) {
    return XYUPnPHTTPRequest(url, @"GET", nil, nil, kXYUPnPConnectTimeoutMs, kXYUPnPGETReadTimeoutMs);
}

/// SOAP 调用（连接 4s / 读 6s）；HTTP >= 400 时同样返回 body（SOAP Fault 也读）
static NSString *XYUPnPSOAP(NSString *controlURL, NSString *serviceType, NSString *action, NSString *body) {
    NSString *envelope = [NSString stringWithFormat:
        @"<?xml version=\"1.0\"?>"
         "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
         "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body>"
         "<u:%@ xmlns:u=\"%@\">%@</u:%@>"
         "</s:Body></s:Envelope>",
        action, serviceType, body ?: @"", action];

    NSArray<NSString *> *headers = @[
        @"Content-Type: text/xml; charset=\"utf-8\"",
        [NSString stringWithFormat:@"SOAPAction: \"%@#%@\"", serviceType, action],
    ];
    return XYUPnPHTTPRequest(controlURL, @"POST", headers, envelope,
                             kXYUPnPConnectTimeoutMs, kXYUPnPReadTimeoutMs);
}

#pragma mark - SSDP 发现

/// 组播 M-SEARCH，返回 LOCATION；任何失败返回 nil（对应 no_router）
static NSString *XYUPnPDiscover(void) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return nil;

    int ttl = 2;
    if (setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl)) < 0) {
        // 模拟器/部分设备禁止组播：容忍，继续尝试；发送失败会在下面当 no_router
    }

    struct sockaddr_in localAddr;
    memset(&localAddr, 0, sizeof(localAddr));
    localAddr.sin_family = AF_INET;
    localAddr.sin_addr.s_addr = htonl(INADDR_ANY);
    localAddr.sin_port = 0;
    if (bind(fd, (struct sockaddr *)&localAddr, sizeof(localAddr)) < 0) {
        close(fd);
        return nil;
    }

    static const char *kSearch =
        "M-SEARCH * HTTP/1.1\r\n"
        "HOST: 239.255.255.250:1900\r\n"
        "MAN: \"ssdp:discover\"\r\n"
        "MX: 2\r\n"
        "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n"
        "\r\n";

    struct sockaddr_in dest;
    memset(&dest, 0, sizeof(dest));
    dest.sin_family = AF_INET;
    dest.sin_port = htons(1900);
    if (inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr) != 1) {
        close(fd);
        return nil;
    }

    ssize_t sent = sendto(fd, kSearch, strlen(kSearch), 0, (struct sockaddr *)&dest, sizeof(dest));
    if (sent < 0) {          // EACCES 等一律当作找不到路由器
        close(fd);
        return nil;
    }

    NSString *location = nil;
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + kXYUPnPDiscoverTimeoutMs / 1000.0;
    while (location == nil) {
        NSTimeInterval left = deadline - [NSDate timeIntervalSinceReferenceDate];
        if (left <= 0) break;

        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        long sec = (long)left;
        long usec = (long)((left - (NSTimeInterval)sec) * 1000000.0);
        struct timeval tv;
        tv.tv_sec = (time_t)sec;
        tv.tv_usec = (suseconds_t)usec;
        int rc = select(fd + 1, &rfds, NULL, NULL, &tv);
        if (rc <= 0) {
            if (rc < 0 && errno == EINTR) continue;
            break;
        }

        uint8_t buffer[4096];
        ssize_t n = recvfrom(fd, buffer, sizeof(buffer) - 1, 0, NULL, NULL);
        if (n <= 0) continue;
        buffer[n] = 0;

        NSString *text = [[NSString alloc] initWithBytes:buffer length:(NSUInteger)n encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithBytes:buffer length:(NSUInteger)n encoding:NSISOLatin1StringEncoding];
        if (!text) continue;

        location = XYUPnPFirstGroup(text, @"(?i)LOCATION:\\s*(\\S+)", 0);
        if (location) {
            location = [location stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
        if (location.length == 0) location = nil;
    }

    close(fd);
    return location;
}

#pragma mark - 设备描述解析

/// 找 <service> 里含 WANIPConnection/WANPPPConnection 的块，返回 @[serviceType, controlURL]
static NSArray<NSString *> *XYUPnPFindService(NSString *xml, NSString *location) {
    if (xml.length == 0) return nil;

    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"<service>(.*?)</service>"
                             options:NSRegularExpressionDotMatchesLineSeparators
                               error:&error];
    if (!regex) return nil;

    NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:xml options:0 range:NSMakeRange(0, xml.length)];
    for (NSTextCheckingResult *m in matches) {
        NSString *block = [xml substringWithRange:[m rangeAtIndex:1]];
        if ([block rangeOfString:@"WANIPConnection"].location == NSNotFound &&
            [block rangeOfString:@"WANPPPConnection"].location == NSNotFound) continue;

        NSString *serviceType = XYUPnPTag(block, @"serviceType");
        NSString *controlURL = XYUPnPTag(block, @"controlURL");
        if (serviceType == nil || controlURL == nil) continue;

        return @[ serviceType, XYUPnPResolve(location, controlURL) ];
    }
    return nil;
}

#pragma mark - 日志端口读取

/// 读文件末尾 maxBytes 字节；失败返回 nil。outTruncated 表示是否真的从中间开始读
static NSData *XYUPnPReadFileTail(NSString *path, NSUInteger maxBytes, BOOL *outTruncated) {
    if (outTruncated) *outTruncated = NO;
    @try {
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!handle) return nil;
        unsigned long long size = [handle seekToEndOfFile];
        unsigned long long start = size > maxBytes ? size - maxBytes : 0;
        if (outTruncated) *outTruncated = (start > 0);
        [handle seekToFileOffset:start];
        NSData *data = [handle readDataToEndOfFile];
        [handle closeFile];
        return data;
    } @catch (NSException *e) {
        return nil;
    }
}

/// 去掉第一个换行之前的内容（只读末尾时首行可能被截断）
static NSData *XYUPnPDropPartialFirstLine(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    for (NSUInteger i = 0; i < length; i++) {
        if (bytes[i] == '\n') {
            return [data subdataWithRange:NSMakeRange(i + 1, length - i - 1)];
        }
    }
    return [NSData data];
}

/// 解码日志文本（UTF-8，失败退化 Latin-1）
static NSString *XYUPnPDecodeLogText(NSData *data, BOOL truncated) {
    if (data.length == 0) return nil;
    NSData *payload = truncated ? XYUPnPDropPartialFirstLine(data) : data;
    if (payload.length == 0) return nil;
    NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
    if (!text) text = [[NSString alloc] initWithData:payload encoding:NSISOLatin1StringEncoding];
    return text;
}

/// 正则取最后一个匹配的端口号；没有返回 0
static NSInteger XYUPnPLastPortMatch(NSString *text, NSString *pattern) {
    if (text.length == 0) return 0;
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:&error];
    if (!regex) return 0;
    NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    if (matches.count == 0) return 0;
    NSTextCheckingResult *last = matches.lastObject;
    if (last.numberOfRanges < 2) return 0;
    NSRange r = [last rangeAtIndex:1];
    if (r.location == NSNotFound) return 0;
    return [text substringWithRange:r].integerValue;
}

NSInteger XYFindLanPortFromLog(NSString *gameDir) {
    if (gameDir.length == 0) return 0;

    NSString *logPath = [gameDir stringByAppendingPathComponent:@"logs/latest.log"];
    BOOL truncated = NO;
    NSData *tail = XYUPnPReadFileTail(logPath, kXYUPnPLogTailBytes, &truncated);
    if (tail.length == 0) return 0;

    // 只有真的截断了才需要丢掉可能残缺的首行
    NSString *text = XYUPnPDecodeLogText(tail, truncated);
    if (text.length == 0) return 0;

    NSInteger port = XYUPnPLastPortMatch(text, @"Started serving on (\\d{2,5})");
    if (port == 0) port = XYUPnPLastPortMatch(text, @"Local game hosted on port (\\d{2,5})");
    return port;
}

#pragma mark - 对外接口

NSString *XYUPnPMap(NSInteger port, NSString *localIP) {
    XYUPnPSetLastError(@"");
    @try {
        NSString *serviceType = nil;
        NSString *controlURL = nil;
        @synchronized ([XYUPnPLock class]) {
            serviceType = gXYServiceType;
            controlURL = gXYControlURL;
        }

        if (controlURL == nil) {
            // 1. SSDP 发现
            NSString *location = XYUPnPDiscover();
            if (location == nil) {
                XYUPnPSetLastError(@"no_router");
                return nil;
            }
            // 2. 拉设备描述，找 WAN 服务（失败会抛异常，交给外层 catch）
            NSString *xml = XYUPnPHTTPGet(location);
            NSArray<NSString *> *service = XYUPnPFindService(xml, location);
            if (service == nil) {
                XYUPnPSetLastError(@"no_upnp_service");
                return nil;
            }
            serviceType = service[0];
            controlURL = service[1];
            @synchronized ([XYUPnPLock class]) {
                gXYServiceType = serviceType;
                gXYControlURL = controlURL;
            }
        }
        if (serviceType.length == 0) serviceType = @"";

        // 3. 外部 IP（失败忽略，与安卓一致）
        NSString *externalIP = nil;
        @try {
            NSString *response = XYUPnPSOAP(controlURL, serviceType, @"GetExternalIPAddress", @"");
            externalIP = XYUPnPTag(response, @"NewExternalIPAddress");
        } @catch (NSException *e) {
            externalIP = nil;
        }

        // 4. 添加映射（顺序与安卓完全一致：先加映射再判断外部 IP）
        NSString *body = [NSString stringWithFormat:
            @"<NewRemoteHost></NewRemoteHost>"
             "<NewExternalPort>%ld</NewExternalPort>"
             "<NewProtocol>TCP</NewProtocol>"
             "<NewInternalPort>%ld</NewInternalPort>"
             "<NewInternalClient>%@</NewInternalClient>"
             "<NewEnabled>1</NewEnabled>"
             "<NewPortMappingDescription>XYCL_Room</NewPortMappingDescription>"
             "<NewLeaseDuration>0</NewLeaseDuration>",
            (long)port, (long)port, localIP ?: @""];
        XYUPnPSOAP(controlURL, serviceType, @"AddPortMapping", body);

        // 5. 判定公网可达性
        if (externalIP.length == 0) {
            XYUPnPSetLastError(@"no_public_ip");
            return nil;
        }
        if (XYUPnPIsPrivateIPv4(externalIP)) {
            XYUPnPSetLastError(@"cg_nat");
            return nil;
        }
        // 6. 公网端口就是本地端口，不做改写
        return [NSString stringWithFormat:@"%@:%ld", externalIP, (long)port];
    } @catch (NSException *e) {
        XYUPnPSetLastError(e.name.length ? e.name : @"IOException");
        return nil;
    }
}

void XYUPnPUnmap(NSInteger port) {
    NSString *serviceType = nil;
    NSString *controlURL = nil;
    @synchronized ([XYUPnPLock class]) {
        serviceType = gXYServiceType;
        controlURL = gXYControlURL;
    }
    if (controlURL == nil) return;   // 没映射过（或已 Reset），安全返回

    @try {
        NSString *body = [NSString stringWithFormat:
            @"<NewRemoteHost></NewRemoteHost>"
             "<NewExternalPort>%ld</NewExternalPort>"
             "<NewProtocol>TCP</NewProtocol>",
            (long)port];
        XYUPnPSOAP(controlURL, serviceType ?: @"", @"DeletePortMapping", body);
    } @catch (NSException *e) {
        // 失败静默
    }
}

NSString *XYUPnPLastError(void) {
    @synchronized ([XYUPnPLock class]) {
        return gXYLastError ?: @"";
    }
}

void XYUPnPReset(void) {
    @synchronized ([XYUPnPLock class]) {
        gXYServiceType = nil;
        gXYControlURL = nil;
    }
}

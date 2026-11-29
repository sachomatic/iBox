#import "IBAirPlayServer.h"
#import "IBAirPlayIdentity.h"
#import "IBAirPlayVideo.h"
#import "IBAirPlayPhoto.h"
#import "IBHTTP.h"
#import "IBCore.h"
#import "IBTV.h"
#include "ibnet.h"
#include "fp_replies.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static const int kAirPlayPort = 7000;
static const NSUInteger kMaxConnections = 24;  // ~3 per sender session; old idle ones get dropped
static const NSUInteger kLogSize = 400;
static const NSUInteger kMaxSessions = 32;
// Bodies are read whole before routing, on a 512 MB phone: only a photo is big (a
// 48 MP JPEG is ~15-25 MB); /play, /action (FCUP playlists) and pairing are KBs.
static const size_t kMaxPhotoBody = 32 * 1024 * 1024;
static const size_t kMaxBody = 2 * 1024 * 1024;
static const size_t kBodyBudget = 64 * 1024 * 1024;  // all connections together
// Polled requests (every 1-2 s while a video plays) would push the pairing, /play and
// FCUP entries out of the ring within minutes: after a few they are only counted.
static const NSUInteger kPollsLogged = 3;

static NSString *Hex(const void *bytes, size_t len) {
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 2];
    for (size_t i = 0; i < len; i++) [s appendFormat:@"%02x", ((const uint8_t *)bytes)[i]];
    return s;
}

static NSString *Server(void) {
    return [@"AirTunes/" stringByAppendingString:[IBAirPlayIdentity sourceVersion]];
}

static BOOL Enabled(NSString *key) {
    return ![[IBSettings get:key] isEqualToString:@"0"];
}

/* ================= request / response ================= */

@implementation IBAirPlayRequest
- (BOOL)isRTSP { return [self.protocol hasPrefix:@"RTSP/"]; }
- (NSString *)header:(NSString *)name { return self.headers[[name lowercaseString]]; }
- (id)plistBody {
    if (self.body.length < 8) return nil;
    const char *p = self.body.bytes;
    if (memcmp(p, "bplist", 6) != 0 && memcmp(p, "<?xml", 5) != 0 && memcmp(p, "<plist", 6) != 0) return nil;
    return [NSPropertyListSerialization propertyListWithData:self.body options:NSPropertyListImmutable format:NULL error:NULL];
}
@end

@implementation IBAirPlayResponse
+ (instancetype)status:(NSInteger)status {
    IBAirPlayResponse *r = [self new];
    r.status = status;
    r.headers = [NSMutableDictionary dictionary];
    return r;
}
+ (instancetype)data:(NSData *)body type:(NSString *)type {
    IBAirPlayResponse *r = [self status:200];
    r.body = body;
    if (type) r.headers[@"Content-Type"] = type;
    return r;
}
+ (instancetype)binaryPlist:(id)plist {
    NSData *d = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    return [self data:d type:@"application/x-apple-binary-plist"];
}
+ (instancetype)xmlPlist:(id)plist {
    NSData *d = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
    return [self data:d type:@"text/x-apple-plist+xml"];
}
@end

/* ================= sessions ================= */

@interface IBAirPlaySession ()
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic) NSTimeInterval created;
@end

@implementation IBAirPlaySession {
    NSMutableDictionary *_state;
}
- (NSMutableDictionary *)state {
    @synchronized (self) {
        if (!_state) _state = [NSMutableDictionary dictionary];
        return _state;
    }
}
- (NSDictionary *)debugInfo {
    return @{@"id": self.sessionID ?: @"", @"created": @(round(self.created)), @"lastSeen": @(round(self.lastSeen)),
             @"userAgent": self.userAgent ?: @"", @"deviceID": self.deviceID ?: @"", @"name": self.clientName ?: @""};
}
@end

/* ================= connections ================= */

@class IBAirPlayConnection;
static int StartTiming(IBAirPlayConnection *c, unsigned short remotePort);

typedef struct {
    ib_conn *conn;
    char buf[16384];
    size_t pos, len;
} APReader;

@interface IBAirPlayConnection ()
@property (nonatomic) NSInteger socketId;
@property (nonatomic, copy) NSString *peer;
@property (nonatomic, copy) NSString *peerHost;
@property (nonatomic, strong) NSData *peerAddress;  // struct sockaddr_storage, for the NTP timing requests
@property (nonatomic) NSUInteger requestCount;
@property (nonatomic) NSTimeInterval opened;
@property (atomic) NSTimeInterval lastActivity;  // set by the event channel's thread too
@property (nonatomic) int fd;
@property (nonatomic) APReader *reader;
@property (nonatomic, strong) NSLock *writeLock;
@property (atomic) BOOL takenOver;
@property (atomic) BOOL evicted;  // picked for eviction already: not picked twice in a burst
@end

@implementation IBAirPlayConnection {
    ib_ap_pair _pairing;
}
- (ib_ap_pair *)pairing { return &_pairing; }

- (BOOL)writeData:(NSData *)data {
    [self.writeLock lock];
    BOOL ok = self.reader && ib_write_all(self.reader->conn, data.bytes, data.length) == 0;
    [self.writeLock unlock];
    return ok;
}

- (void)touch {
    self.lastActivity = CFAbsoluteTimeGetCurrent();
}

- (void)setReadTimeout:(int)seconds {
    struct timeval tv = { seconds, 0 };
    @synchronized (self) {
        if (self.fd >= 0) setsockopt(self.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    }
}

static long ReaderFill(APReader *r) {
    if (r->pos > 0 && r->pos == r->len) r->pos = r->len = 0;
    if (r->len == sizeof r->buf) {
        if (r->pos == 0) return -1;  // a line longer than the buffer
        memmove(r->buf, r->buf + r->pos, r->len - r->pos);
        r->len -= r->pos;
        r->pos = 0;
    }
    long n = ib_read(r->conn, r->buf + r->len, sizeof r->buf - r->len);
    if (n > 0) r->len += (size_t)n;
    return n;
}

- (long)readBytes:(void *)buf length:(size_t)length {
    APReader *r = self.reader;
    if (!r) return -1;
    if (r->pos < r->len) {
        size_t n = MIN(length, r->len - r->pos);
        memcpy(buf, r->buf + r->pos, n);
        r->pos += n;
        return (long)n;
    }
    return ib_read(r->conn, buf, length);
}

// One header or request line without its CRLF; nil on EOF / error.
static NSString *ReadLine(APReader *r, BOOL *eof) {
    for (;;) {
        char *nl = r->len > r->pos ? memchr(r->buf + r->pos, '\n', r->len - r->pos) : NULL;
        if (nl) {
            size_t n = (size_t)(nl - (r->buf + r->pos));
            size_t end = n;
            if (end > 0 && r->buf[r->pos + end - 1] == '\r') end--;
            NSString *line = [[NSString alloc] initWithBytes:r->buf + r->pos length:end encoding:NSUTF8StringEncoding]
                          ?: [[NSString alloc] initWithBytes:r->buf + r->pos length:end encoding:NSISOLatin1StringEncoding];
            r->pos += n + 1;
            return line;
        }
        long got = ReaderFill(r);
        if (got <= 0) {
            if (eof) *eof = YES;
            return nil;
        }
    }
}

- (int)waitReadable:(int)timeoutMs {
    APReader *r = self.reader;
    if (!r) return -1;
    if (r->pos < r->len) return 1;
    int fd;
    @synchronized (self) { fd = self.fd; }
    if (fd < 0) return -1;
    struct pollfd pfd = { fd, POLLIN, 0 };
    int n;
    do { n = poll(&pfd, 1, timeoutMs); } while (n < 0 && errno == EINTR);
    if (n < 0) return -1;
    return n > 0 ? 1 : 0;  // POLLHUP / POLLERR too: the next read reports it
}

- (NSInteger)readResponseHeaders:(NSDictionary **)headersOut body:(NSData **)bodyOut {
    APReader *r = self.reader;
    if (!r) return -1;
    NSString *line;
    do { line = ReadLine(r, NULL); } while (line && line.length == 0);
    NSArray *parts = [line componentsSeparatedByString:@" "];
    if (parts.count < 2 || !([parts[0] hasPrefix:@"HTTP/"] || [parts[0] hasPrefix:@"RTSP/"])) return -1;
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (int n = 0;; n++) {
        NSString *h = ReadLine(r, NULL);
        if (!h || n > 200) return -1;
        if (h.length == 0) break;
        NSRange colon = [h rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        headers[[[h substringToIndex:colon.location] lowercaseString]] =
            [[h substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }
    long long length = [headers[@"content-length"] longLongValue];
    if (length < 0 || length > 1024 * 1024) return -1;
    NSMutableData *body = [NSMutableData dataWithLength:(NSUInteger)length];
    size_t got = 0;
    while (got < (size_t)length) {
        long n = [self readBytes:(char *)body.mutableBytes + got length:(size_t)length - got];
        if (n <= 0) return -1;
        got += (size_t)n;
    }
    if (headersOut) *headersOut = headers;
    if (bodyOut) *bodyOut = body;
    return [parts[1] integerValue];
}

- (void)close {
    // Only shutdown(): the connection's own thread closes the descriptor, after
    // clearing `fd` under the same lock, so this never hits a reused number.
    @synchronized (self) {
        if (self.fd >= 0) shutdown(self.fd, SHUT_RDWR);
    }
}
@end

/* ================= server ================= */

@interface IBAirPlayServer () <NSNetServiceDelegate>
@property (nonatomic, strong) NSMutableArray *routes;
@property (nonatomic, strong) NSMutableDictionary *sessionTable;
@property (nonatomic, strong) NSMutableArray *connections;
@property (nonatomic, strong) NSMutableArray *log;
@property (nonatomic) NSUInteger logSeq;
@property (nonatomic) NSInteger nextSocketId;
@property (nonatomic) int listenFd;
@property (nonatomic) BOOL running;
@property (nonatomic) BOOL acceptThreadAlive;
@property (nonatomic, strong) NSNetService *airplayService;
@property (nonatomic, strong) NSNetService *raopService;
@property (nonatomic, strong) NSMutableDictionary *lastToast;  // peer host -> time
@property (nonatomic, strong) NSMutableDictionary *polls;      // "GET /playback-info" -> {count, first, last} (under log)
@property (nonatomic) size_t bodyBytes;                         // request bodies being read now (under connections)
@end

@implementation IBAirPlayServer

+ (instancetype)shared {
    static IBAirPlayServer *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [IBAirPlayServer new];
        shared.routes = [NSMutableArray array];
        shared.sessionTable = [NSMutableDictionary dictionary];
        shared.connections = [NSMutableArray array];
        shared.log = [NSMutableArray array];
        shared.lastToast = [NSMutableDictionary dictionary];
        shared.polls = [NSMutableDictionary dictionary];
        shared.listenFd = -1;
        [shared installBaseRoutes];
        [IBAirPlayVideo installRoutes:shared];  // /reverse, /play, /rate, /scrub, /playback-info...
        [IBAirPlayPhoto installRoutes:shared];  // PUT /photo, /slideshow-features
    });
    return shared;
}

- (void)route:(NSString *)method path:(NSString *)path handler:(IBAirPlayHandler)handler {
    @synchronized (self.routes) { [self.routes addObject:@[method, path, [handler copy]]]; }
}

- (IBAirPlayHandler)handlerFor:(IBAirPlayRequest *)req {
    NSArray *routes;
    @synchronized (self.routes) { routes = [self.routes copy]; }
    for (NSArray *r in routes) {
        if (![r[0] isEqualToString:@"*"] && ![r[0] isEqualToString:req.method]) continue;
        NSString *p = r[1];
        if ([p isEqualToString:@"*"]) return r[2];
        if ([p hasSuffix:@"*"] ? [req.path hasPrefix:[p substringToIndex:p.length - 1]] : [req.path isEqualToString:p]) return r[2];
    }
    return nil;
}

/* ---------- sessions ---------- */

- (IBAirPlaySession *)sessionForID:(NSString *)sid create:(BOOL)create {
    if (!sid.length) return nil;
    @synchronized (self.sessionTable) {
        IBAirPlaySession *s = self.sessionTable[sid];
        if (!s && create) {
            NSTimeInterval now = CFAbsoluteTimeGetCurrent();
            for (NSString *k in [self.sessionTable allKeys]) {
                if (now - [self.sessionTable[k] lastSeen] > 6 * 3600) [self.sessionTable removeObjectForKey:k];
            }
            // Any LAN client can make up session ids: bounded, dropping the least recently
            // seen one that has no event channel (that one belongs to a playing sender).
            while (self.sessionTable.count >= kMaxSessions) {
                NSString *victim = nil;
                NSTimeInterval oldest = 0;
                for (NSString *k in self.sessionTable) {
                    IBAirPlaySession *x = self.sessionTable[k];
                    BOOL busy;
                    @synchronized (x) { busy = x.state[@"events"] != nil; }
                    if (busy) continue;
                    if (!victim || x.lastSeen < oldest) { victim = k; oldest = x.lastSeen; }
                }
                if (!victim) break;
                [self.sessionTable removeObjectForKey:victim];
            }
            s = [IBAirPlaySession new];
            s.sessionID = sid;
            s.created = s.lastSeen = now;
            self.sessionTable[sid] = s;
        }
        return s;
    }
}

- (NSArray *)sessions {
    @synchronized (self.sessionTable) { return [self.sessionTable allValues]; }
}

/* ---------- request log ---------- */

// JSON-safe copy of a decoded plist for the debug log (data becomes hex).
static id JSONSafe(id v, int depth) {
    if (depth > 8) return @"…";
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        for (id k in v) d[[k description]] = JSONSafe(v[k], depth + 1);
        return d;
    }
    if ([v isKindOfClass:[NSArray class]]) {
        NSMutableArray *a = [NSMutableArray array];
        for (id x in v) [a addObject:JSONSafe(x, depth + 1)];
        return a;
    }
    if ([v isKindOfClass:[NSData class]]) {
        NSData *d = v;
        return [NSString stringWithFormat:@"<data %lu: %@%@>", (unsigned long)d.length, Hex(d.bytes, MIN(d.length, 64u)), d.length > 64 ? @"…" : @""];
    }
    if ([v isKindOfClass:[NSNumber class]]) {
        // NSJSONSerialization throws on NaN / infinity: one such value in a sender's body
        // would break the whole trace page.
        double d = [v doubleValue];
        return isfinite(d) ? v : [v description];
    }
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSDate class]]) return [v description];
    return [v description] ?: @"";
}

static void DescribeBody(NSMutableDictionary *e, NSString *prefix, NSData *body, NSString *type) {
    e[[prefix stringByAppendingString:@"Length"]] = @(body.length);
    if (!body.length) return;
    const char *p = body.bytes;
    BOOL plist = body.length >= 6 && (memcmp(p, "bplist", 6) == 0 || memcmp(p, "<?xml", 5) == 0 || memcmp(p, "<plist", 6) == 0);
    if (plist) {
        id obj = [NSPropertyListSerialization propertyListWithData:body options:NSPropertyListImmutable format:NULL error:NULL];
        if (obj) {
            e[[prefix stringByAppendingString:@"Plist"]] = JSONSafe(obj, 0);
            return;
        }
    }
    NSData *head = [body subdataWithRange:NSMakeRange(0, MIN(body.length, 512u))];
    if ([type hasPrefix:@"text/"] || [type rangeOfString:@"parameters"].location != NSNotFound) {
        NSString *t = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
        if (t) {
            e[[prefix stringByAppendingString:@"Text"]] = t;
            return;
        }
    }
    e[[prefix stringByAppendingString:@"Hex"]] = Hex(head.bytes, head.length);
}

- (void)addLog:(NSMutableDictionary *)entry {
    @synchronized (self.log) {
        entry[@"seq"] = @(++self.logSeq);
        [self.log addObject:entry];
        if (self.log.count > kLogSize) [self.log removeObjectsInRange:NSMakeRange(0, self.log.count - kLogSize)];
    }
}

// Requests a playing sender repeats every second or two.
static NSString *PollKey(IBAirPlayRequest *req) {
    NSString *key = [NSString stringWithFormat:@"%@ %@", req.method, req.path];
    if ([key isEqualToString:@"GET /playback-info"] || [key isEqualToString:@"GET /scrub"] ||
        [key isEqualToString:@"POST /feedback"] || [req.method isEqualToString:@"GET_PARAMETER"]) return key;
    return nil;
}

// YES when the entry should still go into the ring: the first few after each /play,
// then only counted (with the last one kept) in "polls".
- (BOOL)countPoll:(NSString *)key entry:(NSDictionary *)e {
    @synchronized (self.log) {
        NSMutableDictionary *p = self.polls[key];
        if (!p) self.polls[key] = p = [@{@"count": @0, @"window": @0, @"first": e[@"t"] ?: @0} mutableCopy];
        p[@"count"] = @([p[@"count"] unsignedIntegerValue] + 1);
        p[@"window"] = @([p[@"window"] unsignedIntegerValue] + 1);
        p[@"last"] = e[@"t"] ?: @0;
        p[@"lastEntry"] = [e copy];
        return [p[@"window"] unsignedIntegerValue] <= kPollsLogged;
    }
}

- (void)resetPollWindow {
    @synchronized (self.log) {
        for (NSMutableDictionary *p in [self.polls allValues]) p[@"window"] = @0;
    }
}

- (void)releaseBody:(size_t)bytes {
    if (!bytes) return;
    @synchronized (self.connections) { self.bodyBytes -= MIN(bytes, self.bodyBytes); }
}

- (void)logEvent:(NSString *)event connection:(IBAirPlayConnection *)c extra:(NSDictionary *)extra {
    NSMutableDictionary *e = [@{@"t": @(round(CFAbsoluteTimeGetCurrent() * 1000) / 1000), @"event": event,
                                @"sock": @(c.socketId), @"peer": c.peer ?: @""} mutableCopy];
    if (extra) [e addEntriesFromDictionary:extra];
    [self addLog:e];
}

/* ---------- connection loop ---------- */

static NSString *StatusText(NSInteger s) {
    switch (s) {
        case 101: return @"Switching Protocols";
        case 200: return @"OK";
        case 204: return @"No Content";
        case 400: return @"Bad Request";
        case 403: return @"Forbidden";
        case 404: return @"Not Found";
        case 412: return @"Precondition Failed";
        case 413: return @"Request Entity Too Large";
        case 421: return @"Misdirected Request";
        case 451: return @"Parameter Not Understood";
        case 453: return @"Not Enough Bandwidth";
        case 470: return @"Connection Authorization Required";
        case 500: return @"Internal Server Error";
        case 501: return @"Not Implemented";
        case 503: return @"Service Unavailable";
        default: return @"Unknown";
    }
}

static NSDictionary *ParseQuery(NSString *q) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *pair in [q componentsSeparatedByString:@"&"]) {
        if (!pair.length) continue;
        NSRange eq = [pair rangeOfString:@"="];
        NSString *k = eq.location == NSNotFound ? pair : [pair substringToIndex:eq.location];
        NSString *v = eq.location == NSNotFound ? @"" : [pair substringFromIndex:eq.location + 1];
        k = [k stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: k;
        v = [v stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
        d[k] = v;
    }
    return d;
}

static NSString *PeerString(const struct sockaddr_storage *ss, NSString **hostOut) {
    char host[INET6_ADDRSTRLEN] = "?";
    int port = 0;
    if (ss->ss_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)ss;
        inet_ntop(AF_INET, &a->sin_addr, host, sizeof host);
        port = ntohs(a->sin_port);
    } else if (ss->ss_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)ss;
        if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) inet_ntop(AF_INET, &a->sin6_addr.s6_addr[12], host, sizeof host);
        else inet_ntop(AF_INET6, &a->sin6_addr, host, sizeof host);
        port = ntohs(a->sin6_port);
    }
    NSString *h = [NSString stringWithUTF8String:host];
    if (hostOut) *hostOut = h;
    return [h rangeOfString:@":"].location != NSNotFound ? [NSString stringWithFormat:@"[%@]:%d", h, port]
                                                         : [NSString stringWithFormat:@"%@:%d", h, port];
}

- (void)serveConnection:(IBAirPlayConnection *)c {
    @autoreleasepool {
        APReader *r = c.reader;
        for (;;) {
            @autoreleasepool {
                BOOL eof = NO;
                NSString *line = ReadLine(r, &eof);
                if (!line) break;
                if (line.length == 0) continue;  // stray CRLF between requests
                NSArray *parts = [line componentsSeparatedByString:@" "];
                if (parts.count < 3 || !([parts.lastObject hasPrefix:@"RTSP/"] || [parts.lastObject hasPrefix:@"HTTP/"])) {
                    [self logEvent:@"garbage" connection:c extra:@{@"line": [line substringToIndex:MIN(line.length, 200u)]}];
                    break;
                }
                NSMutableDictionary *headers = [NSMutableDictionary dictionary];
                BOOL bad = NO;
                for (int n = 0;; n++) {
                    NSString *h = ReadLine(r, &eof);
                    if (!h || n > 200) { bad = YES; break; }
                    if (h.length == 0) break;
                    NSRange colon = [h rangeOfString:@":"];
                    if (colon.location == NSNotFound) continue;
                    NSString *name = [[h substringToIndex:colon.location] lowercaseString];
                    NSString *value = [[h substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                    headers[name] = headers[name] ? [NSString stringWithFormat:@"%@, %@", headers[name], value] : value;
                }
                if (bad) break;

                IBAirPlayRequest *req = [IBAirPlayRequest new];
                req.method = parts[0];
                req.uri = parts[1];
                req.protocol = parts.lastObject;
                req.headers = headers;
                req.connection = c;
                NSString *target = req.uri;
                NSRange scheme = [target rangeOfString:@"://"];
                if (scheme.location != NSNotFound) {
                    NSRange slash = [target rangeOfString:@"/" options:0 range:NSMakeRange(NSMaxRange(scheme), target.length - NSMaxRange(scheme))];
                    target = slash.location == NSNotFound ? @"/" : [target substringFromIndex:slash.location];
                }
                NSRange qm = [target rangeOfString:@"?"];
                req.path = qm.location == NSNotFound ? target : [target substringToIndex:qm.location];
                req.queryString = qm.location == NSNotFound ? @"" : [target substringFromIndex:qm.location + 1];
                req.query = ParseQuery(req.queryString);

                long long length = [headers[@"content-length"] longLongValue];
                size_t cap = [req.method isEqualToString:@"PUT"] && [req.path isEqualToString:@"/photo"] ? kMaxPhotoBody : kMaxBody;
                if (length < 0 || length > (long long)cap) {
                    [self logEvent:@"oversized" connection:c extra:@{@"line": line, @"length": @(length)}];
                    [self send:[IBAirPlayResponse status:413] for:req on:c];
                    break;  // the body is not read: the socket can't be reused
                }
                if ([[headers[@"transfer-encoding"] lowercaseString] isEqualToString:@"chunked"]) {
                    // No sender is known to do this; log it and give up on the socket.
                    [self logEvent:@"chunked request (unsupported)" connection:c extra:@{@"line": line}];
                    break;
                }
                size_t reserved = 0;
                if (length > 0) {
                    @synchronized (self.connections) {
                        if (self.bodyBytes + (size_t)length <= kBodyBudget) {
                            self.bodyBytes += (size_t)length;
                            reserved = (size_t)length;
                        }
                    }
                    if (!reserved) {
                        [self logEvent:@"body budget exhausted" connection:c extra:@{@"line": line, @"length": @(length)}];
                        [self send:[IBAirPlayResponse status:503] for:req on:c];
                        break;
                    }
                    NSMutableData *body = [NSMutableData dataWithLength:(NSUInteger)length];
                    size_t got = 0;
                    while (got < (size_t)length) {
                        long n = [c readBytes:(char *)body.mutableBytes + got length:(size_t)length - got];
                        if (n <= 0) break;
                        got += (size_t)n;
                    }
                    if (got < (size_t)length) {
                        [self releaseBody:reserved];
                        break;
                    }
                    req.body = body;
                }

                NSTimeInterval started = CFAbsoluteTimeGetCurrent();
                c.lastActivity = started;
                c.requestCount++;
                if (c.requestCount == 1) [self logEvent:@"open" connection:c extra:nil];
                NSString *sid = headers[@"x-apple-session-id"];
                if (sid.length) {
                    IBAirPlaySession *s = [self sessionForID:sid create:YES];
                    s.lastSeen = started;
                    // Only on a change: these are set from every socket of the session.
                    NSString *v;
                    if ((v = headers[@"user-agent"]) && ![v isEqualToString:s.userAgent]) s.userAgent = v;
                    if ((v = headers[@"x-apple-device-id"]) && ![v isEqualToString:s.deviceID]) s.deviceID = v;
                    if ((v = headers[@"x-apple-client-name"]) && ![v isEqualToString:s.clientName]) s.clientName = v;
                    req.session = s;
                    c.session = s;
                }

                IBAirPlayResponse *resp = nil;
                IBAirPlayHandler handler = [self handlerFor:req];
                @try {
                    resp = handler ? handler(req) : nil;
                } @catch (NSException *e) {
                    NSLog(@"iBox: AirPlay handler exception for %@ %@: %@", req.method, req.path, e);
                    resp = [IBAirPlayResponse status:500];
                    resp.closeAfter = YES;
                }
                [self releaseBody:reserved];  // the handler is done with it (a photo is decoded by now)
                BOOL unhandled = !handler;
                if (!resp) resp = [IBAirPlayResponse status:200];

                BOOL sent = [self send:resp for:req on:c];
                NSMutableDictionary *e = [@{@"t": @(round(started * 1000) / 1000), @"sock": @(c.socketId), @"peer": c.peer ?: @"",
                                            @"proto": req.protocol, @"method": req.method, @"uri": req.uri, @"headers": headers,
                                            @"status": @(resp.status), @"ms": @((int)((CFAbsoluteTimeGetCurrent() - started) * 1000))} mutableCopy];
                if (unhandled) e[@"unhandled"] = @YES;
                if (!sent) e[@"sendFailed"] = @YES;
                DescribeBody(e, @"body", req.body, [headers[@"content-type"] lowercaseString]);
                DescribeBody(e, @"reply", resp.body, [resp.headers[@"Content-Type"] lowercaseString]);
                if ([req.path isEqualToString:@"/play"]) [self resetPollWindow];  // each item's first polls are kept
                NSString *poll = unhandled || resp.status != 200 ? nil : PollKey(req);
                if (!poll || [self countPoll:poll entry:e]) [self addLog:e];
                if (unhandled) NSLog(@"iBox: AirPlay unhandled %@ %@ %@ (%lu bytes)", req.method, req.uri, req.protocol, (unsigned long)req.body.length);

                if (!sent) break;
                if (resp.takeover) {
                    c.takenOver = YES;
                    [self logEvent:@"takeover" connection:c extra:@{@"path": req.path}];
                    resp.takeover(c);
                    break;
                }
                NSString *connection = [headers[@"connection"] lowercaseString];
                if (resp.closeAfter || [connection isEqualToString:@"close"] ||
                    ([req.protocol isEqualToString:@"HTTP/1.0"] && ![connection isEqualToString:@"keep-alive"])) break;
            }
        }
    }
}

- (BOOL)send:(IBAirPlayResponse *)resp for:(IBAirPlayRequest *)req on:(IBAirPlayConnection *)c {
    NSMutableString *head = [NSMutableString stringWithFormat:@"%@ %ld %@\r\n", req.protocol, (long)resp.status,
                             resp.reason ?: StatusText(resp.status)];
    NSMutableDictionary *h = resp.headers ?: [NSMutableDictionary dictionary];
    NSString *cseq = [req header:@"CSeq"];
    if (cseq) h[@"CSeq"] = cseq;
    if (cseq && req.isRTSP && ![req.method isEqualToString:@"RECORD"]) h[@"Audio-Jack-Status"] = @"connected; type=digital";
    if (!h[@"Server"]) h[@"Server"] = Server();
    if (resp.status != 101) h[@"Content-Length"] = [NSString stringWithFormat:@"%lu", (unsigned long)resp.body.length];
    if (resp.body.length && !h[@"Content-Type"]) h[@"Content-Type"] = @"application/octet-stream";
    for (NSString *k in h) [head appendFormat:@"%@: %@\r\n", k, h[k]];
    [head appendString:@"\r\n"];
    NSMutableData *out = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (resp.body.length) [out appendData:resp.body];
    return [c writeData:out];
}

- (void)connectionThread:(IBAirPlayConnection *)c {
    [self serveConnection:c];
    @synchronized (self.connections) { [self.connections removeObject:c]; }
    if (c.requestCount > 0) [self logEvent:@"close" connection:c extra:@{@"requests": @(c.requestCount)}];
    @synchronized (c) { c.fd = -1; }
    [c.writeLock lock];  // waits for a writer on another thread (event channel)
    APReader *r = c.reader;
    c.reader = NULL;
    [c.writeLock unlock];
    if (r) {
        ib_close(r->conn);
        free(r);
    }
}

// Binds port 7000 itself (and again whenever accept() keeps failing: iOS takes the
// socket away from a suspended app, ensureListening shuts a dead one down). Exits
// once stopListening cleared `running`; the decision and acceptThreadAlive change
// under the same lock so a quick off/on never leaves the server without a thread.
- (void)acceptLoop {
    int failures = 0;
    BOOL bindFailedLogged = NO;
    for (;;) {
        @autoreleasepool {
            int lfd;
            @synchronized (self) {
                if (!self.running) {
                    if (self.listenFd >= 0) close(self.listenFd);
                    self.listenFd = -1;
                    self.acceptThreadAlive = NO;
                    break;
                }
                if (self.listenFd < 0) {
                    self.listenFd = ib_listen(kAirPlayPort, 1);
                    if (self.listenFd >= 0) {
                        fcntl(self.listenFd, F_SETFL, fcntl(self.listenFd, F_GETFL, 0) | O_NONBLOCK);
                        NSLog(@"iBox: AirPlay server listening on port %d", kAirPlayPort);
                        bindFailedLogged = NO;
                    } else if (!bindFailedLogged) {
                        NSLog(@"iBox: AirPlay: cannot listen on %d (%s), retrying", kAirPlayPort, strerror(errno));
                        bindFailedLogged = YES;
                    }
                }
                lfd = self.listenFd;
            }
            if (lfd < 0) {
                sleep(1);
                continue;
            }
            // Wait with a timeout rather than block in accept(): shutdown() does not wake
            // a blocked accept() on iOS, so turning AirPlay off would leave the port open.
            struct pollfd pfd = { lfd, POLLIN, 0 };
            int pr = poll(&pfd, 1, 1000);
            if (pr == 0 || (pr < 0 && errno == EINTR)) continue;
            struct sockaddr_storage ss;
            socklen_t sl = sizeof ss;
            int cfd = accept(lfd, (struct sockaddr *)&ss, &sl);
            if (cfd >= 0) {
                failures = 0;
                int flags = fcntl(cfd, F_GETFL, 0);
                fcntl(cfd, F_SETFL, flags & ~O_NONBLOCK);  // BSD sockets inherit it from the listener
                [self accepted:cfd from:&ss];
                continue;
            }
            // Anything else (also EAGAIN / ECONNABORTED: "readable" but nothing to accept,
            // which is how a socket iOS took away or we shut down looks) counts toward a
            // rebind; a rebind is harmless for connections already accepted.
            if (errno == EINTR) continue;
            if (++failures < 3) {
                usleep(100000);
                continue;
            }
            failures = 0;
            @synchronized (self) {
                if (self.listenFd == lfd) {
                    close(lfd);
                    self.listenFd = -1;  // rebound at the top of the loop
                }
            }
        }
    }
    NSLog(@"iBox: AirPlay server stopped");
}

- (void)accepted:(int)fd from:(const struct sockaddr_storage *)ss {
    ib_conn *conn = ib_wrap_accepted(fd, 0);
    if (!conn) {
        close(fd);
        return;
    }
    // Senders keep these sockets open and idle for minutes (the event channel for the
    // whole playback): no read timeout, TCP keep-alive to notice phones that vanish.
    int on = 1;
    struct timeval none = { 0, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, sizeof none);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
#ifdef TCP_KEEPALIVE
    int idle = 120;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof idle);
#endif

    IBAirPlayConnection *c = [IBAirPlayConnection new];
    NSString *host = nil;
    c.peer = PeerString(ss, &host);
    c.peerHost = host;
    c.peerAddress = [NSData dataWithBytes:ss length:sizeof *ss];
    c.fd = fd;
    c.writeLock = [NSLock new];
    c.opened = c.lastActivity = CFAbsoluteTimeGetCurrent();
    APReader *r = calloc(1, sizeof *r);
    r->conn = conn;
    c.reader = r;

    // Over the cap, the least recently active socket goes, but never an event channel:
    // /reverse sends no requests, so it looks idle the whole playback, and losing it
    // stops the events and FCUP. Sockets that never paired go first. iBox's own
    // loopback probe (ensureListening, every 30 s) is let in over the cap instead.
    IBAirPlayConnection *evict = nil;
    BOOL loopback = [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"::1"];
    @synchronized (self.connections) {
        c.socketId = ++self.nextSocketId;
        NSUInteger live = 0;
        for (IBAirPlayConnection *o in self.connections) if (!o.evicted) live++;
        if (live >= kMaxConnections && !loopback) {
            for (IBAirPlayConnection *o in self.connections) {
                if (o.evicted || o.takenOver) continue;
                BOOL oPaired = o.pairing->state != 0, ePaired = evict && evict.pairing->state != 0;
                if (!evict || (ePaired && !oPaired) || (ePaired == oPaired && o.lastActivity < evict.lastActivity)) evict = o;
            }
            evict.evicted = YES;
        }
        [self.connections addObject:c];
    }
    if (evict) {
        [self logEvent:@"evicted" connection:evict extra:nil];
        [evict close];
    }
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(connectionThread:) object:c];
    t.name = [NSString stringWithFormat:@"airplay-%ld", (long)c.socketId];
    [t start];
}

/* ---------- lifecycle ---------- */

- (void)startListening {
    @synchronized (self) {
        self.running = YES;
        if (self.acceptThreadAlive) return;
        self.acceptThreadAlive = YES;
    }
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(acceptLoop) object:nil];
    t.name = @"airplay-accept";
    [t start];
}

- (void)stopListening {
    @synchronized (self) {
        self.running = NO;
        // Under the lock: the accept loop closes and rebinds under it too, so this never
        // hits a number already reused by another socket.
        if (self.listenFd >= 0) shutdown(self.listenFd, SHUT_RDWR);  // the accept loop closes it within a second
    }
    NSArray *conns;
    @synchronized (self.connections) { conns = [self.connections copy]; }
    for (IBAirPlayConnection *c in conns) [c close];
}

- (void)publish {
    IBAirPlayIdentity *idn = [IBAirPlayIdentity shared];
    if (!self.airplayService) {
        self.airplayService = [[NSNetService alloc] initWithDomain:@"" type:@"_airplay._tcp." name:idn.name port:kAirPlayPort];
        self.airplayService.delegate = self;
    }
    [self.airplayService setTXTRecordData:[IBAirPlayIdentity TXTData:[idn airplayTXT]]];
    [self.airplayService publish];

    if (Enabled(@"airplayRAOP")) {
        if (!self.raopService) {
            NSString *name = [NSString stringWithFormat:@"%@@%@", idn.macCompact, idn.name];
            self.raopService = [[NSNetService alloc] initWithDomain:@"" type:@"_raop._tcp." name:name port:kAirPlayPort];
            self.raopService.delegate = self;
        }
        [self.raopService setTXTRecordData:[IBAirPlayIdentity TXTData:[idn raopTXT]]];
        [self.raopService publish];
    } else {
        [self.raopService stop];
        self.raopService = nil;
    }
}

- (void)unpublish {
    [self.airplayService stop];
    [self.raopService stop];
    self.airplayService = nil;
    self.raopService = nil;
}

- (void)netServiceDidPublish:(NSNetService *)sender {
    NSLog(@"iBox: AirPlay: published %@ \"%@\"", sender.type, sender.name);
}

- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary *)errorDict {
    NSLog(@"iBox: AirPlay: cannot publish %@: %@", sender.type, errorDict);
}

+ (void)start {
    [self reconfigure];
}

+ (void)reconfigure {
    IBAirPlayServer *s = [self shared];
    if (Enabled(@"airplayEnabled")) {
        [s startListening];
        [s unpublish];  // re-register: TXT and the _raop choice may have changed
        [s publish];
    } else {
        [s unpublish];
        [s stopListening];
    }
}

+ (void)republish {
    if (!Enabled(@"airplayEnabled")) return;
    IBAirPlayServer *s = [self shared];
    [s unpublish];
    [s publish];
}

+ (void)ensureListening {
    IBAirPlayServer *s = [self shared];
    BOOL running;
    int fd;
    @synchronized (s) { running = s.running; fd = s.listenFd; }
    if (!running || ib_port_alive(kAirPlayPort)) return;
    NSLog(@"iBox: AirPlay server on port %d is dead, restarting it", kAirPlayPort);
    @synchronized (s) {
        // The probe took up to 500 ms: only if it is still the same listener (the accept
        // loop may have rebound meanwhile, and the old number may belong to another socket).
        if (fd >= 0 && s.listenFd == fd) shutdown(fd, SHUT_RDWR);  // wakes the accept loop, which rebinds
    }
}

/* ---------- base routes: discovery, /info, pairing ---------- */

- (void)toastSender:(IBAirPlayRequest *)req {
    NSString *who = req.session.clientName ?: [req header:@"X-Apple-Client-Name"] ?: req.connection.peerHost ?: @"?";
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    @synchronized (self.lastToast) {
        NSString *key = req.connection.peerHost ?: @"";
        if (now - [self.lastToast[key] doubleValue] < 60) return;
        self.lastToast[key] = @(now);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [[IBTV shared] toast:[@"AirPlay: " stringByAppendingString:who]]; });
}

- (NSDictionary *)infoFor:(IBAirPlayRequest *)req {
    IBAirPlayIdentity *idn = [IBAirPlayIdentity shared];
    BOOL cseq = [req header:@"CSeq"] != nil;
    BOOL wantAirPlay = NO, wantRAOP = NO;
    NSString *type = [req header:@"Content-Type"];
    id plist = [req plistBody];
    if ([plist isKindOfClass:[NSDictionary class]]) {
        id q = plist[@"qualifier"];
        NSString *first = [q isKindOfClass:[NSArray class]] && [q count] ? [q objectAtIndex:0] : nil;
        if ([first isKindOfClass:[NSString class]]) {
            wantAirPlay = [first isEqualToString:@"txtAirPlay"];
            wantRAOP = [first isEqualToString:@"txtRAOP"];
        }
    }
    if (!cseq) {
        // Bluetooth LE discovery form: the qualifier is in the URL.
        wantAirPlay = wantAirPlay || [req.uri rangeOfString:@"txtAirPlay"].location != NSNotFound;
        wantRAOP = wantRAOP || [req.uri rangeOfString:@"txtRAOP"].location != NSNotFound;
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (wantAirPlay) d[@"txtAirPlay"] = [IBAirPlayIdentity TXTData:[idn airplayTXT]];
    if (wantRAOP) d[@"txtRAOP"] = [IBAirPlayIdentity TXTData:[idn raopTXT]];
    if (type.length) return d;  // the qualifier request only wants the TXT record
    return [self info:d full:cseq];
}

// The receiver description of GET /info (also returned by the iOS 27 session SETUP).
- (NSMutableDictionary *)info:(NSMutableDictionary *)d full:(BOOL)full {
    IBAirPlayIdentity *idn = [IBAirPlayIdentity shared];
    d[@"deviceID"] = idn.deviceID;
    d[@"macAddress"] = idn.deviceID;
    d[@"pk"] = idn.publicKey;
    d[@"features"] = @([idn features]);
    d[@"name"] = idn.name;
    d[@"pi"] = idn.pi;
    d[@"vv"] = @2;
    d[@"statusFlags"] = @68;
    d[@"keepAliveLowPower"] = @YES;
    d[@"keepAliveSendStatsAsBody"] = @YES;
    d[@"sourceVersion"] = [IBAirPlayIdentity sourceVersion];
    d[@"model"] = [IBAirPlayIdentity model];
    if (!full) return d;

    d[@"initialVolume"] = @0.0;
    NSMutableArray *latencies = [NSMutableArray array], *formats = [NSMutableArray array];
    for (NSNumber *t in @[@100, @101]) {
        [latencies addObject:@{@"type": t, @"audioType": @"default", @"inputLatencyMicros": @0, @"outputLatencyMicros": @NO}];
        [formats addObject:@{@"type": t, @"audioInputFormats": @0x3fffffc, @"audioOutputFormats": @0x3fffffc}];
    }
    d[@"audioLatencies"] = latencies;
    d[@"audioFormats"] = formats;
    // A 720p30 display: what the A4 could decode if mirroring is ever added.
    d[@"displays"] = @[@{@"uuid": idn.pi, @"widthPhysical": @0, @"heightPhysical": @0, @"width": @1280, @"height": @720,
                         @"widthPixels": @1280, @"heightPixels": @720, @"rotation": @NO, @"refreshRate": @(1.0 / 30),
                         @"maxFPS": @30, @"overscanned": @NO, @"features": @14}];
    return d;
}

- (void)installBaseRoutes {
    __weak IBAirPlayServer *weakSelf = self;

    [self route:@"GET" path:@"/info" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse binaryPlist:[weakSelf infoFor:req]];
    }];

    [self route:@"GET" path:@"/server-info" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        IBAirPlayIdentity *idn = [IBAirPlayIdentity shared];
        return [IBAirPlayResponse xmlPlist:@{@"features": @([idn serverInfoFeatures]), @"macAddress": idn.deviceID,
                                             @"deviceid": idn.deviceID, @"model": [IBAirPlayIdentity model],
                                             @"osBuildVersion": @"12B435", @"protovers": @"1.0",
                                             @"srcvers": [IBAirPlayIdentity sourceVersion], @"vv": @2}];
    }];

    // Pairing is accepted in both framings; the log tells which one iOS uses.
    [self route:@"POST" path:@"/pair-setup" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        uint8_t reply[32];
        if (ib_ap_pair_setup(req.connection.pairing, [IBAirPlayIdentity shared].keys, req.body.bytes, req.body.length, reply) != 0) {
            // Not the 32-byte legacy form (a PIN / HomeKit TLV?): UxPlay answers an empty 200.
            NSLog(@"iBox: AirPlay: unexpected pair-setup body (%lu bytes)", (unsigned long)req.body.length);
            return [IBAirPlayResponse status:200];
        }
        return [IBAirPlayResponse data:[NSData dataWithBytes:reply length:32] type:@"application/octet-stream"];
    }];

    [self route:@"POST" path:@"/pair-verify" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        uint8_t eph[32], reply[96];
        size_t len = 0;
        arc4random_buf(eph, sizeof eph);
        ib_ap_verify_result r = ib_ap_pair_verify(req.connection.pairing, [IBAirPlayIdentity shared].keys,
                                                  req.body.bytes, req.body.length, eph, reply, &len);
        memset(eph, 0, sizeof eph);
        switch (r) {
            case IB_AP_VERIFY_REPLY:
                return [IBAirPlayResponse data:[NSData dataWithBytes:reply length:len] type:@"application/octet-stream"];
            case IB_AP_VERIFY_DONE:
                [weakSelf toastSender:req];
                return [IBAirPlayResponse data:nil type:@"application/octet-stream"];
            case IB_AP_VERIFY_BAD_SIG: {
                NSLog(@"iBox: AirPlay: pair-verify signature from %@ is wrong", req.connection.peer);
                IBAirPlayResponse *resp = [IBAirPlayResponse status:470];
                resp.closeAfter = YES;
                return resp;
            }
            default:
                return [IBAirPlayResponse status:200];
        }
    }];

    // FairPlay v3 handshake: recent iOS (AirPlay 1015.x) sends it first, even to cast a
    // video, and gives up on a receiver that refuses it. The replies are fixed data
    // (third_party/fairplay-replies, LGPL); iBox decrypts nothing with it.
    [self route:@"POST" path:@"/fp-setup" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        unsigned char reply[142];
        int n = ib_fp_setup_reply(req.body.bytes, req.body.length, reply, sizeof reply);
        if (n < 0) {
            NSLog(@"iBox: AirPlay: fp-setup with an unknown %lu-byte body", (unsigned long)req.body.length);
            return [IBAirPlayResponse status:400];
        }
        return [IBAirPlayResponse data:[NSData dataWithBytes:reply length:(NSUInteger)n] type:@"application/octet-stream"];
    }];
    [self route:@"POST" path:@"/fp-setup2" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse status:421];  // as UxPlay
    }];

    [self route:@"OPTIONS" path:@"*" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        IBAirPlayResponse *resp = [IBAirPlayResponse status:200];
        resp.headers[@"Public"] = @"SETUP, RECORD, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER, POST, GET, PUT";
        return resp;
    }];

    [self route:@"POST" path:@"/feedback" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse status:200];
    }];

    [self route:@"GET_PARAMETER" path:@"*" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSString *text = [[NSString alloc] initWithData:req.body ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
        if ([text hasPrefix:@"volume"]) {
            return [IBAirPlayResponse data:[@"volume: 0.000000\r\n" dataUsingEncoding:NSUTF8StringEncoding] type:@"text/parameters"];
        }
        return [IBAirPlayResponse status:200];
    }];

    [self route:@"SET_PARAMETER" path:@"*" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse status:200];
    }];

    // Screen mirroring and AirPlay audio need FairPlay decryption, which iBox does not
    // have: say so on the TV and refuse. An empty 200 would tell iOS the stream is set
    // up, and it would go on to RECORD and sit on a dead session instead of failing fast.
    [self route:@"SETUP" path:@"*" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSDictionary *p = IBDict([req plistBody]);
        BOOL mirror = [p[@"isScreenMirroringSession"] boolValue];
        NSArray *streams = IBArray(p[@"streams"]);
        for (NSDictionary *st in streams) if ([IBDict(st)[@"type"] intValue] == 110) mirror = YES;
        if (!mirror && !streams.count) {
            // The session setup (no streams): recent iOS (AirPlay 1015.x) opens every
            // session with it, casting included, and with combinedGetInfoWithControlSetup
            // it skips GET /info and expects the receiver description here. Its ekey is
            // only needed to decrypt mirroring/audio streams, which stay refused below.
            int lport = StartTiming(req.connection, (unsigned short)[p[@"timingPort"] unsignedIntValue]);
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            if ([p[@"combinedGetInfoWithControlSetup"] boolValue]) [weakSelf info:d full:YES];
            d[@"timingPort"] = @(lport > 0 ? lport : 0);
            d[@"eventPort"] = @0;  // as UxPlay: no AirPlay 2 event connection
            return [IBAirPlayResponse binaryPlist:d];
        }
        NSString *msg = mirror ? @"AirPlay screen mirroring is not supported" : @"AirPlay audio is not supported yet";
        static NSTimeInterval last;
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        if (now - last > 30) {
            last = now;
            dispatch_async(dispatch_get_main_queue(), ^{ [[IBTV shared] toast:msg]; });
        }
        return [IBAirPlayResponse status:501];
    }];
}

/* ---------- debug API on 8080 ---------- */

+ (void)installDebugRoutes:(IBHTTPServer *)server {
    // The trace of everything senders asked: /api/debug/airplay[?since=seq][&clear=1]
    [server route:@"GET" path:@"/api/debug/airplay" handler:^(IBHTTPRequest *r, IBHTTPConnection *c) {
        IBAirPlayServer *s = [IBAirPlayServer shared];
        IBAirPlayIdentity *idn = [IBAirPlayIdentity shared];
        NSUInteger since = (NSUInteger)[r.query[@"since"] longLongValue];
        NSMutableArray *log = [NSMutableArray array];
        NSDictionary *polls;
        @synchronized (s.log) {
            for (NSDictionary *e in s.log) if ([e[@"seq"] unsignedIntegerValue] > since) [log addObject:e];
            polls = [[NSDictionary alloc] initWithDictionary:s.polls copyItems:YES];
            if ([r.query[@"clear"] isEqualToString:@"1"]) {
                [s.log removeAllObjects];
                [s.polls removeAllObjects];
            }
        }
        NSMutableArray *conns = [NSMutableArray array];
        @synchronized (s.connections) {
            for (IBAirPlayConnection *x in s.connections) {
                [conns addObject:@{@"sock": @(x.socketId), @"peer": x.peer ?: @"", @"opened": @(round(x.opened)),
                                   @"lastActivity": @(round(x.lastActivity)), @"requests": @(x.requestCount),
                                   @"pairing": @(x.pairing->state), @"takenOver": @(x.takenOver),
                                   @"session": x.session.sessionID ?: @""}];
            }
        }
        NSMutableArray *sessions = [NSMutableArray array];
        for (IBAirPlaySession *x in [s sessions]) [sessions addObject:[x debugInfo]];
        NSMutableDictionary *txtA = [NSMutableDictionary dictionary], *txtR = [NSMutableDictionary dictionary];
        for (NSArray *kv in [idn airplayTXT]) txtA[kv[0]] = kv[1];
        for (NSArray *kv in [idn raopTXT]) txtR[kv[0]] = kv[1];
        BOOL running;
        int fd;
        @synchronized (s) { running = s.running; fd = s.listenFd; }
        [c sendJSON:@{@"now": @(CFAbsoluteTimeGetCurrent()), @"enabled": @(Enabled(@"airplayEnabled")),
                      @"raop": @(Enabled(@"airplayRAOP")), @"listening": @((BOOL)(running && fd >= 0)), @"port": @(kAirPlayPort),
                      @"identity": @{@"name": idn.name, @"deviceid": idn.deviceID, @"pi": idn.pi, @"pk": idn.publicKeyHex,
                                     @"features": [idn featuresTXT],
                                     @"serverInfoFeatures": [NSString stringWithFormat:@"0x%llX", [idn serverInfoFeatures]],
                                     @"txtAirPlay": txtA, @"txtRAOP": txtR},
                      @"connections": conns, @"sessions": sessions, @"video": [IBAirPlayVideo debugState],
                      @"photo": [IBAirPlayPhoto debugState], @"polls": polls, @"log": log}];
    }];
}

@end

/* ---------- NTP timing for a session setup ---------- */

// The session SETUP names the phone's NTP port: like an Apple TV (and UxPlay), iBox sends
// it a RAOP timing request every 3 s from its own UDP port, given in the reply, until the
// connection goes away. iBox doesn't use the clock (no audio or mirroring), but a sender
// may expect the traffic. Replies are read and dropped.
static int StartTiming(IBAirPlayConnection *c, unsigned short remotePort) {
    if (!remotePort || c.peerAddress.length < sizeof(struct sockaddr)) return -1;
    struct sockaddr_storage peer;
    memset(&peer, 0, sizeof peer);
    memcpy(&peer, c.peerAddress.bytes, MIN(c.peerAddress.length, sizeof peer));
    int family = peer.ss_family;
    socklen_t plen;
    struct sockaddr_storage local;
    memset(&local, 0, sizeof local);
    if (family == AF_INET6) {
        ((struct sockaddr_in6 *)&peer)->sin6_port = htons(remotePort);
        plen = sizeof(struct sockaddr_in6);
        struct sockaddr_in6 *l = (struct sockaddr_in6 *)&local;
        l->sin6_len = sizeof *l;
        l->sin6_family = AF_INET6;
        l->sin6_addr = in6addr_any;
    } else if (family == AF_INET) {
        ((struct sockaddr_in *)&peer)->sin_port = htons(remotePort);
        plen = sizeof(struct sockaddr_in);
        struct sockaddr_in *l = (struct sockaddr_in *)&local;
        l->sin_len = sizeof *l;
        l->sin_family = AF_INET;
        l->sin_addr.s_addr = htonl(INADDR_ANY);
    } else {
        return -1;
    }
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    socklen_t ll = plen;
    if (bind(fd, (struct sockaddr *)&local, plen) != 0 || getsockname(fd, (struct sockaddr *)&local, &ll) != 0) {
        close(fd);
        return -1;
    }
    int lport = ntohs(family == AF_INET6 ? ((struct sockaddr_in6 *)&local)->sin6_port : ((struct sockaddr_in *)&local)->sin_port);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);

    __weak IBAirPlayConnection *weakConn = c;
    NSTimeInterval started = CFAbsoluteTimeGetCurrent();
    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0);
    dispatch_source_t rd = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, q);
    dispatch_source_t tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (!rd || !tick) {
        close(fd);
        return -1;
    }
    dispatch_source_set_event_handler(rd, ^{
        unsigned char junk[128];
        while (recv(fd, junk, sizeof junk, 0) > 0) {}
    });
    dispatch_source_set_cancel_handler(rd, ^{ close(fd); });
    dispatch_source_set_timer(tick, dispatch_time(DISPATCH_TIME_NOW, 0), 3 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
    dispatch_source_set_event_handler(tick, ^{
        if (!weakConn || CFAbsoluteTimeGetCurrent() - started > 6 * 3600) {
            dispatch_source_cancel(tick);
            dispatch_source_cancel(rd);
            return;
        }
        // RAOP timing request: 0x80 0xd2, sequence 7, transmit time (NTP format) at 24.
        unsigned char pkt[32] = { 0x80, 0xd2, 0x00, 0x07 };
        struct timeval tv;
        gettimeofday(&tv, NULL);
        uint32_t secs = htonl((uint32_t)tv.tv_sec + 2208988800u);
        uint32_t frac = htonl((uint32_t)(((uint64_t)tv.tv_usec << 32) / 1000000));
        memcpy(pkt + 24, &secs, 4);
        memcpy(pkt + 28, &frac, 4);
        sendto(fd, pkt, sizeof pkt, 0, (struct sockaddr *)&peer, plen);
    });
    dispatch_resume(rd);
    dispatch_resume(tick);
    return lport;
}

#import "IBAirPlayVideo.h"
#import "IBAirPlayServer.h"
#import "IBAirPlayPhoto.h"
#import "IBAirPlayHLS.h"
#import "IBServices.h"
#import "IBTV.h"
#import "IBPlayer.h"

// Handlers run on the connection threads; the player lives on the main thread.
static id OnMain(id (^block)(void)) {
    if ([NSThread isMainThread]) return block();
    __block id result = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = block(); });
    return result;
}

/* ================= reverse (PTTH) event channel ================= */

// After "POST /reverse" got 101, iBox is the HTTP client on that socket: it sends
// "POST /event" requests and the phone answers each one. Requests go out one at a
// time, each after the previous answer (the phone does not handle pipelining, #629).
@interface IBAirPlayEventChannel : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, strong) IBAirPlayConnection *connection;
@property (atomic) NSUInteger sent, answered;
@property (nonatomic, readonly) BOOL closed;
// How it ended, for "has the sender left?": replaced by a newer /reverse of the session,
// or stale (the phone stopped answering, e.g. asleep: the video keeps playing then).
// Otherwise the phone hung up.
@property (atomic) BOOL replaced, stale;
- (BOOL)send:(NSDictionary *)event;  // NO: closed or backed up (the event is dropped)
- (void)run;    // on the connection's thread, until the socket closes
- (void)close;  // any thread
@end

@implementation IBAirPlayEventChannel {
    NSCondition *_cond;
    NSMutableArray *_queue;  // @[body, event]
    BOOL _closed;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _cond = [NSCondition new];
    _queue = [NSMutableArray array];
    return self;
}

- (BOOL)closed {
    [_cond lock];
    BOOL c = _closed;
    [_cond unlock];
    return c;
}

- (BOOL)send:(NSDictionary *)event {
    NSData *body = [NSPropertyListSerialization dataWithPropertyList:event format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
    if (!body) return NO;
    [_cond lock];
    BOOL queued = !_closed && _queue.count < 64;
    if (queued) [_queue addObject:@[body, event]];
    [_cond signal];
    [_cond unlock];
    return queued;
}

- (void)close {
    [_cond lock];
    _closed = YES;
    [_cond signal];
    [_cond unlock];
    [self.connection close];
}

- (void)run {
    IBAirPlayConnection *c = self.connection;
    IBAirPlayServer *server = [IBAirPlayServer shared];
    // An answer that starts and then stalls must fail the read, not block this thread
    // (and every later event and FCUP request) for good.
    [c setReadTimeout:15];
    // Events whose answer did not come within 15 s (phone asleep, Wi-Fi power save). The
    // phone answers in order, so a late answer is read before the next event goes out:
    // otherwise it would be taken for the next event's, and every answer after it too.
    NSUInteger owed = 0;
    for (;;) {
        @autoreleasepool {
            [_cond lock];
            while (!_closed && !_queue.count) {
                [_cond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
                if (_closed || _queue.count) break;
                [_cond unlock];
                // Idle: notice a phone that hung up now, not at the next event.
                BOOL dead = NO;
                int r = [c waitReadable:0];
                if (r < 0) {
                    dead = YES;
                } else if (r > 0 && owed) {
                    NSInteger status = [c readResponseHeaders:NULL body:NULL];  // whole responses only
                    if (status < 0) {
                        dead = YES;
                    } else {
                        owed--;
                        self.answered++;
                        [c touch];
                        [server logEvent:@"event: late answer" connection:c extra:@{@"status": @(status)}];
                    }
                } else if (r > 0) {
                    char junk[1024];
                    long n = [c readBytes:junk length:sizeof junk];
                    if (n <= 0) dead = YES;
                    else {  // the phone sends ~162 bytes every 15 s during long sessions: what is it?
                        NSString *text = [[NSString alloc] initWithBytes:junk length:(NSUInteger)MIN(n, 200) encoding:NSISOLatin1StringEncoding];
                        [server logEvent:@"reverse: unexpected bytes" connection:c extra:@{@"bytes": @(n), @"text": text ?: @""}];
                    }
                }
                [_cond lock];
                if (dead) _closed = YES;
            }
            if (_closed) {
                [_cond unlock];
                break;
            }
            NSArray *next = _queue[0];
            [_queue removeObjectAtIndex:0];
            [_cond unlock];

            BOOL lost = NO;
            while (owed && !lost) {
                NSInteger status = [c waitReadable:15000] > 0 ? [c readResponseHeaders:NULL body:NULL] : -1;
                if (status < 0) lost = YES;
                else { owed--; self.answered++; }
            }
            if (lost) {
                // 30 s without the answer: the phone no longer reads this socket. It opens
                // a new /reverse when it comes back.
                [server logEvent:@"reverse: phone stopped answering, closed" connection:c extra:@{@"plist": next[1]}];
                self.stale = YES;
                break;
            }

            NSData *body = next[0];
            NSString *head = [NSString stringWithFormat:@"POST /event HTTP/1.1\r\nContent-Type: text/x-apple-plist+xml\r\n"
                                                         "Content-Length: %lu\r\nX-Apple-Session-ID: %@\r\n\r\n",
                              (unsigned long)body.length, self.sessionID];
            NSMutableData *out = [[head dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
            [out appendData:body];
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            if (![c writeData:out]) {
                [server logEvent:@"event not sent (socket closed)" connection:c extra:@{@"plist": next[1]}];
                break;
            }
            self.sent++;
            NSInteger status = -2;  // -2: no answer in time (owed; the channel is kept)
            int r = [c waitReadable:15000];
            if (r > 0) status = [c readResponseHeaders:NULL body:NULL];
            [server logEvent:@"event" connection:c extra:@{@"plist": next[1], @"status": @(status),
                                                          @"ms": @((int)((CFAbsoluteTimeGetCurrent() - t0) * 1000))}];
            if (r < 0 || status == -1) break;
            if (status >= 0) {
                self.answered++;
                [c touch];
            } else {
                owed++;
            }
        }
    }
    [_cond lock];
    _closed = YES;
    [_queue removeAllObjects];
    [_cond unlock];
}
@end

/* ================= the item being played ================= */

@interface IBAirPlayItem : NSObject
@property (nonatomic, copy) NSString *sessionID, *uuid, *url, *client;
@property (nonatomic, strong) IBMedia *media;
@property (nonatomic) int eventID;                // "sessionID" of its events: 1, 3, 5... per item (#629)
@property (nonatomic) NSTimeInterval startSeconds;
@property (nonatomic) double startFraction;       // old senders: Start-Position 0..1, needs the duration
@property (nonatomic) BOOL startPaused;           // rate 0 before the item was ready
@property (nonatomic) BOOL announced;             // "playing"/"paused" sent once ready
@property (nonatomic) BOOL lastPaused;
@property (nonatomic) double lastPosition, lastDuration;
@property (nonatomic) NSTimeInterval created, removedAt;  // removedAt: playlistRemove, waiting for an insert
@property (nonatomic) double seekTarget;
@property (nonatomic) NSTimeInterval seekAt;      // a /scrub AVPlayer has not reached yet
@property (nonatomic) int landedTicks;            // monitor ticks the clock has been near seekTarget
@property (nonatomic, copy) NSString *failure;
@property (nonatomic) BOOL fcup;                  // mlhls:// (YouTube app): playlists come over the reverse channel
@property (nonatomic, copy) NSString *hlsURL;     // the local TS stream IBAirPlayHLS built for it
@property (nonatomic, strong) IBAirPlayItem *next;  // playlistInsert after this item: plays when it ends
@end
@implementation IBAirPlayItem
@end

static IBAirPlayItem *gItem;        // main thread
static NSDictionary *gPrevious;     // what played before AirPlay took the TV (main thread)
static NSTimer *gMonitor;
static NSDictionary *gSnapshot;     // for /playback-info and GET /scrub, read from any thread
static NSDictionary *gLast;         // how the last item ended (debug: the phone keeps no log file)
static BOOL gRestorePending;        // gPrevious comes back shortly, unless a /play or photo follows

static NSDictionary *Snapshot(void) {
    @synchronized ([IBAirPlayItem class]) { return gSnapshot; }
}
static void SetSnapshot(NSDictionary *s) {
    @synchronized ([IBAirPlayItem class]) { gSnapshot = s; }
}

static IBAirPlaySession *SessionFor(NSString *sid) {
    return sid.length ? [[IBAirPlayServer shared] sessionForID:sid create:NO] : nil;
}

static IBAirPlayEventChannel *ChannelFor(NSString *sid) {
    IBAirPlaySession *s = SessionFor(sid);
    if (!s) return nil;
    IBAirPlayEventChannel *ch;
    @synchronized (s) { ch = s.state[@"events"]; }
    return ch.closed ? nil : ch;
}

static int NextEventID(NSString *sid) {
    IBAirPlaySession *s = SessionFor(sid);
    if (!s) return 1;
    @synchronized (s) {
        int n = [s.state[@"eventItems"] intValue];
        s.state[@"eventItems"] = @(n + 1);
        return 2 * n + 1;
    }
}

// FCUP request ids count from 1 in each session. UxPlay restarts at 1 for every video;
// counting on per session means a late answer for the previous video's fetch can never
// be taken for one of the new video's (both would be "RequestID 1" of the same session).
static int NextFCUPID(NSString *sid) {
    IBAirPlaySession *s = SessionFor(sid);
    if (!s) return 1;
    @synchronized (s) {
        int n = [s.state[@"fcupRequests"] intValue] + 1;
        s.state[@"fcupRequests"] = @(n);
        return n;
    }
}

// The phone's playlists, over FCUP. iOS opens /reverse before /play, but give a
// late one a few seconds.
static IBHLSFetch FCUPFetch(NSString *sid) {
    return ^NSString *(NSString *url, NSString **error) {
        return [IBAirPlayHLS fcupFetch:url sessionID:sid requestID:NextFCUPID(sid) send:^BOOL(NSDictionary *event) {
            IBAirPlayEventChannel *ch = ChannelFor(sid);
            for (int i = 0; !ch && i < 50; i++) {
                usleep(100000);
                ch = ChannelFor(sid);
            }
            return [ch send:event];
        } error:error];
    };
}

static NSArray *TimeRanges(NSArray *ranges, double duration) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *r in ranges) [out addObject:@{@"start": r[0], @"duration": r[1]}];
    if (!out.count && duration > 0) [out addObject:@{@"start": @0.0, @"duration": @(duration)}];
    return out;
}

// The /playback-info keys; also the "params" of a playing / paused event.
static NSMutableDictionary *Clock(NSDictionary *pi, BOOL playing) {
    double d = MAX(0, [pi[@"duration"] doubleValue]), p = MAX(0, [pi[@"position"] doubleValue]);
    if (d > 0) p = MIN(p, d);
    return [@{@"duration": @(d), @"position": @(p), @"rate": @(playing ? 1.0 : 0.0), @"readyToPlay": @YES,
              @"playbackBufferEmpty": @([pi[@"bufferEmpty"] boolValue]), @"playbackBufferFull": @([pi[@"bufferFull"] boolValue]),
              @"playbackLikelyToKeepUp": @([pi[@"likelyToKeepUp"] boolValue]),
              @"loadedTimeRanges": TimeRanges(pi[@"loaded"], 0), @"seekableTimeRanges": TimeRanges(pi[@"seekable"], d)} mutableCopy];
}

static NSDictionary *NotReadyInfo(void) {  // after /play, before the player is ready
    return @{@"duration": @0.0, @"position": @0.0, @"rate": @0.0, @"readyToPlay": @NO, @"playbackBufferEmpty": @YES,
             @"playbackBufferFull": @NO, @"playbackLikelyToKeepUp": @NO, @"loadedTimeRanges": @[], @"seekableTimeRanges": @[]};
}

static void SendEvent(IBAirPlayItem *item, NSDictionary *event) {
    [ChannelFor(item.sessionID) send:event];
}

// state: loading, playing, paused, stopped. The clock goes under "params": iOS ignores
// it at the top level (#629).
static void SendState(IBAirPlayItem *item, NSString *state, NSString *reason, NSDictionary *pi) {
    NSMutableDictionary *params = pi ? Clock(pi, [state isEqualToString:@"playing"]) : [NSMutableDictionary dictionary];
    if (pi) params[@"stallCount"] = @0;
    params[@"uuid"] = item.uuid;
    NSMutableDictionary *e = [@{@"category": @"video", @"sessionID": @(item.eventID), @"state": state, @"params": params} mutableCopy];
    if (reason) e[@"reason"] = reason;
    SendEvent(item, e);
}

static void SendTyped(IBAirPlayItem *item, NSString *type, id sessionID) {
    SendEvent(item, @{@"category": @"video", @"sessionID": sessionID ?: @(item.eventID), @"type": type, @"uuid": item.uuid});
}

static NSString *Reword(NSString *reason) {
    NSString *r = reason ?: @"unknown error";
    for (NSArray *p in @[@[@"this channel", @"this video"], @[@"the channel's", @"the video's"], @[@"The channel", @"The video"],
                         @[@"the channel", @"the video"], @[@"channel", @"video"]]) {
        r = [r stringByReplacingOccurrencesOfString:p[0] withString:p[1]];
    }
    return r;
}

// "HEVC, 4K" from a probe reason, nil when it names nothing specific.
static NSString *FormatSummary(NSString *reason) {
    NSMutableArray *parts = [NSMutableArray array];
    NSDictionary *names = @{@"HEVC": @"HEVC", @"AV1": @"AV1", @"VP9": @"VP9", @"MPEG-2": @"MPEG-2", @"MPEG-4 Part 2": @"MPEG-4 Part 2",
                            @"High profile": @"H.264 High profile", @"Dolby Digital": @"Dolby Digital audio",
                            @"fragmented-MP4": @"fragmented MP4 segments", @"raw MPEG-TS": @"raw MPEG-TS"};
    for (NSString *k in @[@"HEVC", @"AV1", @"VP9", @"MPEG-2", @"MPEG-4 Part 2", @"High profile", @"Dolby Digital", @"fragmented-MP4", @"raw MPEG-TS"]) {
        if ([reason rangeOfString:k].location != NSNotFound) [parts addObject:names[k]];
    }
    NSRegularExpression *level = [NSRegularExpression regularExpressionWithPattern:@"H\\.264 (level [0-9.]+|profile \\d+)" options:0 error:NULL];
    NSTextCheckingResult *m = [level firstMatchInString:reason options:0 range:NSMakeRange(0, reason.length)];
    if (m) [parts addObject:[reason substringWithRange:m.range]];
    NSRegularExpression *size = [NSRegularExpression regularExpressionWithPattern:@"(\\d{3,4})x(\\d{3,4})|(\\d{3,4})p\\b" options:0 error:NULL];
    m = [size firstMatchInString:reason options:0 range:NSMakeRange(0, reason.length)];
    if (m) {
        int h = [m rangeAtIndex:2].location != NSNotFound ? MIN([[reason substringWithRange:[m rangeAtIndex:1]] intValue],
                                                               [[reason substringWithRange:[m rangeAtIndex:2]] intValue])
                                                           : [[reason substringWithRange:[m rangeAtIndex:3]] intValue];
        [parts addObject:h >= 2000 ? @"4K" : [NSString stringWithFormat:@"%dp", h]];
    }
    return parts.count ? [parts componentsJoinedByString:@", "] : nil;
}

// What the TV says when a sent video can't play (the player shows "AirPlay — <this>").
static NSString *FailureMessage(IBStreamVerdict verdict, NSString *reason) {
    NSString *r = reason ?: @"";
    if ([r rangeOfString:@"DRM"].location != NSNotFound) return @"This video is protected (DRM), so this TV box can't play it";
    if (verdict == IBStreamIncompatible) {
        NSString *what = FormatSummary(r);
        return what ? [NSString stringWithFormat:@"This video's format can't be played on this TV box (%@)", what]
                    : [NSString stringWithFormat:@"This video's format can't be played on this TV box: %@", Reword(r)];
    }
    return [NSString stringWithFormat:@"The video can't be loaded: %@", Reword(r)];
}

@implementation IBAirPlayVideo

/* ---------- main-thread playback control ---------- */

// After a seek (also the start-position one) iOS 6's AVPlayer shows the target for an
// instant, then keeps counting from the old position until data at the new one has
// arrived, then jumps to the keyframe it landed on; its seek completion fires early.
// Report the target until the clock has settled near it, or the sender's scrubber jumps.
+ (NSDictionary *)held:(IBAirPlayItem *)item info:(NSDictionary *)pi {
    if (!pi || item.seekAt <= 0) return pi;
    NSMutableDictionary *held = [pi mutableCopy];
    held[@"position"] = @(item.seekTarget);
    return held;
}

+ (void)trackSeek:(IBAirPlayItem *)item info:(NSDictionary *)pi {  // once per monitor tick
    if (item.seekAt <= 0) return;
    double pos = [pi[@"position"] doubleValue];
    BOOL near = ![pi[@"seeking"] boolValue] && pos >= item.seekTarget - 6 && pos <= item.seekTarget + 10;
    item.landedTicks = near ? item.landedTicks + 1 : 0;
    if (item.landedTicks >= 2 || CFAbsoluteTimeGetCurrent() - item.seekAt > 10) item.seekAt = 0;
}

+ (void)updateSnapshot:(IBAirPlayItem *)item info:(NSDictionary *)pi {
    if (!item) return SetSnapshot(nil);
    BOOL ready = pi && pi[@"media"] == item.media && [pi[@"ready"] boolValue];
    BOOL playing = ready && ![pi[@"paused"] boolValue];
    if (ready) pi = [self held:item info:pi];
    NSMutableDictionary *s = [@{@"sessionID": item.sessionID ?: @"", @"uuid": item.uuid ?: @"", @"ready": @(ready)} mutableCopy];
    s[@"info"] = ready ? Clock(pi, playing) : NotReadyInfo();
    SetSnapshot(s);
}

// Only what was really playing comes back, where it was (a paused item or the
// YouTube player is not restored).
+ (NSDictionary *)savePrevious {
    IBPlayer *p = [IBTV shared].player;
    NSDictionary *pi = [p playbackInfo];
    if (!pi || [pi[@"paused"] boolValue] || !p.queue.count) return nil;
    IBMedia *m = pi[@"media"];
    return @{@"queue": [p.queue copy], @"index": @(p.index), @"position": pi[@"position"] ?: @0,
             @"visible": @(p.visible), @"audio": @(m.audioOnly), @"title": m.title ?: @""};
}

+ (void)restorePrevious {
    gRestorePending = NO;
    NSDictionary *prev = gPrevious;
    gPrevious = nil;
    IBTV *tv = [IBTV shared];
    if (!prev || tv.player.currentMedia || tv.overlay) return;  // something else took the TV meanwhile
    NSArray *queue = prev[@"queue"];
    NSInteger index = [prev[@"index"] integerValue];
    if (index < 0 || index >= (NSInteger)queue.count) return;
    IBMedia *m = queue[index];
    double pos = [prev[@"position"] doubleValue];
    if (!m.live && pos > 5) m.startAt = pos;
    NSLog(@"iBox: AirPlay over, back to %@", m.title);
    [tv playQueue:queue index:index];
    if ([prev[@"audio"] boolValue] && ![prev[@"visible"] boolValue]) [tv.player handleKey:IBKeyBack];  // music stays in the background
}

// What played before comes back a moment after the AirPlay item, not at once: a sender
// switching to a photo sends /stop then PUT /photo, and a restored Live TV channel
// would grab the decoder only to be stopped again. A /play or a photo within that
// moment cancels it and keeps gPrevious for after them.
+ (void)scheduleRestore {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(restorePrevious) object:nil];
    if (!gPrevious) return;
    gRestorePending = YES;
    [self performSelector:@selector(restorePrevious) withObject:nil afterDelay:1.5];
}

+ (void)cancelRestore {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(restorePrevious) object:nil];
    gRestorePending = NO;
}

// how: "sender" (POST /stop), "removed" (playlistRemove without an insert), "replaced"
// (a newer /play from the same session), "taken" (a /play from another session),
// "photo" (a picture replaced it), nil (the player stopped by itself: end, failure,
// Back on the remote).
+ (void)finish:(IBAirPlayItem *)item how:(NSString *)how stopPlayer:(BOOL)stopPlayer {
    if (!item || gItem != item) return;
    gItem = nil;  // first: stopping the player below must not look like a TV-side stop
    IBPlayer *p = [IBTV shared].player;
    if (stopPlayer && p.currentMedia == item.media) [p stop];
    if (item.hlsURL) [IBAirPlayHLS close:item.hlsURL];
    BOOL ended = !how && !item.failure && item.media.playedToEnd;  // not Back near the end
    BOOL replaced = [how isEqualToString:@"replaced"] || [how isEqualToString:@"taken"];
    IBAirPlayItem *next = ended ? item.next : nil;
    item.next = nil;
    if (ended) {
        // The sequence a working receiver sends at the end of an item (#629).
        SendState(item, @"loading", nil, nil);
        SendTyped(item, @"itemPlayedToEnd", nil);
        SendState(item, @"stopped", @"ended", nil);
        SendTyped(item, @"itemRemoved", item.sessionID);  // here sessionID is the X-Apple-Session-ID
        SendEvent(item, @{@"category": @"video", @"sessionID": @(item.eventID), @"type": @"currentItemChanged"});
        SendState(item, @"stopped", nil, nil);
    } else if (![how isEqualToString:@"sender"] && ![how isEqualToString:@"replaced"]) {
        SendState(item, @"stopped", nil, nil);  // the sender didn't ask: tell it
    }
    gLast = @{@"uuid": item.uuid ?: @"", @"url": item.url ?: @"", @"how": how ?: (ended ? @"ended" : @"player stopped"),
              @"failure": item.failure ?: @"", @"position": @(item.lastPosition), @"duration": @(item.lastDuration),
              @"seconds": @(round(CFAbsoluteTimeGetCurrent() - item.created))};
    NSLog(@"iBox: AirPlay item finished: %@", gLast);
    [[IBAirPlayServer shared] logEvent:@"item finished" connection:nil extra:gLast];
    if (!replaced) {
        [self updateSnapshot:nil info:nil];
        [gMonitor invalidate];
        gMonitor = nil;
        if (next) {
            [self start:next];  // the sender's queue goes on (start: keeps gPrevious for after it)
        } else if ([how isEqualToString:@"photo"]) {
            // kept: it comes back after the pictures
        } else if (how || ended || item.failure) {
            [self scheduleRestore];
        } else {
            [self cancelRestore];  // Back on the remote is the user's choice: nothing comes back then
            gPrevious = nil;
        }
    }
}

+ (void)tick {
    IBAirPlayItem *item = gItem;
    if (!item) {
        [gMonitor invalidate];
        gMonitor = nil;
        return;
    }
    IBPlayer *p = [IBTV shared].player;
    NSDictionary *pi = [p playbackInfo];
    if (pi[@"media"] != item.media) return [self finish:item how:nil stopPlayer:NO];
    if (item.removedAt > 0 && CFAbsoluteTimeGetCurrent() - item.removedAt > 8) {
        return [self finish:item how:@"removed" stopPlayer:YES];  // removed and nothing inserted
    }
    if ([pi[@"ready"] boolValue]) {
        [self trackSeek:item info:pi];
        if (!item.announced) {
            item.announced = YES;
            double d = [pi[@"duration"] doubleValue];
            double start = item.startSeconds > 1 ? item.startSeconds : 0;  // IBPlayer seeks there itself when ready
            if (item.startFraction > 0 && d > 0) {
                start = item.startFraction * d;
                [p seekTo:start];
            }
            item.startFraction = 0;
            if (start > 0 && item.seekAt <= 0) {
                item.seekTarget = d > 0 ? MAX(0, MIN(start, d - 2)) : start;
                item.seekAt = CFAbsoluteTimeGetCurrent();
                item.landedTicks = 0;
            }
            if (item.startPaused && ![pi[@"paused"] boolValue]) [p togglePause];
            pi = [p playbackInfo];
            item.lastPaused = [pi[@"paused"] boolValue];
            SendState(item, item.lastPaused ? @"paused" : @"playing", nil, [self held:item info:pi]);
        } else if ([pi[@"paused"] boolValue] != item.lastPaused && item.removedAt == 0) {
            item.lastPaused = [pi[@"paused"] boolValue];  // paused / resumed with the TV remote
            SendState(item, item.lastPaused ? @"paused" : @"playing", nil, [self held:item info:pi]);
        }
        item.lastPosition = [pi[@"position"] doubleValue];
        if ([pi[@"duration"] doubleValue] > 0) item.lastDuration = [pi[@"duration"] doubleValue];
    }
    [self updateSnapshot:item info:pi];
}

+ (void)start:(IBAirPlayItem *)item {
    IBTV *tv = [IBTV shared];
    if (gItem) [self finish:gItem how:[gItem.sessionID isEqualToString:item.sessionID] ? @"replaced" : @"taken" stopPlayer:NO];
    else if (gRestorePending) [self cancelRestore];  // the sender moved on to another item: gPrevious waits for it
    else if (!gPrevious) gPrevious = [self savePrevious];  // kept across replacements (and photos): it comes back after the last one
    item.eventID = NextEventID(item.sessionID);
    item.created = CFAbsoluteTimeGetCurrent();

    IBMedia *m = [IBMedia mediaWithTitle:@"AirPlay" url:nil];
    NSString *host = item.fcup ? @"" : [NSURL URLWithString:item.url].host ?: @"";
    m.subtitle = item.client.length ? (host.length ? [NSString stringWithFormat:@"From %@ • %@", item.client, host]
                                                   : [NSString stringWithFormat:@"From %@", item.client]) : host;
    m.startAt = item.startSeconds;
    NSString *url = item.url, *sid = item.sessionID, *client = item.client;
    __weak IBAirPlayItem *weakItem = item;
    // fMP4 HLS (all of the YouTube app's, some web players'): remuxed to TS by iBox.
    void (^remux)(IBHLSFetch, IBResolveDone) = ^(IBHLSFetch fetch, IBResolveDone done) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSString *error = nil, *local = nil;
            @autoreleasepool { local = [IBAirPlayHLS prepare:url fetch:fetch label:client error:&error]; }
            dispatch_async(dispatch_get_main_queue(), ^{
                IBAirPlayItem *it = weakItem;
                if (local && (!it || gItem != it)) {  // the sender moved on meanwhile
                    [IBAirPlayHLS close:local];
                    return done(nil, @"stopped");
                }
                it.hlsURL = local;
                done(local, local ? nil : error);
            });
        });
    };
    // Otherwise the usual stream check first: an HLS master is judged by the variant the
    // proxy keeps, an MP4 by its sample description, so an undecodable video fails at
    // once with a readable reason instead of as sound without picture.
    BOOL fcup = item.fcup;
    m.resolver = ^(IBMedia *media, IBResolveDone done) {
        if (fcup) return remux(FCUPFetch(sid), done);
        [IBServices probeStream:url headers:nil done:^(IBStreamVerdict verdict, NSString *reason) {
            if (verdict == IBStreamPlayable) done(url, nil);
            else if (verdict == IBStreamIncompatible && [reason rangeOfString:@"fragmented-MP4"].location != NSNotFound) remux(nil, done);
            else done(nil, FailureMessage(verdict, reason));
        }];
    };
    m.onFail = ^(IBMedia *media, NSString *message) { weakItem.failure = message; };
    item.media = m;
    gItem = item;

    SendState(item, @"loading", nil, nil);
    [IBAirPlayPhoto stopDisplay];
    [tv cancelPrompt];  // the prompt panel would sit over the video
    [tv playMedia:m];   // releases the YouTube web view's decoder, closes overlays
    [self updateSnapshot:item info:nil];
    if (!gMonitor) gMonitor = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

// The phone closed the session's event channel and opened no other: it left without a
// /stop (iOS 27 does that when AirPlay is turned off on the phone, or after a pause in
// some apps). The video would otherwise sit paused on the TV for good.
+ (void)senderGone:(NSString *)sid {
    IBAirPlayItem *item = gItem;
    if (!item || ![item.sessionID isEqualToString:sid] || ChannelFor(sid)) return;
    NSLog(@"iBox: AirPlay sender left (session %@): stopping", sid);
    [[IBAirPlayServer shared] logEvent:@"sender left" connection:nil extra:@{@"uuid": item.uuid ?: @""}];
    [self finish:item how:@"sender left" stopPlayer:YES];
}

// The current item, if `req` may control it: same session, or a sender without one.
+ (IBAirPlayItem *)itemFor:(IBAirPlayRequest *)req {
    IBAirPlayItem *item = gItem;
    if (!item) return nil;
    NSString *sid = req.session.sessionID;
    return !sid || [sid isEqualToString:item.sessionID] ? item : nil;
}

/* ---------- request parsing ---------- */

static NSDictionary *ParseParameters(NSData *body) {  // "Key: value" lines (text/parameters)
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if (!text) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (k.length) d[k] = v;
    }
    return d.count ? d : nil;
}

static NSDictionary *PlayBody(IBAirPlayRequest *req, BOOL *legacy) {
    NSDictionary *d = IBDict([req plistBody]);
    if (d.count) return d;
    *legacy = YES;  // text/parameters: the 2012 senders, which send no uuid
    return ParseParameters(req.body);
}

// nil + *error when the body is not something to play.
static IBAirPlayItem *ItemFrom(NSDictionary *body, NSString *sid, BOOL uuidOptional, NSString *client, NSString **error) {
    NSString *url = [IBString(body[@"Content-Location"]) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!url.length) { *error = @"no Content-Location"; return nil; }
    NSString *uuid = IBString(body[@"uuid"]);
    if (!uuid.length) {
        if (!uuidOptional) { *error = @"no uuid"; return nil; }
        uuid = [[NSUUID UUID] UUIDString];
    }
    IBAirPlayItem *item = [IBAirPlayItem new];
    item.sessionID = sid;
    item.uuid = uuid;
    item.url = url;
    item.client = client ?: IBString(body[@"clientProcName"]);
    // Start-Position-Seconds: absolute (current iOS). Start-Position: a 0..1 fraction in
    // the old spec; senders such as pyatv put seconds there, so values above 1 are seconds.
    id seconds = body[@"Start-Position-Seconds"];
    if (seconds) {
        item.startSeconds = MAX(0, [seconds doubleValue]);
    } else if (body[@"Start-Position"]) {
        double v = [body[@"Start-Position"] doubleValue];
        if (v > 1) item.startSeconds = v;
        else if (v > 0) item.startFraction = v;
    }
    if (body[@"rate"] && [body[@"rate"] doubleValue] == 0) item.startPaused = YES;  // "paused start" (srcvers >= 220.68)
    return item;
}

static void Toast(NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{ [[IBTV shared] toast:message]; });
}

// Plays the item, or explains on the TV why it can't. nil = accepted.
+ (IBAirPlayResponse *)play:(IBAirPlayItem *)item {
    NSString *lower = [item.url lowercaseString];
    if ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"]) {
        NSLog(@"iBox: AirPlay play %@ (session %@, uuid %@, start %.1f)", item.url, item.sessionID, item.uuid, item.startSeconds);
        [[IBAirPlayServer shared] logEvent:@"play" connection:nil extra:@{@"url": item.url, @"uuid": item.uuid,
                                                                        @"start": @(item.startSeconds), @"fraction": @(item.startFraction)}];
        OnMain(^{ [self start:item]; return (id)nil; });
        return nil;
    }
    if ([lower hasPrefix:@"skd:"] || [lower hasPrefix:@"fps:"]) {
        Toast(@"AirPlay — This video is protected (DRM), so this TV box can't play it");
    } else if ([lower rangeOfString:@"/master.m3u8"].location != NSNotFound) {
        // mlhls://localhost/master.m3u8 (the YouTube app): the playlists only exist on the
        // phone and come over the reverse channel (FCUP); the segments are googlevideo fMP4.
        item.fcup = YES;
        NSLog(@"iBox: AirPlay play %@ via FCUP (session %@, uuid %@, start %.1f)", item.url, item.sessionID, item.uuid, item.startSeconds);
        [[IBAirPlayServer shared] logEvent:@"play" connection:nil extra:@{@"url": item.url, @"uuid": item.uuid, @"fcup": @YES,
                                                                        @"start": @(item.startSeconds)}];
        OnMain(^{ [self start:item]; return (id)nil; });
        return nil;
    } else {
        Toast([NSString stringWithFormat:@"AirPlay — Can't play this kind of address (%@)", [NSURL URLWithString:item.url].scheme ?: item.url]);
    }
    NSLog(@"iBox: AirPlay: refusing %@", item.url);
    return [IBAirPlayResponse status:400];
}

/* ---------- routes ---------- */

+ (void)installRoutes:(IBAirPlayServer *)server {
    // PTTH/1.0 upgrade: the socket becomes this session's event channel. The newest one
    // wins (some apps open a second session or re-open it; UxPlay's refusal crashes, #617).
    [server route:@"POST" path:@"/reverse" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        IBAirPlaySession *s = req.session ?: [server sessionForID:@"(no session)" create:YES];
        IBAirPlayEventChannel *ch = [IBAirPlayEventChannel new];
        ch.sessionID = s.sessionID;
        IBAirPlayResponse *resp = [IBAirPlayResponse status:101];
        resp.headers[@"Upgrade"] = @"PTTH/1.0";
        resp.headers[@"Connection"] = @"Upgrade";
        resp.takeover = ^(IBAirPlayConnection *c) {
            ch.connection = c;
            IBAirPlayEventChannel *old;
            @synchronized (s) {
                old = s.state[@"events"];
                s.state[@"events"] = ch;
            }
            if (old) {
                [server logEvent:@"reverse replaced" connection:old.connection extra:nil];
                old.replaced = YES;
                [old close];
            }
            [ch run];
            @synchronized (s) {
                if (s.state[@"events"] == ch) [s.state removeObjectForKey:@"events"];
            }
            if (!ch.replaced && !ch.stale) {
                // The phone hung up. A moment's grace: it may be re-opening the channel.
                NSString *sid = s.sessionID;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    [self senderGone:sid];
                });
            }
        };
        return resp;
    }];

    [server route:@"POST" path:@"/play" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        BOOL legacy = NO;
        NSDictionary *body = PlayBody(req, &legacy);
        if (!body) return [IBAirPlayResponse status:400];
        NSString *sid = req.session.sessionID;
        if (!sid.length) {
            // pyatv's AirPlay 1 path puts the session id in the body and sends no uuid.
            sid = IBString(body[@"X-Apple-Session-ID"]);
            legacy = YES;
            if (sid.length) [server sessionForID:sid create:YES];
        }
        if (!sid.length) return [IBAirPlayResponse status:400];
        NSString *error = nil;
        IBAirPlayItem *item = ItemFrom(body, sid, legacy, req.session.clientName ?: [req header:@"X-Apple-Client-Name"], &error);
        if (!item) {
            NSLog(@"iBox: AirPlay /play refused: %@", error);
            return [IBAirPlayResponse status:400];
        }
        return [self play:item] ?: [IBAirPlayResponse status:200];
    }];

    [server route:@"POST" path:@"/rate" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        double value = [req.query[@"value"] doubleValue];
        OnMain(^{
            IBAirPlayItem *item = [self itemFor:req];
            IBPlayer *p = [IBTV shared].player;
            NSDictionary *pi = [p playbackInfo];
            if (!item || pi[@"media"] != item.media) return (id)nil;
            if (![pi[@"ready"] boolValue]) {
                item.startPaused = value == 0;  // applied once ready
                return (id)nil;
            }
            BOOL paused = [pi[@"paused"] boolValue];
            if ((value > 0 && paused) || (value == 0 && !paused)) [p togglePause];
            pi = [p playbackInfo];
            item.lastPaused = [pi[@"paused"] boolValue];
            if (item.announced) SendState(item, item.lastPaused ? @"paused" : @"playing", nil, [self held:item info:pi]);
            [self updateSnapshot:item info:pi];
            return (id)nil;
        });
        return [IBAirPlayResponse status:200];
    }];

    [server route:@"POST" path:@"/scrub" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSString *position = req.query[@"position"];
        if (!position) return [IBAirPlayResponse status:400];
        double seconds = MAX(0, [position doubleValue]);
        OnMain(^{
            IBAirPlayItem *item = [self itemFor:req];
            IBPlayer *p = [IBTV shared].player;
            NSDictionary *pi = [p playbackInfo];
            if (!item || pi[@"media"] != item.media) return (id)nil;
            if (![pi[@"ready"] boolValue]) {
                item.media.startAt = seconds;  // the player seeks there once ready
                item.startFraction = 0;
                return (id)nil;
            }
            [p seekTo:seconds];
            double d = [pi[@"duration"] doubleValue];
            double target = d > 0 ? MAX(0, MIN(seconds, d - 2)) : seconds;  // where IBPlayer really seeks
            item.seekTarget = target;
            item.seekAt = CFAbsoluteTimeGetCurrent();
            item.landedTicks = 0;
            // The seek completes later: report the target. loading then playing (with
            // the clock) is what unsticks the sender's scrubber.
            NSMutableDictionary *after = [pi mutableCopy];
            after[@"position"] = @(target);
            SendState(item, @"loading", nil, nil);
            SendState(item, [pi[@"paused"] boolValue] ? @"paused" : @"playing", nil, after);
            item.lastPosition = target;
            [self updateSnapshot:item info:after];
            return (id)nil;
        });
        return [IBAirPlayResponse status:200];
    }];

    [server route:@"GET" path:@"/scrub" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSDictionary *snap = Snapshot();
        NSDictionary *info = snap[@"info"];
        NSString *text = [NSString stringWithFormat:@"duration: %f\nposition: %f\n",
                          [info[@"duration"] doubleValue], [info[@"position"] doubleValue]];
        return [IBAirPlayResponse data:[text dataUsingEncoding:NSUTF8StringEncoding] type:@"text/parameters"];
    }];

    [server route:@"POST" path:@"/stop" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        OnMain(^{
            [IBAirPlayPhoto stopDisplay];
            IBAirPlayItem *item = [self itemFor:req];
            if (item) [self finish:item how:@"sender" stopPlayer:YES];
            return (id)nil;
        });
        return [IBAirPlayResponse status:200];
    }];

    [server route:@"GET" path:@"/playback-info" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSDictionary *snap = Snapshot();
        NSString *sid = req.session.sessionID;
        if (!snap || (sid && ![sid isEqualToString:snap[@"sessionID"]])) {
            return [IBAirPlayResponse xmlPlist:@{@"readyToPlay": @NO}];  // nothing of this sender's plays
        }
        return [IBAirPlayResponse xmlPlist:snap[@"info"]];
    }];

    // Item properties the sender sets after /play. Only acknowledged: iBox plays one
    // item and stops at its end whatever actionAtItemEnd says.
    NSSet *knownProperties = [NSSet setWithArray:@[@"actionAtItemEnd", @"selectedMediaArray", @"forwardEndTime", @"reverseEndTime",
                                                   @"isInterestedInDateRange", @"interstitialEvents", @"textMarkupArray"]];
    [server route:@"PUT" path:@"/setProperty" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSString *name = [[req.queryString componentsSeparatedByString:@"="][0] componentsSeparatedByString:@"&"][0];
        if (![knownProperties containsObject:name]) return [IBAirPlayResponse status:200];
        return [IBAirPlayResponse xmlPlist:@{@"errorCode": @0}];
    }];

    [server route:@"POST" path:@"/getProperty" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse status:200];  // as UxPlay (playbackAccessLog / playbackErrorLog)
    }];

    [server route:@"POST" path:@"/action" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSDictionary *action = IBDict([req plistBody]);
        NSString *type = IBString(action[@"type"]);
        NSDictionary *params = IBDict(action[@"params"]);
        if ([type isEqualToString:@"playlistRemove"]) {
            // VK and others switch videos with remove + insert (#629): pause, and stop
            // only if no insert follows. Only for the item playing: a sender that inserts
            // the new one first, or removes a queued one, must not stop the video on screen.
            NSString *removed = IBString(IBDict(params[@"item"])[@"uuid"]);
            OnMain(^{
                IBAirPlayItem *item = [self itemFor:req];
                if (!item) return (id)nil;
                if (removed.length && ![removed isEqualToString:item.uuid]) {
                    NSLog(@"iBox: AirPlay playlistRemove of %@, not the item playing (%@): ignored", removed, item.uuid);
                    return (id)nil;
                }
                if (item.next) {
                    [self start:item.next];  // as AVQueuePlayer: removing the current item plays the next
                    return (id)nil;
                }
                item.removedAt = CFAbsoluteTimeGetCurrent();
                IBPlayer *p = [IBTV shared].player;
                NSDictionary *pi = [p playbackInfo];
                if (pi[@"media"] == item.media && ![pi[@"paused"] boolValue] && [pi[@"ready"] boolValue]) [p togglePause];
                item.lastPaused = YES;
                return (id)nil;
            });
            return [IBAirPlayResponse status:200];  // also for an item that already ended
        }
        if ([type isEqualToString:@"playlistInsert"]) {
            NSDictionary *entry = IBDict(params[@"item"]);
            NSString *sid = req.session.sessionID ?: IBString(entry[@"X-Apple-Session-ID"]);
            if (!sid.length) return [IBAirPlayResponse status:400];
            NSString *error = nil;
            IBAirPlayItem *item = ItemFrom(entry, sid, YES, req.session.clientName, &error);
            if (!item) {
                NSLog(@"iBox: AirPlay playlistInsert refused: %@", error);
                return [IBAirPlayResponse status:400];
            }
            // "afterItem" = the item playing: it goes in the queue (Jellyfin sends /play and
            // at once the next item this way). After a playlistRemove, or after nothing
            // known, it plays now (VK switches videos with remove + insert, #629).
            NSString *after = IBString(IBDict(params[@"afterItem"])[@"uuid"]);
            BOOL queued = after.length && [OnMain(^{
                IBAirPlayItem *cur = [self itemFor:req];
                if (!cur || ![after isEqualToString:cur.uuid] || cur.removedAt > 0 || cur.failure) return (id)@NO;
                cur.next = item;
                return (id)@YES;
            }) boolValue];
            if (queued) {
                [server logEvent:@"queued" connection:nil extra:@{@"uuid": item.uuid, @"after": after}];
                return [IBAirPlayResponse status:200];
            }
            return [self play:item] ?: [IBAirPlayResponse status:200];
        }
        if ([type isEqualToString:@"unhandledURLResponse"]) {
            // The phone's answer to an FCUP request (any socket of the session).
            BOOL waited = [IBAirPlayHLS fcupResponse:params sessionID:req.session.sessionID];
            if (!waited) NSLog(@"iBox: AirPlay FCUP answer %@ for no pending request", params[@"FCUP_Response_RequestID"]);
            return [IBAirPlayResponse status:200];
        }
        NSLog(@"iBox: AirPlay /action %@ not handled", type);  // in the trace
        return [IBAirPlayResponse status:200];
    }];
}

/* ---------- photos ---------- */

+ (void)photoWillShow {
    [self cancelRestore];  // a /stop just before the picture: what played before waits for the pictures
    if (gItem) [self finish:gItem how:@"photo" stopPlayer:YES];
    else if (!gPrevious) gPrevious = [self savePrevious];
}

+ (void)photoClosedByUser:(BOOL)byUser {
    if (gItem) return;  // a video replaced the picture: gPrevious waits for it
    if (byUser) {
        [self cancelRestore];
        gPrevious = nil;
    } else {
        [self scheduleRestore];
    }
}

+ (NSDictionary *)debugState {
    return OnMain(^{
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        IBAirPlayItem *item = gItem;
        if (item) {
            d[@"item"] = @{@"session": item.sessionID ?: @"", @"uuid": item.uuid ?: @"", @"url": item.url ?: @"",
                           @"client": item.client ?: @"", @"eventID": @(item.eventID), @"announced": @(item.announced),
                           @"paused": @(item.lastPaused), @"position": @(item.lastPosition), @"duration": @(item.lastDuration),
                           @"startSeconds": @(item.startSeconds), @"startFraction": @(item.startFraction),
                           @"removedAt": @(item.removedAt), @"failure": item.failure ?: @"",
                           @"fcup": @(item.fcup), @"hlsURL": item.hlsURL ?: @"",
                           @"age": @(round(CFAbsoluteTimeGetCurrent() - item.created))};
        }
        if (gPrevious) d[@"previous"] = gPrevious[@"title"] ?: @"";
        if (gRestorePending) d[@"restorePending"] = @YES;
        if (gLast) d[@"last"] = gLast;
        NSMutableArray *channels = [NSMutableArray array];
        for (IBAirPlaySession *s in [[IBAirPlayServer shared] sessions]) {
            IBAirPlayEventChannel *ch;
            @synchronized (s) { ch = s.state[@"events"]; }
            if (ch) [channels addObject:@{@"session": s.sessionID ?: @"", @"sock": @(ch.connection.socketId),
                                          @"sent": @(ch.sent), @"answered": @(ch.answered), @"closed": @(ch.closed)}];
        }
        d[@"reverse"] = channels;
        d[@"snapshot"] = Snapshot() ?: [NSNull null];
        d[@"hls"] = [IBAirPlayHLS debugState];
        return d;
    });
}

@end

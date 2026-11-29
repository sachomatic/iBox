#import "IBAirPlayHLS.h"
#import "IBRemux.h"
#import "IBHTTP.h"
#import "IBServices.h"
#include <math.h>
#include <sys/resource.h>

// The User-Agent every third-party receiver announces in FCUP (UxPlay fcup_request.h,
// apsdk, javaap), byte for byte, closing parenthesis missing included: the only value
// known to work inside FCUP_Response_Headers. The playlists and googlevideo URLs are
// made for an Apple TV's CoreMedia; iBox's own fetches send the well-formed string.
static NSString *const kFCUPAgent = @"AppleCoreMedia/1.0.0.11B554a (Apple TV; U; CPU OS 7_0_4 like Mac OS X; en_us";
static NSString *const kAgent = @"AppleCoreMedia/1.0.0.11B554a (Apple TV; U; CPU OS 7_0_4 like Mac OS X; en_us)";
// Fetches are buffered whole, on a 512 MB phone: a server that ignores Range would
// otherwise send a whole multi-GB file (one big .mp4 with EXT-X-BYTERANGE) per segment.
static const unsigned long long kMaxPart = 16 * 1024 * 1024;    // a 6 s 720p fragment is ~1-4 MB
static const unsigned long long kMaxPlaylist = 4 * 1024 * 1024;
static const long long kMaxBandwidth = 5500000;  // as the proxy's single-variant pick
static const double kMaxPixelRate = 1280.0 * 720.0 * 30.0 * 1.05;  // the A4 decodes 720p30, not 540p60

/* ================= playlists ================= */

static NSString *Attr(NSString *line, NSString *name) {
    NSString *pattern = [NSString stringWithFormat:@"(?<=[:,])%@=(\"[^\"]*\"|[^,]*)", name];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
    if (!m) return nil;
    NSString *v = [line substringWithRange:[m rangeAtIndex:1]];
    return [v stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\""]];
}

static NSArray *Lines(NSString *text) {
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (l.length) [out addObject:l];
    }
    return out;
}

static NSString *Absolute(NSString *uri, NSString *base) {
    if ([uri rangeOfString:@"://"].location != NSNotFound) return uri;
    NSURL *b = [NSURL URLWithString:base];
    return [NSURL URLWithString:uri relativeToURL:b].absoluteString ?: uri;
}

// "#YT-EXT-CONDENSED-URL:BASE-URI="https://…/index.m3u8",PARAMS="govp,gosq",PREFIX="s/""
// shortens every segment line: "s/slices%3D0-219,97414-1049792/1" stands for
// BASE-URI/govp/slices%3D0-219,97414-1049792/gosq/1 (one value per PARAMS name, separated
// by '/'; the last value takes the rest of the line). Expanded here so the playlist
// reads like any other.
static NSString *ExpandOne(NSString *rest, NSString *base, NSArray *names) {
    NSMutableArray *values = [NSMutableArray array];
    NSString *r = rest;
    for (NSUInteger i = 0; i < names.count; i++) {
        if (i + 1 == names.count) { [values addObject:r]; break; }
        NSRange slash = [r rangeOfString:@"/"];
        if (slash.location == NSNotFound) return nil;
        [values addObject:[r substringToIndex:slash.location]];
        r = [r substringFromIndex:slash.location + 1];
    }
    if (values.count != names.count) return nil;
    NSMutableString *url = [base mutableCopy];
    while ([url hasSuffix:@"/"]) [url deleteCharactersInRange:NSMakeRange(url.length - 1, 1)];
    for (NSUInteger i = 0; i < names.count; i++) [url appendFormat:@"/%@/%@", names[i], values[i]];
    return url;
}

static NSString *ExpandCondensed(NSString *text) {
    NSArray *lines = Lines(text);
    NSString *base = nil, *params = nil, *prefix = nil;
    for (NSString *l in lines) {
        if (![l hasPrefix:@"#YT-EXT-CONDENSED-URL:"]) continue;
        base = Attr(l, @"BASE-URI");
        params = Attr(l, @"PARAMS");
        prefix = Attr(l, @"PREFIX");
        break;
    }
    if (!base.length || !params.length || !prefix.length) return text;
    NSArray *names = [params componentsSeparatedByString:@","];
    NSMutableString *out = [NSMutableString string];
    for (NSString *l in lines) {
        if ([l hasPrefix:@"#YT-EXT-CONDENSED-URL:"]) continue;
        NSString *line = l;
        if (![l hasPrefix:@"#"] && [l hasPrefix:prefix]) {
            line = ExpandOne([l substringFromIndex:prefix.length], base, names) ?: l;
        } else if ([l hasPrefix:@"#"]) {
            NSString *uri = Attr(l, @"URI");
            if ([uri hasPrefix:prefix]) {
                NSString *full = ExpandOne([uri substringFromIndex:prefix.length], base, names);
                if (full) line = [l stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"URI=\"%@\"", uri]
                                                              withString:[NSString stringWithFormat:@"URI=\"%@\"", full]];
            }
        }
        [out appendFormat:@"%@\n", line];
    }
    return out;
}

@interface IBHLSPart : NSObject  // a segment, or an init segment (EXT-X-MAP)
@property (nonatomic, copy) NSString *url;
@property (nonatomic) long long offset, length;  // byte range, offset -1 = whole resource
@property (nonatomic) double start, duration;     // playlist time
@property (nonatomic) NSInteger map;              // index of its init segment
@property (nonatomic) BOOL discontinuity;
@end
@implementation IBHLSPart
@end

@interface IBHLSMedia : NSObject
@property (nonatomic, strong) NSMutableArray *segments, *maps;  // IBHLSPart
@property (nonatomic) BOOL endList, encrypted;
@property (nonatomic) double total;
@end
@implementation IBHLSMedia
@end

static void ParseRange(NSString *spec, long long *length, long long *offset) {  // "n[@o]"
    NSArray *p = [spec componentsSeparatedByString:@"@"];
    *length = [p[0] longLongValue];
    if (p.count > 1) *offset = [p[1] longLongValue];
}

static IBHLSMedia *ParseMedia(NSString *text, NSString *base) {
    IBHLSMedia *m = [IBHLSMedia new];
    m.segments = [NSMutableArray array];
    m.maps = [NSMutableArray array];
    double pendingDuration = -1, t = 0;
    long long rangeLength = -1, rangeOffset = -1;
    BOOL disc = NO;
    NSMutableDictionary *ends = [NSMutableDictionary dictionary];  // url -> end of its last byte range
    for (NSString *l in Lines(text)) {
        if ([l hasPrefix:@"#EXTINF:"]) {
            pendingDuration = [[l substringFromIndex:8] doubleValue];
        } else if ([l hasPrefix:@"#EXT-X-BYTERANGE:"]) {
            rangeOffset = -2;  // -2: continues after the previous range of the same resource
            ParseRange([l substringFromIndex:17], &rangeLength, &rangeOffset);
        } else if ([l hasPrefix:@"#EXT-X-MAP:"]) {
            IBHLSPart *map = [IBHLSPart new];
            map.url = Absolute(Attr(l, @"URI") ?: @"", base);
            map.offset = -1;
            NSString *br = Attr(l, @"BYTERANGE");
            if (br) {
                long long len = -1, off = 0;
                ParseRange(br, &len, &off);
                map.length = len;
                map.offset = off;
            }
            [m.maps addObject:map];
        } else if ([l hasPrefix:@"#EXT-X-KEY:"]) {
            if (![[Attr(l, @"METHOD") uppercaseString] isEqualToString:@"NONE"]) m.encrypted = YES;
        } else if ([l hasPrefix:@"#EXT-X-ENDLIST"]) {
            m.endList = YES;
        } else if ([l hasPrefix:@"#EXT-X-DISCONTINUITY"] && ![l hasPrefix:@"#EXT-X-DISCONTINUITY-SEQUENCE"]) {
            disc = YES;
        } else if (![l hasPrefix:@"#"]) {
            IBHLSPart *s = [IBHLSPart new];
            s.url = Absolute(l, base);
            s.duration = MAX(0, pendingDuration);
            s.start = t;
            s.map = (NSInteger)m.maps.count - 1;
            s.discontinuity = disc;
            s.offset = -1;
            if (rangeLength >= 0) {
                s.length = rangeLength;
                s.offset = rangeOffset >= 0 ? rangeOffset : [ends[s.url] longLongValue];
                ends[s.url] = @(s.offset + s.length);
            }
            t += s.duration;
            [m.segments addObject:s];
            pendingDuration = -1;
            rangeLength = rangeOffset = -1;
            disc = NO;
        }
    }
    m.total = t;
    return m;
}

// Variant / rendition choice: the best H.264 the A4 decodes, and its audio.
static NSDictionary *ChooseVariant(NSString *master, NSString *base, NSString **error) {
    NSArray *lines = Lines(master);
    NSMutableArray *variants = [NSMutableArray array];
    NSMutableArray *rejected = [NSMutableArray array];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *l = lines[i];
        if (![l hasPrefix:@"#EXT-X-STREAM-INF"]) continue;
        NSString *uri = nil;
        for (NSUInteger j = i + 1; j < lines.count && !uri; j++) if (![lines[j] hasPrefix:@"#"]) uri = lines[j];
        if (!uri) continue;
        NSString *codecs = [Attr(l, @"CODECS") lowercaseString] ?: @"";
        NSArray *wh = [Attr(l, @"RESOLUTION") componentsSeparatedByString:@"x"];
        int w = wh.count == 2 ? [wh[0] intValue] : 0, h = wh.count == 2 ? [wh[1] intValue] : 0;
        double fps = [Attr(l, @"FRAME-RATE") doubleValue];
        NSString *problem = IBVariantProblem(l);
        if (!problem && codecs.length && [codecs rangeOfString:@"avc1"].location == NSNotFound && [codecs rangeOfString:@"avc3"].location == NSNotFound) {
            problem = h ? @"not H.264" : @"no video";
        }
        if (!problem && w * h * (fps > 0 ? fps : 30) > kMaxPixelRate) problem = [NSString stringWithFormat:@"%dp at %.0f fps", h, fps];
        if (problem) {
            [rejected addObject:problem];
            continue;
        }
        // The average rate when given: packagers put short peaks (8x the average for
        // Shaka's) in BANDWIDTH, which would push the pick down to 144p.
        long long bw = [Attr(l, @"AVERAGE-BANDWIDTH") longLongValue] ?: [Attr(l, @"BANDWIDTH") longLongValue];
        [variants addObject:@{@"line": l, @"uri": Absolute(uri, base), @"height": @(h), @"width": @(w),
                              @"bw": @(bw), @"audio": Attr(l, @"AUDIO") ?: @"",
                              @"codecs": codecs}];
    }
    if (!variants.count) {
        NSString *what = rejected.count ? [[[NSOrderedSet orderedSetWithArray:rejected] array] componentsJoinedByString:@", "] : @"no video";
        *error = [NSString stringWithFormat:@"This video's format can't be played on this TV box (%@)", what];
        return nil;
    }
    NSArray *byQuality = [variants sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"height" ascending:NO],
                                                                 [NSSortDescriptor sortDescriptorWithKey:@"bw" ascending:NO]]];
    NSDictionary *pick = nil;
    for (NSDictionary *v in byQuality) if ([v[@"bw"] longLongValue] <= kMaxBandwidth) { pick = v; break; }
    if (!pick) pick = [variants sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"bw" ascending:YES]]].firstObject;

    // Audio: the variant's group. A rendition without URI means the audio is in the
    // video segments. Otherwise the default one, preferring the original language
    // (YouTube marks dubbed tracks), else the first.
    NSMutableDictionary *out = [pick mutableCopy];
    NSString *group = pick[@"audio"];
    if (group.length) {
        NSMutableArray *renditions = [NSMutableArray array];
        BOOL muxed = NO;
        for (NSString *l in lines) {
            if (![l hasPrefix:@"#EXT-X-MEDIA:"] || ![Attr(l, @"TYPE") isEqualToString:@"AUDIO"] || ![Attr(l, @"GROUP-ID") isEqualToString:group]) continue;
            if (!Attr(l, @"URI")) muxed = YES;
            else [renditions addObject:l];
        }
        NSString *chosen = nil;
        if (!muxed && renditions.count) {
            NSArray *defaults = [renditions filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *l, NSDictionary *b) {
                return [Attr(l, @"DEFAULT") isEqualToString:@"YES"];
            }]];
            NSArray *pool = defaults.count ? defaults : renditions;
            for (NSString *l in pool) {
                if ([[l lowercaseString] rangeOfString:@"original"].location != NSNotFound) { chosen = l; break; }
            }
            chosen = chosen ?: pool.firstObject;
        }
        if (chosen) {
            out[@"audioLine"] = chosen;
            out[@"audioURI"] = Absolute(Attr(chosen, @"URI"), base);
        }
    }
    return out;
}

/* ================= streams ================= */

@interface IBHLSStream : NSObject
@property (nonatomic, copy) NSString *sid, *source, *label;
@property (nonatomic, copy) IBHLSFetch fetch;
@property (nonatomic, strong) NSDictionary *variant;
@property (nonatomic, strong) IBHLSMedia *video, *audio;      // audio nil: muxed or none
@property (nonatomic, strong) NSMutableDictionary *inits;     // "v<map>"/"a<map>" -> tracks
@property (nonatomic, strong) NSMutableDictionary *built;     // segment index -> TS
@property (nonatomic, strong) NSMutableDictionary *audioCache; // audio segment index -> samples
@property (nonatomic, strong) NSLock *buildLock;
@property (nonatomic, strong) NSMutableArray *log;
@property (nonatomic, copy) NSString *playlist;
@property (nonatomic) double audioOffset;   // audio pts - audio playlist time
@property (nonatomic) BOOL haveAudioOffset;
@property (nonatomic) NSTimeInterval created;
@property (nonatomic) unsigned long long fetched;  // bytes from the network
@property (nonatomic) NSUInteger segmentsBuilt, requests;
@property (nonatomic) int lastBuildMs;
@property (nonatomic) BOOL closed;
@end

@implementation IBHLSStream
- (void)note:(NSString *)line {
    NSLog(@"iBox: AirPlay HLS %@: %@", self.sid, line);
    @synchronized (self) {
        [self.log addObject:[NSString stringWithFormat:@"%.1f %@", CFAbsoluteTimeGetCurrent() - self.created, line]];
        if (self.log.count > 80) [self.log removeObjectAtIndex:0];
    }
}
@end

static NSMutableDictionary *gStreams;   // sid -> stream
static NSMutableArray *gOrder;
static IBHLSStream *gClosed;            // the last stream closed (debug only; caches freed)

static IBHLSStream *StreamFor(NSString *sid) {
    @synchronized ([IBHLSStream class]) { return gStreams[sid]; }
}

// GET with a size cap. With a byte range (offset >= 0, length > 0) and a server that
// ignores it (200, the whole resource), only the wanted bytes are kept and the
// transfer stops right after them. *tooBig: the cap was hit (nil returned).
static IBHTTPResponse *CappedGet(NSString *url, NSDictionary *headers, long long offset, long long length,
                                 unsigned long long cap, unsigned long long *network, BOOL *tooBig, NSError **error) {
    BOOL ranged = offset >= 0 && length > 0;
    __block NSInteger status = 0;
    __block unsigned long long seen = 0;  // body bytes received
    __block BOOL over = NO;
    NSMutableData *body = [NSMutableData data];
    IBHTTPResponse *r = [IBHTTP syncRequest:url method:@"GET" headers:headers body:nil onHeaders:^BOOL(IBHTTPResponse *resp) {
        status = resp.status;
        return resp.status < 300;  // an error page is not worth reading
    } onData:^BOOL(const void *bytes, size_t n) {
        unsigned long long from = seen;
        seen += n;
        if (ranged && status == 200) {
            // Range ignored: keep [offset, offset+length) of the whole resource.
            unsigned long long lo = (unsigned long long)offset, hi = lo + (unsigned long long)length;
            unsigned long long a = MAX(from, lo), b = MIN(seen, hi);
            if (b > a) [body appendBytes:(const char *)bytes + (a - from) length:(NSUInteger)(b - a)];
            return seen < hi;
        }
        if (body.length + n > cap) {
            over = YES;
            return NO;
        }
        [body appendBytes:bytes length:n];
        return YES;
    } error:error];
    if (network) *network += seen;
    if (tooBig) *tooBig = over;
    if (!r || over) return over ? nil : r;
    r.body = body;
    return r;
}

// A segment or init segment from the network (byte range when the playlist has one).
static NSData *FetchPart(IBHLSStream *s, IBHLSPart *p, NSString **error) {
    for (int attempt = 0; attempt < 2; attempt++) {
        NSMutableDictionary *h = [@{@"User-Agent": kAgent} mutableCopy];
        if (p.offset >= 0 && p.length > 0) h[@"Range"] = [NSString stringWithFormat:@"bytes=%lld-%lld", p.offset, p.offset + p.length - 1];
        NSError *e = nil;
        BOOL tooBig = NO;
        unsigned long long network = 0;
        IBHTTPResponse *r = CappedGet(p.url, h, p.offset, p.length, kMaxPart, &network, &tooBig, &e);
        @synchronized (s) { s.fetched += network; }
        if (tooBig) {
            *error = [NSString stringWithFormat:@"a segment is larger than %llu MB", kMaxPart >> 20];
            break;  // won't get better
        }
        if (r && r.status < 300 && r.body.length) return r.body;
        *error = r ? [NSString stringWithFormat:@"HTTP %ld", (long)r.status] : (e.localizedDescription ?: @"no response");
        if (r.status == 403 || r.status == 404 || r.status == 410) break;  // won't get better
    }
    return nil;
}

static IBMSETrack *TrackOfKind(NSArray *tracks, BOOL video) {
    for (IBMSETrack *t in tracks) if (video ? t->video : t->audio) return t;
    return nil;
}

// The tracks of init segment `map` of the video ("v") or audio ("a") playlist.
static NSArray *InitTracks(IBHLSStream *s, BOOL video, NSInteger map, NSString **error) {
    NSString *key = [NSString stringWithFormat:@"%@%ld", video ? @"v" : @"a", (long)map];
    @synchronized (s) {
        if (s.inits[key]) return s.inits[key];
    }
    IBHLSMedia *m = video ? s.video : s.audio;
    if (map < 0 || map >= (NSInteger)m.maps.count) { *error = @"no init segment (EXT-X-MAP)"; return nil; }
    NSData *data = FetchPart(s, m.maps[map], error);
    if (!data) return nil;
    NSArray *tracks = IBRemuxTracksFromInit(data);
    if (!tracks.count) { *error = @"unreadable init segment"; return nil; }
    @synchronized (s) { s.inits[key] = tracks; }
    for (IBMSETrack *t in tracks) {
        [s note:[NSString stringWithFormat:@"init %@: track %u %@ %@ timescale %u%@", key, t->trackId, t->video ? @"video" : @"audio",
                 t.codec ?: @"?", t->timescale, t->audio ? [NSString stringWithFormat:@" aac %d/%d/%d", t->aacObject, t->aacFreq, t->aacChannels] : @""]];
    }
    return tracks;
}

static NSArray *AudioSegmentSamples(IBHLSStream *s, NSInteger j, NSString **error) {
    @synchronized (s) {
        if (s.audioCache[@(j)]) return s.audioCache[@(j)];
    }
    IBHLSPart *p = s.audio.segments[j];
    IBMSETrack *a = TrackOfKind(InitTracks(s, NO, p.map, error), NO);
    if (!a) { if (!*error) *error = @"the audio rendition has no audio track"; return nil; }
    NSData *data = FetchPart(s, p, error);
    if (!data) return nil;
    NSArray *samples = IBRemuxSamples(a, data);
    @synchronized (s) {
        if (s.closed) return samples;  // not cached: the stream was stopped meanwhile
        if (samples.count) {
            // Learn how the audio's timestamps relate to its playlist time, to find the
            // segments covering a stretch of video.
            IBMSESample *first = samples.firstObject;
            s.audioOffset = first->pts - p.start;
            s.haveAudioOffset = YES;
        }
        s.audioCache[@(j)] = samples;
        while (s.audioCache.count > 4) {  // keep the neighbours of j
            NSNumber *far = nil;
            for (NSNumber *k in s.audioCache) if (!far || labs(k.integerValue - j) > labs(far.integerValue - j)) far = k;
            [s.audioCache removeObjectForKey:far];
        }
    }
    return samples;
}

static NSData *BuildSegment(IBHLSStream *s, NSInteger k, NSString **error) {
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    IBHLSPart *seg = s.video.segments[k];
    NSArray *vTracks = InitTracks(s, YES, seg.map, error);
    IBMSETrack *v = TrackOfKind(vTracks, YES);
    if (!v) { if (!*error) *error = @"no video track"; return nil; }
    NSData *data = FetchPart(s, seg, error);
    if (!data) return nil;
    NSArray *video = IBRemuxSamples(v, data);
    if (!video.count) { *error = [NSString stringWithFormat:@"segment %ld has no video frames (%lu bytes)", (long)k, (unsigned long)data.length]; return nil; }
    IBMSESample *first = video.firstObject, *last = video.lastObject;
    double minPTS = first->pts;
    for (IBMSESample *x in video) minPTS = MIN(minPTS, x->pts);
    double from = minPTS, to = minPTS + (last->dts + last->dur - first->dts);

    IBMSETrack *a = nil;
    NSMutableArray *audio = [NSMutableArray array];
    if (s.audio) {
        double offset;
        @synchronized (s) { offset = s.haveAudioOffset ? s.audioOffset : minPTS - seg.start; }
        double lo = from - offset - 0.5, hi = to - offset + 0.5;
        NSString *aerr = nil;
        for (NSInteger j = 0; j < (NSInteger)s.audio.segments.count; j++) {
            IBHLSPart *p = s.audio.segments[j];
            if (p.start + p.duration < lo || p.start > hi) continue;
            NSArray *samples = AudioSegmentSamples(s, j, &aerr);
            if (!samples) { [s note:[NSString stringWithFormat:@"audio segment %ld: %@", (long)j, aerr]]; continue; }
            [audio addObjectsFromArray:samples];
        }
        // The audio format for the TS (ADTS headers, silence): the rendition's first init.
        a = TrackOfKind(InitTracks(s, NO, [(IBHLSPart *)s.audio.segments.firstObject map], &aerr), NO);
        if (!a) [audio removeAllObjects];  // a malformed playlist (first segment before its map): no format to write them with
    } else {
        a = TrackOfKind(vTracks, NO);  // muxed: the audio traf of the same fragments
        if (a) [audio addObjectsFromArray:IBRemuxSamples(a, data)];
    }
    data = nil;
    if (a) {
        // Each TS segment gets the audio of its own stretch of picture; the first one
        // also what comes before (priming), with silence when the sound starts late.
        double aFrom = k == 0 ? -1e9 : from;
        NSIndexSet *keep = [audio indexesOfObjectsPassingTest:^BOOL(IBMSESample *x, NSUInteger i, BOOL *stop) {
            return x->pts >= aFrom - 0.0005 && x->pts < to - 0.0005;
        }];
        NSMutableArray *kept = [[audio objectsAtIndexes:keep] mutableCopy];
        [kept sortUsingComparator:^NSComparisonResult(IBMSESample *x, IBMSESample *y) {
            return x->pts < y->pts ? NSOrderedAscending : x->pts > y->pts ? NSOrderedDescending : NSOrderedSame;
        }];
        // Overlapping renditions segments (or a refetch) could repeat frames.
        NSMutableArray *unique = [NSMutableArray arrayWithCapacity:kept.count];
        for (IBMSESample *x in kept) {
            IBMSESample *prev = unique.lastObject;
            if (prev && x->pts - prev->pts < prev->dur * 0.5) continue;
            [unique addObject:x];
        }
        double audioStart = unique.count ? ((IBMSESample *)unique[0])->pts : to;
        if (audioStart > from + 0.05 && (k == 0 || !unique.count)) {
            NSArray *pad = IBRemuxSilence(a, from, MIN(audioStart, to));
            [unique insertObjects:pad atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, pad.count)]];
        }
        audio = unique;
    }
    NSData *ts = IBRemuxWriteTS(v, video, a, audio);
    int ms = (int)((CFAbsoluteTimeGetCurrent() - t0) * 1000);
    @synchronized (s) {
        s.segmentsBuilt++;
        s.lastBuildMs = ms;
    }
    [s note:[NSString stringWithFormat:@"seg%ld: video %.2f-%.2f (%lu frames), audio %lu frames, %lu KB, %d ms", (long)k, from, to,
             (unsigned long)video.count, (unsigned long)audio.count, (unsigned long)ts.length / 1024, ms]];
    return ts;
}

static NSData *Cached(IBHLSStream *s, NSInteger k) {
    @synchronized (s) { return s.built[@(k)]; }
}

static void Store(IBHLSStream *s, NSInteger k, NSData *ts) {
    @synchronized (s) {
        if (s.closed) return;  // a build that finished after Stop: its memory goes now
        s.built[@(k)] = ts;
        while (s.built.count > 2) {  // the segment being read and the next one
            NSNumber *far = nil;
            for (NSNumber *n in s.built) if (!far || labs(n.integerValue - k) > labs(far.integerValue - k) ||
                                             (labs(n.integerValue - k) == labs(far.integerValue - k) && n.integerValue < far.integerValue)) far = n;
            [s.built removeObjectForKey:far];
        }
    }
}

static NSData *Segment(IBHLSStream *s, NSInteger k, NSString **error) {
    NSData *ts = Cached(s, k);
    if (ts) return ts;
    [s.buildLock lock];
    ts = Cached(s, k);
    if (!ts && !s.closed) {
        @try {
            ts = BuildSegment(s, k, error);
        } @catch (NSException *e) {
            *error = e.reason;
        }
        if (ts) Store(s, k, ts);
    }
    [s.buildLock unlock];
    return ts;
}

// While AVPlayer plays segment k, the next one is fetched and remuxed (skipped when a
// build is already running: a seek, or AVPlayer reading ahead itself).
static void Prefetch(IBHLSStream *s, NSInteger k) {
    if (k >= (NSInteger)s.video.segments.count || Cached(s, k)) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        if (![s.buildLock tryLock]) return;
        if (!Cached(s, k) && !s.closed) {
            NSString *error = nil;
            NSData *ts = nil;
            @try {
                ts = BuildSegment(s, k, &error);
            } @catch (NSException *e) {
                error = e.reason;
            }
            if (ts) Store(s, k, ts);
            else [s note:[NSString stringWithFormat:@"prefetch seg%ld failed: %@", (long)k, error]];
        }
        [s.buildLock unlock];
    });
}

static NSString *LocalPlaylist(IBHLSMedia *m) {
    double longest = 1;
    for (IBHLSPart *p in m.segments) longest = MAX(longest, p.duration);
    // Version 3 (decimal EXTINF), no byte ranges, no map: what iOS 6 plays.
    NSMutableString *out = [NSMutableString stringWithFormat:@"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:%d\n"
                            "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n", (int)ceil(longest - 0.001)];
    NSInteger k = 0;
    for (IBHLSPart *p in m.segments) {
        if (p.discontinuity && k > 0) [out appendString:@"#EXT-X-DISCONTINUITY\n"];
        [out appendFormat:@"#EXTINF:%.3f,\nseg%ld.ts\n", MAX(0.1, p.duration), (long)k++];
    }
    [out appendString:@"#EXT-X-ENDLIST\n"];
    return out;
}

/* ================= FCUP ================= */

static NSCondition *gFCUPCond;
static NSMutableArray *gFCUPPending;  // {sid, rid, url, done, data, status}

@implementation IBAirPlayHLS

+ (void)initialize {
    if (self != [IBAirPlayHLS class]) return;
    gFCUPCond = [NSCondition new];
    gFCUPPending = [NSMutableArray array];
    gStreams = [NSMutableDictionary dictionary];
    gOrder = [NSMutableArray array];
}

+ (NSString *)expandCondensed:(NSString *)playlist {
    return ExpandCondensed(playlist);
}

+ (NSString *)fcupFetch:(NSString *)url sessionID:(NSString *)sid requestID:(int)requestID
                   send:(BOOL (^)(NSDictionary *))send error:(NSString **)error {
    // As every receiver that works with the YouTube app sends it (UxPlay fcup_request.h,
    // apsdk): sessionID 1, ClientInfo 1, ClientRef 40030004.
    NSDictionary *event = @{@"sessionID": @1, @"type": @"unhandledURLRequest",
                            @"request": @{@"FCUP_Response_ClientInfo": @1, @"FCUP_Response_ClientRef": @40030004,
                                          @"FCUP_Response_RequestID": @(requestID), @"FCUP_Response_URL": url, @"sessionID": @1,
                                          @"FCUP_Response_Headers": @{@"X-Playback-Session-Id": sid ?: @"", @"User-Agent": kFCUPAgent}}};
    NSMutableDictionary *pending = [@{@"sid": sid ?: @"", @"rid": @(requestID), @"url": url, @"done": @NO} mutableCopy];
    [gFCUPCond lock];
    [gFCUPPending addObject:pending];
    [gFCUPCond unlock];
    BOOL sent = send(event);
    [gFCUPCond lock];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:sent ? 30 : 0];
    while (sent && ![pending[@"done"] boolValue]) {
        if (![gFCUPCond waitUntilDate:limit]) break;
    }
    [gFCUPCond unlock];
    [gFCUPCond lock];
    [gFCUPPending removeObject:pending];
    [gFCUPCond unlock];
    if (!sent) { *error = @"the phone has no event channel open (no /reverse)"; return nil; }
    if (![pending[@"done"] boolValue]) { *error = [NSString stringWithFormat:@"the phone didn't send %@", url.lastPathComponent]; return nil; }
    NSData *data = pending[@"data"];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (![text hasPrefix:@"#EXTM3U"]) {
        *error = [NSString stringWithFormat:@"the phone couldn't load %@ (status %@)", url.lastPathComponent, pending[@"status"] ?: @"?"];
        return nil;
    }
    return text;
}

+ (BOOL)fcupResponse:(NSDictionary *)params sessionID:(NSString *)sid {
    // Checked before taking the lock: the body comes from any LAN client, and an
    // exception under gFCUPCond would leave it locked for good (and the main thread,
    // which takes it for the debug page, hung).
    id ridValue = params[@"FCUP_Response_RequestID"];
    if (![ridValue isKindOfClass:[NSNumber class]] && ![ridValue isKindOfClass:[NSString class]]) return NO;
    int rid = [ridValue intValue];
    NSString *url = IBString(params[@"FCUP_Response_URL"]);
    id data = params[@"FCUP_Response_Data"];
    if ([data isKindOfClass:[NSString class]]) data = [data dataUsingEncoding:NSUTF8StringEncoding];
    if (![data isKindOfClass:[NSData class]]) data = nil;
    BOOL matched = NO;
    [gFCUPCond lock];
    NSMutableDictionary *hit = nil;
    for (NSMutableDictionary *p in gFCUPPending) {  // this session's request first, then any with that id and URL
        if ([p[@"done"] boolValue] || [p[@"rid"] intValue] != rid) continue;
        if (sid.length && [p[@"sid"] isEqualToString:sid]) { hit = p; break; }
        if (!hit && (!url.length || [p[@"url"] isEqualToString:url])) hit = p;
    }
    if (hit) {
        if (data) hit[@"data"] = data;
        if (params[@"FCUP_Response_StatusCode"]) hit[@"status"] = params[@"FCUP_Response_StatusCode"];
        hit[@"done"] = @YES;
        matched = YES;
        [gFCUPCond broadcast];
    }
    [gFCUPCond unlock];
    return matched;
}

/* ================= preparing a stream ================= */

static NSString *HTTPPlaylist(NSString *url, NSString **error) {
    NSError *e = nil;
    BOOL tooBig = NO;
    IBHTTPResponse *r = CappedGet(url, @{@"User-Agent": kAgent}, -1, 0, kMaxPlaylist, NULL, &tooBig, &e);
    if (tooBig) { *error = @"not a playlist (too large)"; return nil; }
    if (!r) { *error = e.localizedDescription ?: @"no response"; return nil; }
    if (r.status >= 400) { *error = [NSString stringWithFormat:@"HTTP %ld", (long)r.status]; return nil; }
    NSString *text = [r text];
    if ([text rangeOfString:@"#EXTM3U"].location == NSNotFound) { *error = @"not a playlist"; return nil; }
    return text;
}

+ (NSString *)prepare:(NSString *)url fetch:(IBHLSFetch)fetch label:(NSString *)label error:(NSString **)error {
    IBHLSFetch get = fetch ?: ^NSString *(NSString *u, NSString **e) { return HTTPPlaylist(u, e); };
    IBHLSStream *s = [IBHLSStream new];
    static unsigned counter;
    @synchronized ([IBHLSStream class]) { counter++; }
    s.sid = [NSString stringWithFormat:@"%x%04x", counter, arc4random() & 0xFFFF];
    s.source = url;
    s.label = label ?: @"";
    s.fetch = get;
    s.created = CFAbsoluteTimeGetCurrent();
    s.inits = [NSMutableDictionary dictionary];
    s.built = [NSMutableDictionary dictionary];
    s.audioCache = [NSMutableDictionary dictionary];
    s.buildLock = [NSLock new];
    s.log = [NSMutableArray array];
    @synchronized ([IBHLSStream class]) {  // registered now, so the debug page shows a stuck preparation
        gStreams[s.sid] = s;
        [gOrder addObject:s.sid];
        while (gOrder.count > 2) {
            IBHLSStream *old = gStreams[gOrder[0]];
            old.closed = YES;
            [gStreams removeObjectForKey:gOrder[0]];
            [gOrder removeObjectAtIndex:0];
        }
    }

    NSString *why = nil;
    NSString *master = get(url, &why);
    if (!master) {
        [s note:[NSString stringWithFormat:@"master: %@", why]];
        *error = [NSString stringWithFormat:@"The video's playlist can't be loaded: %@", why];
        return nil;
    }
    master = ExpandCondensed(master);
    NSString *videoText = nil, *audioText = nil;
    if ([master rangeOfString:@"#EXT-X-STREAM-INF"].location == NSNotFound) {
        s.variant = @{@"uri": url, @"line": @"(media playlist)"};
        videoText = master;
    } else {
        NSDictionary *v = ChooseVariant(master, url, error);
        if (!v) {
            [s note:[NSString stringWithFormat:@"no variant: %@", *error]];
            return nil;
        }
        s.variant = v;
        [s note:[NSString stringWithFormat:@"variant %@ -> %@", v[@"line"], v[@"uri"]]];
        if (v[@"audioLine"]) [s note:[NSString stringWithFormat:@"audio %@", v[@"audioLine"]]];
        videoText = get(v[@"uri"], &why);
        if (!videoText) {
            [s note:[NSString stringWithFormat:@"video playlist: %@", why]];
            *error = [NSString stringWithFormat:@"The video's playlist can't be loaded: %@", why];
            return nil;
        }
        if (v[@"audioURI"]) {
            audioText = get(v[@"audioURI"], &why);
            if (!audioText) [s note:[NSString stringWithFormat:@"audio playlist: %@ (playing without sound)", why]];
        }
    }
    s.video = ParseMedia(ExpandCondensed(videoText), s.variant[@"uri"]);
    if (audioText) {
        s.audio = ParseMedia(ExpandCondensed(audioText), s.variant[@"audioURI"]);
        if (!s.audio.segments.count || !s.audio.maps.count) s.audio = nil;
    }
    [s note:[NSString stringWithFormat:@"video: %lu segments, %.1f s, %lu maps%@; audio: %@", (unsigned long)s.video.segments.count,
             s.video.total, (unsigned long)s.video.maps.count, s.video.endList ? @"" : @", LIVE",
             s.audio ? [NSString stringWithFormat:@"%lu segments, %.1f s", (unsigned long)s.audio.segments.count, s.audio.total] : @"in the video / none"]];
    if (s.video.encrypted || s.audio.encrypted) {
        *error = @"This video is protected (DRM), so this TV box can't play it";
        return nil;
    }
    if (!s.video.segments.count) { *error = @"The video's playlist is empty"; return nil; }
    if (!s.video.endList) {
        *error = @"Live streams in this format (fragmented MP4) can't be played on this TV box yet";
        return nil;
    }
    if (!s.video.maps.count) {
        // Not CMAF after all (MPEG-TS segments, possible for mlhls:// playlists that only
        // the phone has): serve the chosen media playlist with absolute segment URLs, and
        // the proxy legacy-izes it on its way to AVPlayer as for any other stream.
        NSMutableString *m = [NSMutableString stringWithString:@"#EXTM3U\n#EXT-X-VERSION:4\n"];
        double longest = 1;
        for (IBHLSPart *p in s.video.segments) longest = MAX(longest, p.duration);
        [m appendFormat:@"#EXT-X-TARGETDURATION:%d\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n", (int)ceil(longest - 0.001)];
        for (IBHLSPart *p in s.video.segments) {
            if (p.discontinuity) [m appendString:@"#EXT-X-DISCONTINUITY\n"];
            [m appendFormat:@"#EXTINF:%.3f,\n", p.duration];
            if (p.offset >= 0) [m appendFormat:@"#EXT-X-BYTERANGE:%lld@%lld\n", p.length, p.offset];
            [m appendFormat:@"%@\n", p.url];
        }
        [m appendString:@"#EXT-X-ENDLIST\n"];
        s.playlist = m;
        [s note:@"MPEG-TS segments: passed through"];
        return [NSString stringWithFormat:@"http://127.0.0.1:8080/airplay/%@/index.m3u8", s.sid];
    }

    // The codecs as the init segment says (playlists may omit or round CODECS).
    NSString *e = nil;
    IBMSETrack *vt = TrackOfKind(InitTracks(s, YES, 0, &e), YES);
    if (!vt) {
        *error = [NSString stringWithFormat:@"The video can't be loaded: %@", e ?: @"no H.264 track"];
        return nil;
    }
    if (![vt.codec hasPrefix:@"avc1"]) {
        *error = @"This video's format can't be played on this TV box (not H.264)";
        return nil;
    }
    NSString *res = s.variant[@"height"] ? [NSString stringWithFormat:@",RESOLUTION=%@x%@", s.variant[@"width"], s.variant[@"height"]] : @"";
    NSString *problem = IBVariantProblem([NSString stringWithFormat:@"#EXT-X-STREAM-INF:CODECS=\"%@\"%@", vt.codec, res]);
    if (problem) {
        *error = [NSString stringWithFormat:@"This video's format can't be played on this TV box (%@)", problem];
        return nil;
    }
    if (s.audio) {
        IBMSETrack *at = TrackOfKind(InitTracks(s, NO, 0, &e), NO);
        if (!at || ![at.codec isEqualToString:@"mp4a"]) {
            [s note:[NSString stringWithFormat:@"audio rendition unusable (%@), playing without sound", at.codec ?: e]];
            s.audio = nil;
        }
    }
    s.playlist = LocalPlaylist(s.video);
    // Segment 0 now: a failure is a message on the TV, not an AVPlayer error.
    NSData *seg0 = Segment(s, 0, &e);
    if (!seg0) {
        *error = [NSString stringWithFormat:@"The video can't be loaded: %@", e ?: @"first segment failed"];
        return nil;
    }
    Prefetch(s, 1);
    return [NSString stringWithFormat:@"http://127.0.0.1:8080/airplay/%@/index.m3u8", s.sid];
}

+ (void)close:(NSString *)localURL {
    NSArray *parts = [[NSURL URLWithString:localURL].path componentsSeparatedByString:@"/"];  // "", "airplay", sid, file
    if (parts.count < 3) return;
    @synchronized ([IBHLSStream class]) {
        IBHLSStream *s = gStreams[parts[2]];
        if (!s) return;
        s.closed = YES;
        [s note:@"closed"];
        @synchronized (s) {
            [s.built removeAllObjects];
            [s.audioCache removeAllObjects];
        }
        [gStreams removeObjectForKey:parts[2]];
        [gOrder removeObject:parts[2]];
        gClosed = s;  // its log stays on the debug page
    }
}

/* ================= 8080 routes ================= */

+ (void)installRoutes:(IBHTTPServer *)server {
    [server route:@"GET" path:@"/airplay/*" handler:^(IBHTTPRequest *r, IBHTTPConnection *c) {
        NSArray *parts = [r.path componentsSeparatedByString:@"/"];
        if (parts.count < 4) return [c sendText:@"bad path" status:400];
        IBHLSStream *s = StreamFor(parts[2]);
        if (!s || !s.playlist) return [c sendText:@"no such stream" status:404];
        NSString *file = parts[3];
        @synchronized (s) { s.requests++; }
        if ([file isEqualToString:@"index.m3u8"]) {
            return [c sendData:[s.playlist dataUsingEncoding:NSUTF8StringEncoding] type:@"application/vnd.apple.mpegurl" status:200];
        }
        if ([file hasPrefix:@"seg"] && [file hasSuffix:@".ts"] && file.length > 6) {
            NSInteger k = [[file substringWithRange:NSMakeRange(3, file.length - 6)] integerValue];
            if (k < 0 || k >= (NSInteger)s.video.segments.count) return [c sendText:@"no such segment" status:404];
            NSString *error = nil;
            NSData *ts = Segment(s, k, &error);
            if (!ts) {
                [s note:[NSString stringWithFormat:@"seg%ld unavailable: %@", (long)k, error]];
                return [c sendText:error ?: @"unavailable" status:502];
            }
            Prefetch(s, k + 1);
            return [c sendData:ts type:@"video/mp2t" status:200];
        }
        [c sendText:@"unknown" status:404];
    }];

    // Playlist checks without a phone: POST a playlist, get it expanded (?op=expand) or
    // see which variant / audio rendition iBox would pick (?op=choose).
    [server route:@"POST" path:@"/api/debug/airplay-hls" handler:^(IBHTTPRequest *r, IBHTTPConnection *c) {
        NSString *text = [[NSString alloc] initWithData:r.body ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
        NSString *base = r.query[@"base"] ?: @"mlhls://localhost/master.m3u8";
        if ([r.query[@"op"] isEqualToString:@"choose"]) {
            NSString *error = nil;
            NSDictionary *v = ChooseVariant(ExpandCondensed(text), base, &error);
            return [c sendJSON:v ?: @{@"error": error ?: @""}];
        }
        NSString *expanded = ExpandCondensed(text);
        IBHLSMedia *m = ParseMedia(expanded, base);
        NSMutableArray *segs = [NSMutableArray array];
        for (IBHLSPart *p in m.segments) [segs addObject:@{@"url": p.url, @"offset": @(p.offset), @"length": @(p.length),
                                                           @"start": @(p.start), @"duration": @(p.duration), @"map": @(p.map)}];
        NSMutableArray *maps = [NSMutableArray array];
        for (IBHLSPart *p in m.maps) [maps addObject:@{@"url": p.url, @"offset": @(p.offset), @"length": @(p.length)}];
        [c sendJSON:@{@"expanded": expanded, @"segments": segs, @"maps": maps, @"endList": @(m.endList), @"total": @(m.total)}];
    }];
}

+ (NSDictionary *)debugState {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *order;
    @synchronized ([IBHLSStream class]) { order = [gOrder copy]; }
    IBHLSStream *closed;
    @synchronized ([IBHLSStream class]) { closed = gClosed; }
    NSMutableArray *all = [NSMutableArray array];
    for (NSString *sid in order) if (StreamFor(sid)) [all addObject:StreamFor(sid)];
    if (closed) [all addObject:closed];
    for (IBHLSStream *s in all) {
        @synchronized (s) {
            [out addObject:@{@"id": s.sid, @"source": s.source ?: @"", @"label": s.label ?: @"",
                             @"variant": s.variant[@"line"] ?: @"", @"audio": s.variant[@"audioLine"] ?: (s.audio ? @"?" : @"(muxed or none)"),
                             @"segments": @(s.video.segments.count), @"duration": @(s.video.total),
                             @"built": [[s.built allKeys] sortedArrayUsingSelector:@selector(compare:)] ?: @[],
                             @"audioCached": [[s.audioCache allKeys] sortedArrayUsingSelector:@selector(compare:)] ?: @[],
                             @"segmentsBuilt": @(s.segmentsBuilt), @"lastBuildMs": @(s.lastBuildMs), @"requests": @(s.requests),
                             @"fetchedKB": @(s.fetched / 1024), @"audioOffset": @(s.haveAudioOffset ? s.audioOffset : 0),
                             @"ready": @(s.playlist != nil), @"closed": @(s.closed), @"log": [s.log copy]}];
        }
    }
    NSMutableArray *pending = [NSMutableArray array];
    [gFCUPCond lock];
    for (NSDictionary *p in gFCUPPending) [pending addObject:@{@"rid": p[@"rid"], @"url": p[@"url"], @"done": p[@"done"]}];
    [gFCUPCond unlock];
    // iBox's own CPU time (remux + TLS run here; decoding is in mediaserverd's hardware
    // path): sample twice to get the load while a stream plays (the phone has no ps/top).
    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    double cpu = ru.ru_utime.tv_sec + ru.ru_utime.tv_usec / 1e6 + ru.ru_stime.tv_sec + ru.ru_stime.tv_usec / 1e6;
    return @{@"streams": out, @"fcupPending": pending, @"cpuSeconds": @(cpu), @"wall": @(CFAbsoluteTimeGetCurrent()),
             @"maxRSSKB": @(ru.ru_maxrss / 1024)};
}

@end

#import "IBServices.h"
#import "IBHTTP.h"
#import <CommonCrypto/CommonCryptor.h>

// Decides whether the iPhone 4 can play an HLS stream before handing it to AVPlayer:
// master playlist -> the variant iOS will start with -> its segment format -> the
// MPEG-TS stream types and H.264 header (SPS) of a real segment. iOS 6's HLS stack
// plays MPEG-TS segments with H.264 Baseline/Main up to level 3.1 and AAC/MP3 audio.

typedef struct {
    int videoType, audioTypes[4], audioCount;  // MPEG-TS stream_type values
    int profile, level;                         // from the first H.264 SPS, 0 if not found
} IBTSInfo;

static void ParseTS(const unsigned char *buf, size_t len, IBTSInfo *info) {
    memset(info, 0, sizeof *info);
    size_t start = 0;
    while (start < 188 && start < len && buf[start] != 0x47) start++;
    int pmtPid = -1, videoPid = -1;
    unsigned char es[4096];
    size_t esLen = 0;
    for (size_t off = start; off + 188 <= len; off += 188) {
        const unsigned char *p = buf + off;
        if (p[0] != 0x47) break;
        int pusi = p[1] & 0x40, pid = ((p[1] & 0x1F) << 8) | p[2], afc = (p[3] >> 4) & 3;
        size_t pos = 4;
        if (afc & 2) pos += 1 + p[4];
        if (!(afc & 1) || pos >= 188) continue;
        if (pid == 0 && pusi && pmtPid < 0) {  // PAT
            size_t s = pos + 1 + p[pos];
            int sectionLen = ((p[s + 1] & 0x0F) << 8) | p[s + 2];
            for (size_t i = s + 8; i + 4 <= s + 3 + sectionLen - 4 && i + 4 <= 188; i += 4) {
                int program = (p[i] << 8) | p[i + 1];
                if (program != 0) { pmtPid = ((p[i + 2] & 0x1F) << 8) | p[i + 3]; break; }
            }
        } else if (pid == pmtPid && pusi && videoPid < 0 && !info->videoType) {  // PMT
            size_t s = pos + 1 + p[pos];
            int sectionLen = ((p[s + 1] & 0x0F) << 8) | p[s + 2];
            int progInfoLen = ((p[s + 10] & 0x0F) << 8) | p[s + 11];
            size_t i = s + 12 + progInfoLen, end = MIN((size_t)188, s + 3 + sectionLen - 4);
            while (i + 5 <= end) {
                int type = p[i], epid = ((p[i + 1] & 0x1F) << 8) | p[i + 2];
                int esInfo = ((p[i + 3] & 0x0F) << 8) | p[i + 4];
                if ((type == 0x1B || type == 0x24 || type == 0x02 || type == 0x01 || type == 0x10) && !info->videoType) {
                    info->videoType = type;
                    videoPid = epid;
                } else if ((type == 0x0F || type == 0x11 || type == 0x03 || type == 0x04 || type == 0x81 || type == 0x87) && info->audioCount < 4) {
                    info->audioTypes[info->audioCount++] = type;
                }
                i += 5 + esInfo;
            }
        } else if (pid == videoPid && info->videoType == 0x1B && esLen < sizeof es - 188) {
            if (pusi && pos + 9 <= 188 && p[pos] == 0 && p[pos + 1] == 0 && p[pos + 2] == 1) pos += 9 + p[pos + 8];  // PES header
            if (pos < 188) {
                memcpy(es + esLen, p + pos, 188 - pos);
                esLen += 188 - pos;
            }
        }
    }
    for (size_t i = 0; i + 6 < esLen; i++) {  // first SPS: 00 00 01 | nal_type 7 | profile | constraints | level
        if (es[i] == 0 && es[i + 1] == 0 && es[i + 2] == 1 && (es[i + 3] & 0x1F) == 7) {
            info->profile = es[i + 4];
            info->level = es[i + 6];
            break;
        }
    }
}

static IBHTTPResponse *Fetch(NSString *url, NSDictionary *headers, NSUInteger maxBytes, NSError **error) {
    NSMutableData *data = [NSMutableData data];
    IBHTTPResponse *r = [IBHTTP syncRequest:url method:@"GET" headers:headers body:nil onHeaders:nil
                                     onData:^BOOL(const void *bytes, size_t n) {
        [data appendBytes:bytes length:n];
        return data.length < maxBytes;
    } error:error];
    r.body = data;
    return r;
}

static NSString *Absolute(NSString *uri, NSURL *base) {
    return [NSURL URLWithString:uri relativeToURL:base].absoluteString ?: uri;
}

static NSString *const kNeeds = @"which the iPhone 4 can't decode (it needs H.264 Main/Baseline up to 720p)";

static IBStreamVerdict CodecVerdict(IBTSInfo ts, int knownHeight, NSString **reason);

/* ---------- MP4 / QuickTime files (AirPlay sends phone videos and web MP4s) ---------- */

typedef struct {
    int hevc, av1, vp9, avc, mp4a, dolby;  // sample entries seen
    int profile, level;                     // from avcC
    int width, height;                      // of the first video sample entry
} IBMP4Info;

static uint32_t BE32(const unsigned char *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

// Sample descriptions inside (part of) a moov box: each is a box, so its fourcc follows a
// plausible size, which rules out the same letters in ftyp brands or in media data.
static void ScanMoov(const unsigned char *b, size_t n, IBMP4Info *info) {
    for (size_t i = 4; i + 4 <= n; i++) {
        const unsigned char *t = b + i;
        if (!strchr("hdavme", t[0]) || !t[0]) continue;
        uint32_t size = BE32(t - 4);
        if (size < 8 || size > (1u << 24)) continue;
        int visual = 0;
        if (!memcmp(t, "hvc1", 4) || !memcmp(t, "hev1", 4) || !memcmp(t, "dvh1", 4) || !memcmp(t, "dvhe", 4)) { info->hevc = 1; visual = 1; }
        else if (!memcmp(t, "av01", 4)) { info->av1 = 1; visual = 1; }
        else if (!memcmp(t, "vp09", 4)) { info->vp9 = 1; visual = 1; }
        else if (!memcmp(t, "avc1", 4) || !memcmp(t, "avc3", 4)) { info->avc = 1; visual = 1; }
        else if (!memcmp(t, "avcC", 4) && i + 8 <= n && !info->profile) { info->profile = t[5]; info->level = t[7]; }
        else if (!memcmp(t, "mp4a", 4)) info->mp4a = 1;
        else if (!memcmp(t, "ac-3", 4) || !memcmp(t, "ec-3", 4)) info->dolby = 1;
        // VisualSampleEntry: width and height 28 bytes after the type.
        if (visual && size >= 86 && i + 32 <= n && !info->width) {
            info->width = t[28] << 8 | t[29];
            info->height = t[30] << 8 | t[31];
        }
    }
}

// Offset of the moov box, walking top-level boxes in `b` (the file from `base`): sets
// *inBuffer when it starts there, else returns where the next unseen box starts (-1: none).
static long long NextTopBox(const unsigned char *b, size_t n, long long base, BOOL *inBuffer) {
    // 64-bit offsets: size_t is 32 bits on armv7, and an mdat over 4 GB (or a forged
    // largesize of k * 2^32) must not wrap the walk or leave it in place.
    unsigned long long off = 0;
    *inBuffer = NO;
    while (off + 8 <= n) {
        unsigned long long size = BE32(b + off);
        if (size == 1) {
            if (off + 16 > n) return base + (long long)off;  // header cut: fetch from here
            size = (unsigned long long)BE32(b + off + 8) << 32 | BE32(b + off + 12);
            if (size < 16) return -1;
        }
        if (!memcmp(b + off + 4, "moov", 4)) { *inBuffer = YES; return base + (long long)off; }
        if (size == 0) return -1;  // runs to the end of the file
        if (size < 8) return -1;
        if (size > (unsigned long long)LLONG_MAX - (unsigned long long)base - off) return -1;
        off += size;
    }
    return base + (long long)off;  // the next box starts past this chunk
}

// Nil when the file looks playable (or can't be told), else why not.
static NSString *MP4Problem(NSString *url, NSDictionary *headers, NSData *first) {
    IBMP4Info info = {0};
    NSData *chunk = first;
    long long base = 0;
    for (int hop = 0; hop < 3; hop++) {
        BOOL inBuffer = NO;
        long long at = NextTopBox(chunk.bytes, chunk.length, base, &inBuffer);
        if (inBuffer) {
            size_t start = (size_t)(at - base);
            ScanMoov((const unsigned char *)chunk.bytes + start, chunk.length - start, &info);
            break;
        }
        if (at < 0) break;
        // moov after the media data (common for phone recordings): read it from there.
        NSMutableDictionary *h = [headers ?: @{} mutableCopy];
        h[@"Range"] = [NSString stringWithFormat:@"bytes=%lld-%lld", at, at + 262143];
        NSError *error = nil;
        IBHTTPResponse *r = Fetch(url, h, 262144, &error);
        if (!r || r.status != 206 || r.body.length < 8) break;  // no range support: let AVPlayer try
        chunk = r.body;
        base = at;
    }
    if (!info.width && !info.hevc && !info.av1 && !info.vp9 && !info.avc) return nil;
    int lo = MIN(info.width, info.height), hi = MAX(info.width, info.height);
    NSString *size = info.width ? [NSString stringWithFormat:@" at %dx%d", info.width, info.height] : @"";
    if (info.hevc) return [NSString stringWithFormat:@"this video is HEVC (H.265)%@, %@", size, kNeeds];
    if (info.av1) return [NSString stringWithFormat:@"this video is AV1%@, %@", size, kNeeds];
    if (info.vp9) return [NSString stringWithFormat:@"this video is VP9%@, %@", size, kNeeds];
    if (lo > 720 || hi > 1280) return [NSString stringWithFormat:@"this video is %dx%d, larger than the 720p %@", info.width, info.height, kNeeds];
    if (info.profile && info.profile != 66 && info.profile != 77 && !(info.profile == 100 && IBAllowHighProfile())) {
        return [NSString stringWithFormat:@"this video is %@, %@",
                info.profile == 100 ? @"H.264 High profile" : [NSString stringWithFormat:@"H.264 profile %d", info.profile], kNeeds];
    }
    if (info.level > 31 && !(IBAllowHighProfile() && info.level <= 40 && lo > 0 && lo <= 720)) {
        return [NSString stringWithFormat:@"this video is H.264 level %.1f, %@", info.level / 10.0, kNeeds];
    }
    if (info.dolby && !info.mp4a) return @"this video only has Dolby Digital audio, which the iPhone 4 can't decode";
    return nil;
}

// Not an .m3u8 URL: look at what the server actually sends.
static IBStreamVerdict ProbeOther(NSString *url, NSDictionary *headers, NSString **reason, NSString **hlsText) {
    NSError *error = nil;
    IBHTTPResponse *r = Fetch(url, headers, 262144, &error);
    if (!r) { *reason = [NSString stringWithFormat:@"the channel can't be reached (%@)", error.localizedDescription ?: @"no response"]; return IBStreamUnreachable; }
    if (r.status >= 400) { *reason = [NSString stringWithFormat:@"the channel is offline or blocked (HTTP %ld)", (long)r.status]; return IBStreamBlocked; }
    const unsigned char *b = r.body.bytes;
    NSUInteger n = r.body.length;
    NSString *head = [[NSString alloc] initWithData:[r.body subdataWithRange:NSMakeRange(0, MIN(n, (NSUInteger)64))] encoding:NSISOLatin1StringEncoding] ?: @"";
    if ([head rangeOfString:@"#EXTM3U"].location != NSNotFound) {  // HLS without the extension
        *hlsText = [r text];
        return IBStreamPlayable;
    }
    if (n >= 376 && (b[0] == 0x47 || b[188] == 0x47)) {
        IBTSInfo ts;
        ParseTS(b, n, &ts);
        IBStreamVerdict v = CodecVerdict(ts, 0, reason);
        if (v != IBStreamPlayable) return v;
        *reason = @"this channel is a raw MPEG-TS stream (not HLS), which iOS can't play";
        return IBStreamIncompatible;
    }
    if (n >= 12 && (!memcmp(b + 4, "ftyp", 4) || !memcmp(b + 4, "moov", 4) || !memcmp(b + 4, "mdat", 4) ||
                    !memcmp(b + 4, "wide", 4) || !memcmp(b + 4, "free", 4))) {
        NSString *problem = MP4Problem(url, headers, r.body);
        if (problem) {
            *reason = problem;
            return IBStreamIncompatible;
        }
    }
    return IBStreamPlayable;  // MP4, MP3, AAC…: AVPlayer will try
}

static IBStreamVerdict ProbeSync(NSString *url, NSDictionary *headers, NSString **reason) {
    NSString *lower = [url lowercaseString];
    if ([lower rangeOfString:@".m3u8"].location == NSNotFound) {
        NSString *hls = nil;
        IBStreamVerdict v = ProbeOther(url, headers, reason, &hls);
        if (v != IBStreamPlayable || !hls) return v;
    }

    NSError *error = nil;
    IBHTTPResponse *master = Fetch(url, headers, 4 * 1024 * 1024, &error);
    NSInteger status = master.status;
    if (status == 429 || status == 503) {  // rate-limited or busy: temporary, check again soon
        *reason = [NSString stringWithFormat:@"the channel's server is busy (HTTP %ld), try again in a moment", (long)status];
        return IBStreamUnreachable;
    }
    if (status == 401 || status == 403 || status == 451) {
        *reason = [NSString stringWithFormat:@"the channel refused the connection (HTTP %ld): it is geo-blocked, protected or offline", (long)status];
        return IBStreamBlocked;
    }
    if (status >= 400) { *reason = [NSString stringWithFormat:@"the channel is offline (HTTP %ld)", (long)status]; return IBStreamBlocked; }
    if (!master) { *reason = [NSString stringWithFormat:@"the channel can't be reached (%@)", error.localizedDescription ?: @"no response"]; return IBStreamUnreachable; }
    NSString *text = [master text] ?: @"";
    if ([text rangeOfString:@"#EXTM3U"].location == NSNotFound) { *reason = @"the channel didn't send a video playlist"; return IBStreamBlocked; }

    // 1. Master playlist: iOS starts with the first variant the proxy leaves in.
    NSArray *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *chosen = nil, *firstProblem = nil;
    int chosenHeight = 0;  // from RESOLUTION: level 4.0 is only allowed when it is known to be <= 720p
    BOOL isMaster = NO;
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (![lines[i] hasPrefix:@"#EXT-X-STREAM-INF"]) continue;
        isMaster = YES;
        NSString *problem = IBVariantProblem(lines[i]);
        NSString *uri = nil;
        for (NSUInteger j = i + 1; j < lines.count && !uri; j++) {
            NSString *l = [lines[j] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (l.length && ![l hasPrefix:@"#"]) uri = l;
        }
        if (problem) { if (!firstProblem) firstProblem = problem; continue; }
        if (uri && !chosen) {
            chosen = Absolute(uri, master.url);
            NSRange r = [lines[i] rangeOfString:@"RESOLUTION="];
            if (r.location != NSNotFound) {
                NSArray *wh = [[[lines[i] substringFromIndex:NSMaxRange(r)] componentsSeparatedByString:@","][0] componentsSeparatedByString:@"x"];
                if (wh.count == 2) chosenHeight = [wh[1] intValue];
            }
        }
    }
    if (isMaster && !chosen) {
        *reason = [NSString stringWithFormat:@"this channel only sends %@, %@", firstProblem ?: @"unsupported video", kNeeds];
        return IBStreamIncompatible;
    }

    // 2. Media playlist.
    IBHTTPResponse *media = master;
    NSString *mediaText = text;
    if (isMaster) {
        media = Fetch(chosen, headers, 4 * 1024 * 1024, &error);
        if (!media) { *reason = @"the channel's stream can't be reached"; return IBStreamUnreachable; }
        if (media.status >= 400) {
            *reason = [NSString stringWithFormat:@"the channel's stream is offline or blocked (HTTP %ld)", (long)media.status];
            return IBStreamBlocked;
        }
        mediaText = [media text] ?: @"";
        if ([mediaText rangeOfString:@"#EXT-X-STREAM-INF"].location != NSNotFound) return IBStreamPlayable;  // nested master: give up checking
    }
    if ([mediaText rangeOfString:@"#EXT-X-MAP"].location != NSNotFound) {
        *reason = [NSString stringWithFormat:@"this channel uses fragmented-MP4 (CMAF) segments, which need iOS 10 or later"];
        return IBStreamIncompatible;
    }
    if ([mediaText rangeOfString:@"METHOD=SAMPLE-AES"].location != NSNotFound) {
        *reason = @"this channel is DRM-protected (SAMPLE-AES)";
        return IBStreamIncompatible;
    }
    NSMutableArray *segments = [NSMutableArray array];
    for (NSString *raw in [mediaText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (l.length && ![l hasPrefix:@"#"]) [segments addObject:l];
    }
    if (segments.count == 0) { *reason = @"the channel's playlist is empty (off air)"; return IBStreamBlocked; }
    BOOL vod = [mediaText rangeOfString:@"#EXT-X-ENDLIST"].location != NSNotFound;
    NSString *segment = Absolute(vod ? segments.firstObject : segments.lastObject, media.url);
    NSString *segPath = [[[NSURL URLWithString:segment].path lowercaseString] ?: @"" copy];
    for (NSString *ext in @[@".m4s", @".mp4", @".cmfv", @".m4v", @".cmfa"]) {
        if ([segPath hasSuffix:ext]) {
            *reason = @"this channel uses fragmented-MP4 (CMAF) segments, which need iOS 10 or later";
            return IBStreamIncompatible;
        }
    }
    for (NSString *ext in @[@".aac", @".mp3", @".ac3"]) {
        if ([segPath hasSuffix:ext]) return [ext isEqualToString:@".ac3"] ? IBStreamIncompatible : IBStreamPlayable;
    }

    // AES-128 segments: find the key and IV in effect for the chosen segment, like a
    // player would (the IV defaults to the segment's media sequence number).
    NSString *keyURI = nil, *ivHex = nil;
    long long sequence = 0, index = -1, chosenIndex = vod ? 0 : (long long)segments.count - 1;
    NSRegularExpression *keyRe = [NSRegularExpression regularExpressionWithPattern:@"METHOD=([A-Z0-9-]+)(?:.*?URI=\"([^\"]+)\")?(?:.*?IV=0[xX]([0-9a-fA-F]+))?" options:0 error:NULL];
    for (NSString *raw in [mediaText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([l hasPrefix:@"#EXT-X-MEDIA-SEQUENCE:"]) sequence = [[l substringFromIndex:22] longLongValue];
        else if ([l hasPrefix:@"#EXT-X-KEY:"]) {
            NSTextCheckingResult *m = [keyRe firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
            BOOL aes = m && [[l substringWithRange:[m rangeAtIndex:1]] isEqualToString:@"AES-128"];
            keyURI = aes && [m rangeAtIndex:2].location != NSNotFound ? [l substringWithRange:[m rangeAtIndex:2]] : nil;
            ivHex = aes && [m rangeAtIndex:3].location != NSNotFound ? [l substringWithRange:[m rangeAtIndex:3]] : nil;
        } else if (l.length && ![l hasPrefix:@"#"] && ++index == chosenIndex) {
            break;
        }
    }
    NSData *key = nil;
    if (keyURI) {
        IBHTTPResponse *k = Fetch(Absolute(keyURI, media.url), headers, 64, &error);
        if (!k || k.status >= 400 || k.body.length < 16) return IBStreamPlayable;  // can't peek: let AVPlayer try
        key = [k.body subdataWithRange:NSMakeRange(0, 16)];
    }

    // 3. A real segment: stream types and the H.264 profile/level.
    NSMutableDictionary *segHeaders = [headers ?: @{} mutableCopy];
    segHeaders[@"Range"] = @"bytes=0-262143";
    IBHTTPResponse *seg = Fetch(segment, segHeaders, 262144, &error);
    if (!seg) { *reason = @"the channel's video can't be reached"; return IBStreamUnreachable; }
    if (seg.status >= 400) {
        *reason = [NSString stringWithFormat:@"the channel's video is offline or blocked (HTTP %ld)", (long)seg.status];
        return IBStreamBlocked;
    }
    NSData *body = seg.body;
    if (key) {
        unsigned char iv[16] = {0};
        if (ivHex.length) {
            NSString *hex = ivHex.length > 32 ? [ivHex substringFromIndex:ivHex.length - 32] : ivHex;
            hex = [[@"" stringByPaddingToLength:32 - hex.length withString:@"0" startingAtIndex:0] stringByAppendingString:hex];
            for (int i = 0; i < 16; i++) {
                unsigned v = 0;
                [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i * 2, 2)]] scanHexInt:&v];
                iv[i] = (unsigned char)v;
            }
        } else {
            unsigned long long n = (unsigned long long)(sequence + MAX(index, 0));
            for (int i = 0; i < 8; i++) iv[15 - i] = (unsigned char)(n >> (8 * i));
        }
        size_t len = body.length & ~(size_t)15, moved = 0;  // CBC decrypts any 16-byte-aligned prefix
        NSMutableData *plain = [NSMutableData dataWithLength:len];
        if (CCCrypt(kCCDecrypt, kCCAlgorithmAES128, 0, key.bytes, 16, iv, body.bytes, len,
                    plain.mutableBytes, len, &moved) != kCCSuccess) return IBStreamPlayable;
        body = plain;
    }
    IBTSInfo ts;
    ParseTS(body.bytes, body.length, &ts);
    return CodecVerdict(ts, chosenHeight, reason);
}

static IBStreamVerdict CodecVerdict(IBTSInfo ts, int knownHeight, NSString **reason) {
    if (ts.videoType == 0x24) { *reason = [NSString stringWithFormat:@"this channel sends HEVC video, %@", kNeeds]; return IBStreamIncompatible; }
    if (ts.videoType == 0x01 || ts.videoType == 0x02) { *reason = [NSString stringWithFormat:@"this channel sends MPEG-2 video, %@", kNeeds]; return IBStreamIncompatible; }
    if (ts.videoType == 0x10) { *reason = [NSString stringWithFormat:@"this channel sends MPEG-4 Part 2 video, %@", kNeeds]; return IBStreamIncompatible; }
    if (ts.profile && ts.profile != 66 && ts.profile != 77 && !(ts.profile == 100 && IBAllowHighProfile())) {
        *reason = [NSString stringWithFormat:@"this channel only sends %@, %@",
                   ts.profile == 100 ? @"H.264 High profile video" : [NSString stringWithFormat:@"H.264 profile %d video", ts.profile], kNeeds];
        return IBStreamIncompatible;
    }
    // 1080p is always level 4.0 or more, and a segment doesn't say its size: allow 4.0 only
    // when the playlist says the picture is at most 720p.
    if (ts.level > 31 && !(IBAllowHighProfile() && ts.level <= 40 && knownHeight > 0 && knownHeight <= 720)) {
        *reason = [NSString stringWithFormat:@"this channel only sends H.264 level %.1f video, %@", ts.level / 10.0, kNeeds];
        return IBStreamIncompatible;
    }
    if (ts.audioCount) {
        BOOL usable = NO;
        for (int i = 0; i < ts.audioCount; i++) if (ts.audioTypes[i] != 0x81 && ts.audioTypes[i] != 0x87) usable = YES;
        if (!usable) { *reason = @"this channel only sends Dolby Digital audio, which the iPhone 4 can't decode"; return IBStreamIncompatible; }
    }
    return IBStreamPlayable;
}

void IBProbeStream(NSString *url, NSDictionary *headers, void (^done)(IBStreamVerdict verdict, NSString *reason)) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *reason = nil;
        IBStreamVerdict v;
        @autoreleasepool { v = ProbeSync(url, headers, &reason); }
        dispatch_async(dispatch_get_main_queue(), ^{ done(v, reason); });
    });
}

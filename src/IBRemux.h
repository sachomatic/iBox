#import <Foundation/Foundation.h>

// Fragmented-MP4 (CMAF) -> MPEG-TS building blocks, implemented in IBMSE.m.
//
// iOS 6's HLS stack only plays MPEG-TS segments. Two parts of iBox receive H.264/AAC
// as fragmented MP4 and rebuild TS from it: the MediaSource bridge for YouTube's web
// player (IBMSE.m, fed by the page) and AirPlay's HLS remux (airplay/IBAirPlayHLS.m,
// which fetches CMAF segments itself, for the YouTube app and fMP4 HLS senders).

@interface IBMSESample : NSObject {
@public
    double dts, pts, dur;   // seconds (pts has the track's edit list applied)
    BOOL key;
    int nalLength;
}
@property (nonatomic, strong) NSData *data;
@property (nonatomic, strong) NSArray *sps, *pps;  // the init segment this frame belongs to
@end

@interface IBMSETrack : NSObject {
@public
    BOOL video, audio, hasInit;
    uint32_t timescale, trackId;
    BOOL filterTrack;        // only read the traf of trackId (muxed CMAF); MSE buffers hold one track
    int64_t editMediaTime;
    uint32_t defDuration, defSize, defFlags;
    int nalLength;
    int aacObject, aacFreq, aacChannels;
    double offset;           // SourceBuffer.timestampOffset
    uint64_t streamPos;      // bytes of this SourceBuffer consumed so far
    uint64_t moofPos;
}
@property (nonatomic, strong) NSMutableArray *sps, *pps;
@property (nonatomic, strong) NSMutableData *pending;
@property (nonatomic, strong) NSData *moof;
@property (nonatomic, strong) NSMutableArray *samples;  // sorted by dts
@property (nonatomic, copy) NSString *codec;
@end

// Feeds bytes in stream order: complete top-level boxes are parsed (moov -> codec
// setup, moof + mdat -> samples), an incomplete one waits for the next call.
void IBRemuxAppend(IBMSETrack *t, NSData *bytes);

// One track per trak of an init segment (ftyp + moov), video and/or audio, with their
// trex defaults; each reads only its own traf from later fragments.
NSArray *IBRemuxTracksFromInit(NSData *init);

// The samples of the media segment `data` for `t` (sorted by dts), leaving t's codec
// setup alone. The first moof is searched for, so leading bytes that are not boxes of
// this segment (styp, sidx, emsg, or the file header YouTube's "slices" prepend) are skipped.
NSArray *IBRemuxSamples(IBMSETrack *t, NSData *data);

// A complete MPEG-TS segment: PAT/PMT, then the video frames (decode order) with the
// audio frames interleaved by time. `audio` may be nil / empty; `a` nil = no audio PID.
NSData *IBRemuxWriteTS(IBMSETrack *v, NSArray *video, IBMSETrack *a, NSArray *audio);

// Silent AAC frames for [from, to) in a's format (padding before late audio).
NSArray *IBRemuxSilence(IBMSETrack *a, double from, double to);

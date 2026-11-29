#import <Foundation/Foundation.h>

@class IBHTTPServer;

// HLS that iOS 6 can't play by itself, rebuilt as an MPEG-TS VOD stream on port 8080.
//
// Two AirPlay senders hand over fragmented-MP4 (CMAF) HLS, which needs iOS 10:
// - the YouTube app: POST /play of mlhls://localhost/master.m3u8, whose playlists only
//   exist on the phone and are pulled through FCUP (an "unhandledURLRequest" event on
//   the /reverse channel, answered by POST /action "unhandledURLResponse"). Its media
//   playlists use #YT-EXT-CONDENSED-URL and googlevideo "slices" segments, with the
//   audio as a separate rendition;
// - any http(s) /play whose playlists carry #EXT-X-MAP.
// iBox picks ONE video variant the A4 decodes (H.264 up to 720p30) and one audio
// rendition, then serves /airplay/<id>/index.m3u8 with one TS segment per video
// segment: GET .../seg<k>.ts fetches video segment k and the audio covering the same
// time, and remuxes them (IBRemux.h). Built segments are cached two at a time, and the
// next one is prepared while AVPlayer plays the current one.

// Returns a playlist's text, or nil and a reason. May block (network, FCUP round trip).
typedef NSString *(^IBHLSFetch)(NSString *url, NSString **error);

@interface IBAirPlayHLS : NSObject
// Blocking (call off the main thread). Reads the master (or a lone media playlist) and
// the chosen media playlists with `fetch` (nil = plain HTTP), checks the codecs in the
// init segments and builds segment 0. Returns the local URL for AVPlayer, or nil and
// *error = a sentence for the TV.
+ (NSString *)prepare:(NSString *)url fetch:(IBHLSFetch)fetch label:(NSString *)label error:(NSString **)error;
+ (void)close:(NSString *)localURL;  // frees that stream (item over)

// FCUP, the phone's side of playlist loading for mlhls:// URLs. `send` puts an event on
// the session's reverse channel (NO: there is none). Blocks until the phone's answer.
+ (NSString *)fcupFetch:(NSString *)url sessionID:(NSString *)sid requestID:(int)requestID
                   send:(BOOL (^)(NSDictionary *event))send error:(NSString **)error;
// POST /action unhandledURLResponse params; YES when a request was waiting for it.
+ (BOOL)fcupResponse:(NSDictionary *)params sessionID:(NSString *)sid;

+ (void)installRoutes:(IBHTTPServer *)server;  // 8080: GET /airplay/<id>/index.m3u8, seg<k>.ts
+ (NSDictionary *)debugState;                  // any thread

// Exposed for the playlist unit checks in /api/debug/airplay-hls.
+ (NSString *)expandCondensed:(NSString *)playlist;
@end

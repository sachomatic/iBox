#import <Foundation/Foundation.h>

@class IBAirPlayServer;

// AirPlay video "casting" (the AirPlay 1 HTTP API that modern iOS still uses toward a
// UxPlay-like receiver): Safari and AVPlayer apps send POST /play with an http(s) URL,
// which iBox plays itself through its usual player and HLS proxy, then drive it with
// /rate, /scrub, /stop and poll GET /playback-info. iBox reports state changes back
// as POST /event requests on the sender's /reverse (PTTH) socket.
//
// State is keyed by X-Apple-Session-ID and the /play uuid, never by socket: senders
// re-pair on new connections mid-session. One item plays at a time; the newest /play
// (from any sender) replaces it. When an item ends or the sender stops it, whatever
// iBox was playing before comes back.
@interface IBAirPlayVideo : NSObject
+ (void)installRoutes:(IBAirPlayServer *)server;
+ (NSDictionary *)debugState;  // any thread
// From the photo module, main thread: a picture is replacing what the TV shows (it
// ends a video; what played before AirPlay comes back after the pictures), or the
// picture was closed, by the user (Back: nothing comes back) or not (/stop, idle).
+ (void)photoWillShow;
+ (void)photoClosedByUser:(BOOL)byUser;
@end

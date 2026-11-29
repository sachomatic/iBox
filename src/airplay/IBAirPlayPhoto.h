#import <Foundation/Foundation.h>

@class IBAirPlayServer;

// AirPlay 1 photos: PUT /photo with a JPEG body, shown full screen on the TV.
// Whether iOS 16-26's Photos app still sends this (rather than mirroring) is not
// known; senders that do get it cheaply. X-Apple-AssetAction "cacheOnly" stores a
// picture ahead of time, "displayCached" shows a stored one (412 once evicted).
// Pictures are decoded with ImageIO straight to at most 1280 px: a 12 MP photo
// decoded at full size would take ~48 MB on a 512 MB phone.
@interface IBAirPlayPhoto : NSObject
+ (void)installRoutes:(IBAirPlayServer *)server;
+ (void)stopDisplay;   // main thread: POST /stop, a video starts
+ (NSDictionary *)debugState;
@end

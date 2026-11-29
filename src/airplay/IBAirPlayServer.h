#import <Foundation/Foundation.h>
#include "IBAirPlayPairing.h"

// AirPlay receiver front end on TCP port 7000: one socket carries RTSP/1.0 (/info,
// pairing, OPTIONS...) and HTTP/1.1 (/server-info, the video API), and every reply
// goes out in the protocol of its request. Connections stay open; state that must
// survive a sender re-pairing on a new socket lives in sessions keyed by
// X-Apple-Session-ID. Every request is kept in a ring buffer shown at
// GET /api/debug/airplay on port 8080, which is the trace for field tests.
//
// This file answers discovery, /info, /server-info and pairing; the video API
// (IBAirPlayVideo.m) and photos (IBAirPlayPhoto.m) add handlers with -route:path:handler:.

@class IBHTTPServer, IBAirPlayConnection, IBAirPlaySession;

@interface IBAirPlayRequest : NSObject
@property (nonatomic, copy) NSString *protocol;   // "RTSP/1.0", "HTTP/1.1"...
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *uri;        // as sent
@property (nonatomic, copy) NSString *path;       // without scheme, host and query
@property (nonatomic, copy) NSString *queryString;
@property (nonatomic, strong) NSDictionary *query;
@property (nonatomic, strong) NSDictionary *headers;  // lowercase names
@property (nonatomic, strong) NSData *body;
@property (nonatomic, strong) IBAirPlayConnection *connection;
@property (nonatomic, strong) IBAirPlaySession *session;  // nil without X-Apple-Session-ID
@property (nonatomic, readonly) BOOL isRTSP;
- (NSString *)header:(NSString *)name;  // case-insensitive
- (id)plistBody;  // binary or XML plist body, else nil
@end

@interface IBAirPlayResponse : NSObject
@property (nonatomic) NSInteger status;
@property (nonatomic, copy) NSString *reason;            // nil: the standard text for the status
@property (nonatomic, strong) NSMutableDictionary *headers;
@property (nonatomic, strong) NSData *body;
@property (nonatomic) BOOL closeAfter;                   // drop the connection once sent
// When set, the server stops reading requests after sending this response and runs
// the block on the connection's thread: the socket then belongs to it (PTTH /reverse).
@property (nonatomic, copy) void (^takeover)(IBAirPlayConnection *connection);
+ (instancetype)status:(NSInteger)status;
+ (instancetype)data:(NSData *)body type:(NSString *)type;
+ (instancetype)binaryPlist:(id)plist;
+ (instancetype)xmlPlist:(id)plist;
@end

@interface IBAirPlayConnection : NSObject
@property (nonatomic, readonly) NSInteger socketId;
@property (nonatomic, readonly, copy) NSString *peer;  // "192.168.1.20:52044"
@property (nonatomic, readonly, copy) NSString *peerHost;
@property (nonatomic, readonly) ib_ap_pair *pairing;
@property (atomic, strong) IBAirPlaySession *session;  // the last one seen on this socket (read by the debug page)
@property (nonatomic, readonly) NSUInteger requestCount;
- (BOOL)writeData:(NSData *)data;              // thread-safe raw write (event channel)
- (void)touch;                                 // counts as activity (keeps a busy taken-over socket from eviction)
- (void)setReadTimeout:(int)seconds;           // after a takeover: a reply that stalls midway fails the read
- (long)readBytes:(void *)buf length:(size_t)length;  // after a takeover; drains buffered bytes first
// After a takeover (PTTH, where iBox sends requests and the phone answers):
- (int)waitReadable:(int)timeoutMs;            // 1 data or EOF pending, 0 timeout, -1 error
- (NSInteger)readResponseHeaders:(NSDictionary **)headers body:(NSData **)body;  // status, -1 on EOF / garbage
- (void)close;                                 // shuts the socket down from any thread
@end

@interface IBAirPlaySession : NSObject
@property (nonatomic, readonly, copy) NSString *sessionID;
@property (nonatomic, readonly) NSTimeInterval created;
// Atomic: every request of the session's ~3 sockets (each on its own thread) updates
// them, and the debug page and handlers read them from other threads.
@property (atomic) NSTimeInterval lastSeen;
@property (atomic, copy) NSString *userAgent;
@property (atomic, copy) NSString *deviceID;          // X-Apple-Device-ID
@property (atomic, copy) NSString *clientName;
@property (nonatomic, readonly) NSMutableDictionary *state;  // for the feature stages (guard with @synchronized)
@end

typedef IBAirPlayResponse *(^IBAirPlayHandler)(IBAirPlayRequest *request);

@interface IBAirPlayServer : NSObject
+ (instancetype)shared;

// method "*" matches any method; path "*" any path, "/foo*" a prefix. Routes are
// tried in registration order; anything unmatched is logged and gets an empty 200.
- (void)route:(NSString *)method path:(NSString *)path handler:(IBAirPlayHandler)handler;

- (IBAirPlaySession *)sessionForID:(NSString *)sessionID create:(BOOL)create;
- (NSArray *)sessions;
// Adds a non-request entry to the trace (events sent on the reverse channel...).
- (void)logEvent:(NSString *)event connection:(IBAirPlayConnection *)c extra:(NSDictionary *)extra;

// Lifecycle, main thread. Settings: airplayEnabled ("0" = off), airplayRAOP ("0" =
// no _raop._tcp), airplayFeatures, airplayServerInfoFeatures.
+ (void)start;
+ (void)reconfigure;     // after an airplay* setting changed
+ (void)republish;       // after the app was suspended (Bonjour)
+ (void)ensureListening; // any thread: rebinds port 7000 if iOS took it away
+ (void)installDebugRoutes:(IBHTTPServer *)server;
@end

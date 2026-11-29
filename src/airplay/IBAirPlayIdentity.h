#import <Foundation/Foundation.h>
#include "IBAirPlayPairing.h"

// Who iBox is to AirPlay senders: the hardware address, the persistent Ed25519 key
// and "pi" UUID (iOS caches both, so they live in a file and never change), and the
// Bonjour TXT records built from them and from the runtime settings.
@interface IBAirPlayIdentity : NSObject
+ (instancetype)shared;

@property (nonatomic, readonly) NSString *name;        // Bonjour instance name ("iBox")
@property (nonatomic, readonly) NSString *deviceID;    // "58:55:CA:DB:72:D7" (en0)
@property (nonatomic, readonly) NSString *macCompact;  // "5855CADB72D7", for the _raop instance name
@property (nonatomic, readonly) NSString *pi;          // persistent UUID
@property (nonatomic, readonly) NSData *publicKey;     // 32-byte Ed25519 public key
@property (nonatomic, readonly) NSString *publicKeyHex;
@property (nonatomic, readonly) const ib_ap_identity *keys;

// Settings "airplayFeatures" (default 0x527FFEF7,0x0) and "airplayServerInfoFeatures"
// (default 0x27F), read on every call so experiments need no restart.
- (uint64_t)features;
- (NSString *)featuresTXT;  // "0x527FFEF7,0x0"
- (uint64_t)serverInfoFeatures;

// TXT records as ordered @[key, value] pairs (the order UxPlay uses, which iOS is
// known to accept), and their RFC 6763 wire bytes (also what /info returns).
- (NSArray *)airplayTXT;
- (NSArray *)raopTXT;
+ (NSData *)TXTData:(NSArray *)pairs;

+ (NSString *)sourceVersion;  // "220.68"
+ (NSString *)model;          // "AppleTV3,2"
@end

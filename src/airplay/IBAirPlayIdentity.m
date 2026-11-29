#import "IBAirPlayIdentity.h"
#import "IBCore.h"
#include <ifaddrs.h>
#include <net/if_dl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

@implementation IBAirPlayIdentity {
    ib_ap_identity _keys;
}

+ (instancetype)shared {
    static IBAirPlayIdentity *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [IBAirPlayIdentity new]; });
    return shared;
}

+ (NSString *)sourceVersion { return @"220.68"; }
+ (NSString *)model { return @"AppleTV3,2"; }

static NSString *IdentityPath(void) {
    NSString *lib = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    return [[lib stringByAppendingPathComponent:@"iBox"] stringByAppendingPathComponent:@"airplay-identity.plist"];
}

// The Wi-Fi hardware address: iOS 6 still returns the real one through AF_LINK
// (masking started with iOS 7). Senders only need it to be stable and unique.
static BOOL ReadMAC(uint8_t mac[6]) {
    struct ifaddrs *ifs = NULL;
    BOOL found = NO;
    if (getifaddrs(&ifs) != 0) return NO;
    for (struct ifaddrs *i = ifs; i && !found; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_LINK || strcmp(i->ifa_name, "en0") != 0) continue;
        struct sockaddr_dl *dl = (struct sockaddr_dl *)i->ifa_addr;
        if (dl->sdl_alen != 6) continue;
        memcpy(mac, LLADDR(dl), 6);
        found = (mac[0] | mac[1] | mac[2] | mac[3] | mac[4] | mac[5]) != 0;
    }
    freeifaddrs(ifs);
    return found;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    NSString *path = IdentityPath();
    NSMutableDictionary *stored = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] ?: [NSMutableDictionary dictionary];
    BOOL dirty = NO;

    NSData *seed = stored[@"seed"];
    if (![seed isKindOfClass:[NSData class]] || seed.length != 32) {
        uint8_t bytes[32];
        arc4random_buf(bytes, sizeof bytes);
        seed = [NSData dataWithBytes:bytes length:sizeof bytes];
        stored[@"seed"] = seed;
        dirty = YES;
    }
    NSString *pi = stored[@"pi"];
    if (![pi isKindOfClass:[NSString class]] || pi.length < 32) {
        CFUUIDRef u = CFUUIDCreate(NULL);
        pi = [CFBridgingRelease(CFUUIDCreateString(NULL, u)) lowercaseString];
        CFRelease(u);
        stored[@"pi"] = pi;
        dirty = YES;
    }
    uint8_t mac[6];
    if (!ReadMAC(mac)) {
        // No en0 (should not happen): a random, locally administered, stable address.
        NSData *saved = stored[@"mac"];
        if ([saved isKindOfClass:[NSData class]] && saved.length == 6) {
            memcpy(mac, saved.bytes, 6);
        } else {
            arc4random_buf(mac, 6);
            mac[0] = (uint8_t)((mac[0] & 0xFE) | 0x02);
            stored[@"mac"] = [NSData dataWithBytes:mac length:6];
            dirty = YES;
        }
    }
    if (dirty) {
        [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        if (![stored writeToFile:path atomically:YES]) NSLog(@"iBox: AirPlay: cannot save %@", path);
    }

    ib_ap_identity_init(&_keys, seed.bytes);
    _pi = [pi copy];
    _name = @"iBox";
    _deviceID = [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X", mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]];
    _macCompact = [_deviceID stringByReplacingOccurrencesOfString:@":" withString:@""];
    _publicKey = [NSData dataWithBytes:_keys.public_key length:32];
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < 32; i++) [hex appendFormat:@"%02x", _keys.public_key[i]];
    _publicKeyHex = hex;
    return self;
}

- (const ib_ap_identity *)keys { return &_keys; }

// Accepts "0x527FFEF7,0x0" (the TXT form: low 32 bits, high 32 bits) or one number.
static uint64_t ParseFeatures(NSString *s, uint64_t fallback) {
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!s.length) return fallback;
    NSArray *parts = [s componentsSeparatedByString:@","];
    char *end = NULL;
    uint64_t low = strtoull([parts[0] UTF8String], &end, 0);
    if (end == [parts[0] UTF8String]) return fallback;
    if (parts.count < 2) return low;
    uint64_t high = strtoull([parts[1] UTF8String], NULL, 0);
    return (low & 0xFFFFFFFFull) | (high << 32);
}

- (uint64_t)features {
    // UxPlay's -hls set: video, photo, HLS, screen (bit 7), audio, legacy pairing
    // without PIN (bit 27 off), no HomeKit / CoreUtils pairing, no HEVC.
    return ParseFeatures([IBSettings get:@"airplayFeatures"], 0x527FFEF7ull);
}

- (NSString *)featuresTXT {
    uint64_t f = [self features];
    return [NSString stringWithFormat:@"0x%X,0x%X", (unsigned)(f & 0xFFFFFFFFu), (unsigned)(f >> 32)];
}

- (uint64_t)serverInfoFeatures {
    // 0x27F is what UxPlay answers (its maintainer: it "stopped the fp-setup2
    // request"); java-airplay uses 0x77. A/B knob for field tests.
    return ParseFeatures([IBSettings get:@"airplayServerInfoFeatures"], 0x27Full);
}

- (NSArray *)airplayTXT {
    return @[@[@"deviceid", self.deviceID], @[@"features", [self featuresTXT]], @[@"pw", @"false"],
             @[@"flags", @"0x4"], @[@"model", [IBAirPlayIdentity model]], @[@"pk", self.publicKeyHex],
             @[@"pi", self.pi], @[@"srcvers", [IBAirPlayIdentity sourceVersion]], @[@"vv", @"2"]];
}

- (NSArray *)raopTXT {
    return @[@[@"ch", @"2"], @[@"cn", @"0,1,2,3"], @[@"da", @"true"], @[@"et", @"0,3,5"], @[@"vv", @"2"],
             @[@"ft", [self featuresTXT]], @[@"am", [IBAirPlayIdentity model]], @[@"md", @"0,1,2"],
             @[@"rhd", @"5.6.0.0"], @[@"pw", @"false"], @[@"sf", @"0x4"], @[@"sr", @"44100"], @[@"ss", @"16"],
             @[@"sv", @"false"], @[@"tp", @"UDP"], @[@"txtvers", @"1"], @[@"vs", [IBAirPlayIdentity sourceVersion]],
             @[@"vn", @"65537"], @[@"pk", self.publicKeyHex]];
}

+ (NSData *)TXTData:(NSArray *)pairs {
    NSMutableData *d = [NSMutableData data];
    for (NSArray *kv in pairs) {
        NSData *entry = [[NSString stringWithFormat:@"%@=%@", kv[0], kv[1]] dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t len = (uint8_t)MIN(entry.length, 255u);
        [d appendBytes:&len length:1];
        [d appendBytes:entry.bytes length:len];
    }
    return d;
}

@end

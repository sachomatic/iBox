#import "IBAirPlayPhoto.h"
#import "IBAirPlayServer.h"
#import "IBAirPlayVideo.h"
#import "IBTV.h"
#import "IBPlayer.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

static const CGFloat kMaxPixels = 1280;          // the TV output is at most 1280x720
static const NSUInteger kCacheEntries = 8;       // what a slideshow sends ahead, as re-encoded 1280 px JPEGs
static const NSTimeInterval kIdleClose = 30 * 60;  // a still picture left for hours marks old TVs; no screensaver over overlays
// ImageIO scales a JPEG down while decoding it, but decodes PNG, GIF, TIFF... at full
// size first: a small PNG that claims 30000x30000 would ask for 3.6 GB. Phone photos
// are JPEG up to 48 MP; screenshots and other formats are far below this.
static const double kMaxJPEGPixels = 120e6;
static const double kMaxOtherPixels = 24e6;  // 96 MB as a bitmap

/* ================= view ================= */

@interface IBAirPlayPhotoView : UIView
@property (nonatomic, strong) UILabel *banner;
- (void)showImage:(CGImageRef)image transition:(NSString *)transition;
@end

@implementation IBAirPlayPhotoView
- (instancetype)init {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.backgroundColor = [UIColor blackColor];
    self.layer.contentsGravity = kCAGravityResizeAspect;
    _banner = [[UILabel alloc] init];
    _banner.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
    _banner.textColor = [UIColor whiteColor];
    _banner.textAlignment = NSTextAlignmentCenter;
    _banner.text = @"AirPlay photo — Back to close";
    [self addSubview:_banner];
    [UIView animateWithDuration:0.6 delay:4 options:0 animations:^{ self.banner.alpha = 0; } completion:nil];
    return self;
}
- (void)layoutSubviews {
    CGFloat fs = MAX(15, roundf(self.bounds.size.height * 0.03));
    self.banner.font = IBFont(fs, YES);
    self.banner.frame = CGRectMake(0, self.bounds.size.height - fs * 3.5, self.bounds.size.width, fs * 2.2);
}
- (void)showImage:(CGImageRef)image transition:(NSString *)transition {
    NSString *t = [transition lowercaseString] ?: @"";
    if (self.layer.contents && ![t isEqualToString:@"none"]) {
        CATransition *anim = [CATransition animation];
        anim.duration = 0.6;
        if ([t hasPrefix:@"slide"]) {
            anim.type = kCATransitionPush;
            anim.subtype = [t hasSuffix:@"right"] ? kCATransitionFromLeft : kCATransitionFromRight;
        } else {
            anim.type = kCATransitionFade;  // "Dissolve" and anything unknown
        }
        [self.layer addAnimation:anim forKey:@"photo"];
    }
    self.layer.contents = (__bridge id)image;
}
@end

/* ================= decoding ================= */

// Decodes to at most kMaxPixels on the long side, EXIF orientation applied, into a
// ready bitmap (so the main thread only swaps layer contents). NULL: not a format
// iOS 6's ImageIO reads (HEIC, WebP...).
static CGImageRef CreateDisplayImage(NSData *data, NSString **tooBig) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NULL;
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    double w0 = [props[(id)kCGImagePropertyPixelWidth] doubleValue], h0 = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
    NSString *type = (__bridge NSString *)CGImageSourceGetType(src);
    BOOL jpeg = [type isEqualToString:@"public.jpeg"];
    if (w0 * h0 > (jpeg ? kMaxJPEGPixels : kMaxOtherPixels)) {
        if (tooBig) *tooBig = [NSString stringWithFormat:@"%.0fx%.0f", w0, h0];
        CFRelease(src);
        return NULL;
    }
    NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                           (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                           (id)kCGImageSourceThumbnailMaxPixelSize: @(kMaxPixels),
                           (id)kCGImageSourceShouldCache: @NO};
    CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!thumb) return NULL;
    size_t w = CGImageGetWidth(thumb), h = CGImageGetHeight(thumb);
    CGImageRef decoded = NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), thumb);
        decoded = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    CGImageRelease(thumb);
    return decoded;
}

static NSData *EncodeJPEG(CGImageRef image) {
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    if (!dst) return nil;
    CGImageDestinationAddImage(dst, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.88});
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst);
    return ok ? out : nil;
}

static NSString *FormatName(NSData *d) {
    const unsigned char *b = d.bytes;
    if (d.length >= 12 && memcmp(b + 4, "ftyp", 4) == 0) return @"HEIC";
    if (d.length >= 12 && memcmp(b, "RIFF", 4) == 0 && memcmp(b + 8, "WEBP", 4) == 0) return @"WebP";
    return nil;
}

/* ================= module ================= */

static IBAirPlayPhotoView *gView;
static NSTimer *gIdleTimer;
static NSMutableArray *gCache;  // @{key, jpeg}, most recent last
static NSLock *gDecodeLock;     // one big decode at a time (memory)
static NSMutableDictionary *gStats;
static BOOL gClosingForSender;  // the overlay is being closed by /stop, a video or the idle timer, not by Back

@implementation IBAirPlayPhoto

static void CachePut(NSString *key, NSData *jpeg) {
    if (!key.length || !jpeg) return;
    @synchronized (gCache) {
        for (NSUInteger i = 0; i < gCache.count; i++) {
            if ([gCache[i][@"key"] isEqualToString:key]) { [gCache removeObjectAtIndex:i]; break; }
        }
        [gCache addObject:@{@"key": key, @"jpeg": jpeg}];
        while (gCache.count > kCacheEntries) [gCache removeObjectAtIndex:0];
    }
}

static NSData *CacheGet(NSString *key) {
    if (!key.length) return nil;
    @synchronized (gCache) {
        for (NSUInteger i = 0; i < gCache.count; i++) {
            NSDictionary *e = gCache[i];
            if ([e[@"key"] isEqualToString:key]) {
                [gCache removeObjectAtIndex:i];
                [gCache addObject:e];  // most recently used
                return e[@"jpeg"];
            }
        }
    }
    return nil;
}

static void Stat(NSString *k, id v) {
    @synchronized (gStats) { if (v) gStats[k] = v; else [gStats removeObjectForKey:k]; }
}

+ (void)idleTimeout {
    [self stopDisplay];
}

// Main thread.
+ (void)display:(CGImageRef)image transition:(NSString *)transition {
    IBTV *tv = [IBTV shared];
    if (!gView || tv.overlay != gView) {
        // A picture replaces a video (one at a time on the TV); music keeps playing under
        // it. What was playing comes back after the pictures, as after an AirPlay video.
        [IBAirPlayVideo photoWillShow];
        if (tv.player.currentMedia && !tv.player.currentMedia.audioOnly) [tv.player stop];
        gView = [[IBAirPlayPhotoView alloc] init];
        [tv showOverlay:gView keys:nil onClose:^{
            gView = nil;
            [gIdleTimer invalidate];
            gIdleTimer = nil;
            [IBAirPlayVideo photoClosedByUser:!gClosingForSender];
        }];
    }
    [gView showImage:image transition:transition];
    [gIdleTimer invalidate];
    gIdleTimer = [NSTimer scheduledTimerWithTimeInterval:kIdleClose target:self selector:@selector(idleTimeout) userInfo:nil repeats:NO];
}

+ (void)stopDisplay {
    if (!gView || [IBTV shared].overlay != gView) return;
    gClosingForSender = YES;
    [[IBTV shared] dismissOverlay];
    gClosingForSender = NO;
}

+ (NSDictionary *)debugState {
    NSMutableDictionary *d;
    @synchronized (gStats) { d = [gStats mutableCopy] ?: [NSMutableDictionary dictionary]; }
    NSMutableArray *keys = [NSMutableArray array];
    @synchronized (gCache) { for (NSDictionary *e in gCache) [keys addObject:@{@"key": e[@"key"], @"bytes": @([e[@"jpeg"] length])}]; }
    d[@"cached"] = keys;
    __block BOOL showing = NO;
    void (^check)(void) = ^{ showing = gView && [IBTV shared].overlay == gView; };
    if ([NSThread isMainThread]) check(); else dispatch_sync(dispatch_get_main_queue(), check);
    d[@"showing"] = @(showing);
    return d;
}

+ (void)showOnMain:(CGImageRef)image transition:(NSString *)transition {
    CGImageRetain(image);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self display:image transition:transition];
        CGImageRelease(image);
    });
}

+ (void)installRoutes:(IBAirPlayServer *)server {
    gCache = [NSMutableArray array];
    gDecodeLock = [NSLock new];
    gStats = [NSMutableDictionary dictionary];

    [server route:@"PUT" path:@"/photo" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        NSString *key = [req header:@"X-Apple-AssetKey"];
        NSString *action = [req header:@"X-Apple-AssetAction"] ?: @"";
        NSString *transition = [req header:@"X-Apple-Transition"];
        Stat(@"lastKey", key ?: @"");
        Stat(@"lastAction", action);
        Stat(@"lastTransition", transition ?: @"");

        if ([action isEqualToString:@"displayCached"]) {
            NSData *jpeg = CacheGet(key);
            if (!jpeg) {
                Stat(@"lastResult", @"412 not cached");
                return [IBAirPlayResponse status:412];  // the sender then PUTs the picture again
            }
            CGImageRef img = CreateDisplayImage(jpeg, NULL);
            if (!img) return [IBAirPlayResponse status:500];
            [self showOnMain:img transition:transition];
            CGImageRelease(img);
            Stat(@"lastResult", @"shown from cache");
            return [IBAirPlayResponse status:200];
        }
        if (!req.body.length) return [IBAirPlayResponse status:400];

        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        NSString *tooBig = nil;
        [gDecodeLock lock];
        CGImageRef img = CreateDisplayImage(req.body, &tooBig);
        [gDecodeLock unlock];
        Stat(@"lastBytes", @(req.body.length));
        Stat(@"decodeMs", @((int)((CFAbsoluteTimeGetCurrent() - t0) * 1000)));
        if (!img) {
            NSString *format = FormatName(req.body);
            NSString *msg = tooBig ? [NSString stringWithFormat:@"This photo is too large to show on this TV box (%@)", tooBig]
                          : format ? [NSString stringWithFormat:@"This photo is %@, which this TV box can't show (it needs JPEG)", format]
                                   : @"This photo's format can't be shown on this TV box";
            Stat(@"lastResult", msg);
            dispatch_async(dispatch_get_main_queue(), ^{ [[IBTV shared] toast:msg]; });
            return [IBAirPlayResponse status:415];
        }
        Stat(@"lastSize", [NSString stringWithFormat:@"%zux%zu", CGImageGetWidth(img), CGImageGetHeight(img)]);

        if ([action isEqualToString:@"cacheOnly"]) {
            CachePut(key, EncodeJPEG(img));  // decoded now, while the current picture is on screen
            CGImageRelease(img);
            Stat(@"lastResult", @"cached");
            return [IBAirPlayResponse status:200];
        }
        [self showOnMain:img transition:transition];
        if (key.length) {
            // Keep it for a later displayCached; re-encoding is not needed for the reply.
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                CachePut(key, EncodeJPEG(img));
                CGImageRelease(img);
            });
        } else {
            CGImageRelease(img);
        }
        Stat(@"lastResult", @"shown");
        return [IBAirPlayResponse status:200];
    }];

    // Asked before a slideshow; slideshows themselves (PUT /slideshows/1 and pictures
    // pulled over the reverse channel) are not implemented and stay in the trace.
    [server route:@"GET" path:@"/slideshow-features" handler:^IBAirPlayResponse *(IBAirPlayRequest *req) {
        return [IBAirPlayResponse xmlPlist:@{@"themes": @[@{@"key": @"Dissolve", @"name": @"Dissolve"}]}];
    }];
}

@end

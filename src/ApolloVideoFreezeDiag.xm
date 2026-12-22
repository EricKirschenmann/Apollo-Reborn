// ApolloVideoFreezeDiag — LOGGING ONLY, for upstream issue #1950. Not for release.
//
// The reporter's recording shows an inline video whose picture stops for ~1.7 s
// shortly after a post opens while its progress bar keeps moving: the player's
// clock runs, the picture doesn't update. Nothing in the log said so. This
// watches every inline video for its first seconds after -play, compares the
// picture on the player layer with the player's clock, and logs what changed
// around the moment they part. It changes no playback state.
//
// Output, all tagged [VideoFreezeDiag] (settings > export debug logs):
//   watch start / changed / event lines  the timeline of one video
//   PICTURE FROZEN / PICTURE BACK        the bug, with how long and how far it skipped
//   watch end                            one-line summary
// A watch that saw a freeze is also written to the persistent login diagnostics,
// so it is still in the export after a force-quit.

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import "ApolloCommon.h"
#import "ApolloState.h"
#import "ApolloSwiftRuntime.h"

extern AVPlayer *ApolloVideoUnmute_GetPlayerFromVideoNode(id videoNode);

@interface ASVideoNode : NSObject
@end

static const NSTimeInterval kSampleInterval = 0.1;
static const NSTimeInterval kWatchSeconds = 10.0;
// A frozen picture keeps the watch open past kWatchSeconds, up to this long.
static const NSTimeInterval kWatchMaxSeconds = 30.0;
static const NSTimeInterval kFreezeSeconds = 0.6;
static const NSUInteger kMaxWatches = 4;

#pragma mark - Reading the picture

typedef struct {
    BOOL valid;          // a picture was available
    uint32_t surfaceID;  // which buffer is on the layer
    uint32_t seed;       // bumped when that buffer is rewritten
    uint64_t hash;       // sparse hash of the brightness plane, 0 if unreadable
} ApolloFreezePicture;

static ApolloFreezePicture ApolloFreezeReadPicture(AVPlayerLayer *layer) {
    ApolloFreezePicture picture = {NO, 0, 0, 0};
    if (@available(iOS 16.0, *)) {
        CVPixelBufferRef buffer = [layer copyDisplayedPixelBuffer];
        if (!buffer) return picture;
        picture.valid = YES;
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(buffer);
        if (surface) {
            picture.surfaceID = IOSurfaceGetID(surface);
            picture.seed = IOSurfaceGetSeed(surface);
        }
        // Hash only plain bi-planar formats: a compressed surface's bytes can't
        // be indexed by row.
        OSType format = CVPixelBufferGetPixelFormatType(buffer);
        BOOL readable = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
        if (readable && CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
            const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
            size_t rows = CVPixelBufferGetHeightOfPlane(buffer, 0);
            if (base && stride && rows) {
                uint64_t hash = 1469598103934665603ULL; // FNV-1a
                for (size_t y = 0; y < 24; y++) {
                    const uint8_t *row = base + (rows * y / 24) * stride;
                    for (size_t x = 0; x < 24; x++) {
                        hash = (hash ^ row[stride * x / 24]) * 1099511628211ULL;
                    }
                }
                picture.hash = hash ?: 1;
            }
            CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        }
        CVPixelBufferRelease(buffer);
    }
    return picture;
}

// The pixels decide when they can be read; otherwise the buffer's identity does.
static BOOL ApolloFreezeSamePicture(ApolloFreezePicture a, ApolloFreezePicture b) {
    if (!a.valid || !b.valid) return NO;
    if (a.hash && b.hash) return a.hash == b.hash;
    return a.surfaceID != 0 && a.surfaceID == b.surfaceID && a.seed == b.seed;
}

#pragma mark - One video's watch

@interface ApolloVideoFreezeWatch : NSObject
@property (nonatomic, weak) id node;
@property (nonatomic, weak) AVPlayer *player;
@property (nonatomic, weak) AVPlayerItem *item;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSMutableString *history;
@property (nonatomic, copy) NSString *lastState;
@property (nonatomic, assign) CFTimeInterval start;
@property (nonatomic, assign) CFTimeInterval lastSample;
@property (nonatomic, assign) CFTimeInterval pictureSince;   // when the current picture appeared
@property (nonatomic, assign) double pictureClock;           // the player's clock at that moment
@property (nonatomic, assign) ApolloFreezePicture picture;
@property (nonatomic, assign) BOOL frozen;
@property (nonatomic, assign) NSUInteger freezes, pictures, samples, noPicture;
@property (nonatomic, assign) double longestFreeze, slowestRead, slowestTick;
@end

static NSMutableArray<ApolloVideoFreezeWatch *> *sWatches; // main thread only

static double ApolloFreezeSeconds(CMTime time) {
    return CMTIME_IS_NUMERIC(time) ? CMTimeGetSeconds(time) : -1.0;
}

static AVPlayerLayer *ApolloFreezePlayerLayer(id node) {
    if (![node respondsToSelector:@selector(playerLayer)]) return nil;
    id layer = ((id (*)(id, SEL))objc_msgSend)(node, @selector(playerLayer));
    return [layer isKindOfClass:AVPlayerLayer.class] ? layer : nil;
}

static UIView *ApolloFreezeNodeView(id node) {
    if (![node respondsToSelector:@selector(isNodeLoaded)]
        || !((BOOL (*)(id, SEL))objc_msgSend)(node, @selector(isNodeLoaded))) return nil;
    return ((UIView *(*)(id, SEL))objc_msgSend)(node, @selector(view));
}

static BOOL ApolloFreezeIsHeader(id node) {
    id owner = [node respondsToSelector:@selector(supernode)]
        ? ((id (*)(id, SEL))objc_msgSend)(node, @selector(supernode)) : nil;
    return owner && ApolloReadBoolIvar(owner, "isShownInCommentsHeader", NO);
}

// Heat, Low Power Mode or a nearly empty battery can slow the phone down.
static NSString *ApolloFreezePhoneState(void) {
    UIDevice *device = UIDevice.currentDevice;
    NSProcessInfo *process = NSProcessInfo.processInfo;
    return [NSString stringWithFormat:@"battery=%.0f%% charging=%d lowPower=%d thermal=%ld",
            device.batteryLevel * 100.0f, device.batteryState == UIDeviceBatteryStateCharging,
            process.lowPowerModeEnabled, (long)process.thermalState];
}

@implementation ApolloVideoFreezeWatch

- (void)note:(NSString *)text {
    double clock = self.player ? ApolloFreezeSeconds(self.player.currentTime) : -1.0;
    NSString *line = [NSString stringWithFormat:@"+%.2fs clock=%.2f %@",
                      CACurrentMediaTime() - self.start, clock, text];
    ApolloLog(@"[VideoFreezeDiag] node=%p %@", self.node, line);
    // The freeze itself and the summary always make it into the saved history.
    if (self.history.length < 8000 || [text hasPrefix:@"PICTURE"] || [text hasPrefix:@"watch end"]) [self.history appendFormat:@" | %@", line];
}

// Everything that could stop the picture while the clock runs, as one string:
// logged only when it differs from the last sample.
- (NSString *)stateWithLayer:(AVPlayerLayer *)layer view:(UIView *)view {
    AVPlayer *player = self.player;
    AVPlayerItem *item = player.currentItem;
    NSMutableString *tracks = [NSMutableString string];
    if (item.status == AVPlayerItemStatusReadyToPlay) {
        for (AVPlayerItemTrack *track in item.tracks) {
            if ([track.assetTrack.mediaType isEqualToString:AVMediaTypeVideo]) {
                [tracks appendFormat:@"%d", track.enabled];
            }
        }
    }
    CALayer *host = layer.superlayer;
    CALayer *top = layer;
    BOOL hidden = NO;
    float opacity = 1.0f;
    while (top) {
        hidden = hidden || top.hidden;
        opacity *= top.opacity;
        if (!top.superlayer) break;
        top = top.superlayer;
    }
    CGSize size = item.presentationSize;
    return [NSString stringWithFormat:
            @"rate=%.2f control=%ld wait=%@ item=%p/%ld keepUp=%d empty=%d muted=%d "
             "layer=%p ready=%d host=%p inNode=%d inWindow=%d hidden=%d opacity=%.2f gravity=%@ "
             "frame=%.0fx%.0f layerPlayer=%d video=%.0fx%.0f tracks=%@",
            player.rate, (long)player.timeControlStatus, player.reasonForWaitingToPlay ?: @"-",
            item, (long)item.status, item.playbackLikelyToKeepUp, item.playbackBufferEmpty, player.muted,
            layer, layer.readyForDisplay, host, view && host == view.layer,
            view.window != nil,
            hidden, opacity, layer.videoGravity ?: @"-",
            layer.bounds.size.width, layer.bounds.size.height, layer.player == player,
            size.width, size.height, tracks.length ? tracks : @"-"];
}

- (void)noteAccessLog:(NSString *)why {
    AVPlayerItem *item = self.item;
    AVPlayerItemAccessLogEvent *event = item.accessLog.events.lastObject;
    if (!event) return;
    [self note:[NSString stringWithFormat:@"%@ access: events=%lu indicated=%.0f observed=%.0f switch=%.0f dropped=%ld stalls=%ld startup=%.2f",
                why, (unsigned long)item.accessLog.events.count, event.indicatedBitrate, event.observedBitrate,
                event.switchBitrate, (long)event.numberOfDroppedVideoFrames, (long)event.numberOfStalls, event.startupTime]];
}

- (void)attachPlayer:(AVPlayer *)player {
    AVPlayerItem *item = player.currentItem;
    if (player == self.player && item == self.item) return;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self];
    self.player = player;
    self.item = item;
    self.picture = (ApolloFreezePicture){NO, 0, 0, 0};
    self.frozen = NO;
    if (!item) return;
    [self note:[NSString stringWithFormat:@"player=%p item=%p", player, item]];
    for (NSString *name in @[AVPlayerItemTimeJumpedNotification, AVPlayerItemPlaybackStalledNotification,
                             AVPlayerItemNewAccessLogEntryNotification, AVPlayerItemNewErrorLogEntryNotification,
                             AVPlayerItemDidPlayToEndTimeNotification]) {
        [center addObserver:self selector:@selector(itemEvent:) name:name object:item];
    }
}

// Some of these are posted off the main thread.
- (void)itemEvent:(NSNotification *)notification {
    NSString *name = notification.name;
    __weak ApolloVideoFreezeWatch *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        ApolloVideoFreezeWatch *watch = weakSelf;
        if (!watch.timer) return;
        if ([name isEqualToString:AVPlayerItemNewAccessLogEntryNotification]) [watch noteAccessLog:@"new entry"];
        else [watch note:[@"event " stringByAppendingString:name]];
    });
}

- (void)begin {
    self.start = self.lastSample = CACurrentMediaTime();
    self.history = [NSMutableString string];
    [self note:[NSString stringWithFormat:@"watch start %@ smoothing=%d iOS=%@ %@",
                ApolloFreezeIsHeader(self.node) ? @"post header" : @"feed", sFeedVideoScrollSmoothing,
                UIDevice.currentDevice.systemVersion, ApolloFreezePhoneState()]];
    __weak ApolloVideoFreezeWatch *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:kSampleInterval repeats:YES block:^(NSTimer *timer) {
        ApolloVideoFreezeWatch *watch = weakSelf;
        if (watch) [watch sample];
        else [timer invalidate];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)endWithReason:(NSString *)reason {
    if (!self.timer) return;
    [self.timer invalidate];
    self.timer = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (self.frozen) {
        self.longestFreeze = MAX(self.longestFreeze, CACurrentMediaTime() - self.pictureSince);
    }
    if (self.freezes) [self noteAccessLog:@"end"];
    [self note:[NSString stringWithFormat:@"watch end (%@) freezes=%lu longest=%.2fs pictures=%lu/%lu noPicture=%lu slowestRead=%.1fms slowestTick=%.0fms",
                reason, (unsigned long)self.freezes, self.longestFreeze, (unsigned long)self.pictures,
                (unsigned long)self.samples, (unsigned long)self.noPicture, self.slowestRead * 1000.0, self.slowestTick * 1000.0]];
    if (self.freezes) ApolloAppendLoginDiag([@"[VideoFreezeDiag]" stringByAppendingString:self.history]);
    [sWatches removeObject:self];
}

- (void)sample {
    id node = self.node;
    if (!node) { [self endWithReason:@"node gone"]; return; }
    CFTimeInterval now = CACurrentMediaTime();
    // A late tick means the main thread was busy, which is a different problem.
    double late = now - self.lastSample;
    self.lastSample = now;
    self.slowestTick = MAX(self.slowestTick, late);
    if (late > 0.35) [self note:[NSString stringWithFormat:@"main thread busy: %.0fms between samples", late * 1000.0]];

    AVPlayer *player = ApolloVideoUnmute_GetPlayerFromVideoNode(node);
    AVPlayerLayer *layer = ApolloFreezePlayerLayer(node);
    UIView *view = ApolloFreezeNodeView(node);
    [self attachPlayer:player];

    NSString *state = [self stateWithLayer:layer view:view];
    if (![state isEqualToString:self.lastState]) {
        self.lastState = state;
        [self note:[@"changed " stringByAppendingString:state]];
    }

    // A closed post's player runs on until its node is freed, and a backgrounded
    // app's layer drops its picture. Neither is a freeze anyone can see.
    BOOL onScreen = view.window && !layer.hidden
        && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    if (onScreen && player && layer && player.rate > 0.0f
        && player.timeControlStatus == AVPlayerTimeControlStatusPlaying) {
        [self comparePictureOnLayer:layer player:player now:now];
    } else {
        // Paused, waiting or off screen: a still picture is expected.
        self.picture = (ApolloFreezePicture){NO, 0, 0, 0};
        if (self.frozen) {
            self.longestFreeze = MAX(self.longestFreeze, now - self.pictureSince);
            [self note:@"paused, closed or left the app while the picture was frozen"];
            self.frozen = NO;
        }
    }

    NSTimeInterval age = now - self.start;
    if (age >= kWatchMaxSeconds || (age >= kWatchSeconds && !self.frozen)) [self endWithReason:@"time"];
}

- (void)comparePictureOnLayer:(AVPlayerLayer *)layer player:(AVPlayer *)player now:(CFTimeInterval)now {
    ApolloFreezePicture picture = ApolloFreezeReadPicture(layer);
    self.slowestRead = MAX(self.slowestRead, CACurrentMediaTime() - now);
    self.samples++;
    double clock = ApolloFreezeSeconds(player.currentTime);
    if (!picture.valid) { self.noPicture++; }

    // No picture at all while playing counts as "same" once one has been seen.
    BOOL same = self.picture.valid && (!picture.valid || ApolloFreezeSamePicture(self.picture, picture));
    if (!same) {
        if (self.frozen) {
            double seconds = now - self.pictureSince;
            self.longestFreeze = MAX(self.longestFreeze, seconds);
            [self note:[NSString stringWithFormat:@"PICTURE BACK after %.2fs, clock moved %.2fs surface=%u",
                        seconds, clock - self.pictureClock, picture.surfaceID]];
            [self noteAccessLog:@"back"];
            self.frozen = NO;
        }
        if (picture.valid) {
            if (self.pictures++ == 0) [self note:@"first picture"];
            self.picture = picture;
            self.pictureSince = now;
            self.pictureClock = clock;
        }
        return;
    }
    // The clock must have moved too; a loop restart moves it backwards.
    if (!self.frozen && now - self.pictureSince >= kFreezeSeconds && clock - self.pictureClock >= kFreezeSeconds * 0.6) {
        self.frozen = YES;
        self.freezes++;
        [self note:[NSString stringWithFormat:@"PICTURE FROZEN since +%.2fs (clock %.2f) hasPicture=%d surface=%u seed=%u hash=%d %@",
                    self.pictureSince - self.start, self.pictureClock, picture.valid, picture.surfaceID,
                    picture.seed, picture.hash != 0, self.lastState]];
        [self note:ApolloFreezePhoneState()];
        [self noteAccessLog:@"frozen"];
    }
}

- (void)dealloc {
    [_timer invalidate];
}

@end

#pragma mark - Hooks

static ApolloVideoFreezeWatch *ApolloFreezeWatchForNode(id node) {
    for (ApolloVideoFreezeWatch *watch in sWatches) {
        if (watch.node == node) return watch;
    }
    return nil;
}

static void ApolloFreezeNoteCall(id node, NSString *call) {
    if (!NSThread.isMainThread || !sWatches.count) return;
    [ApolloFreezeWatchForNode(node) note:call];
}

%group VideoFreezeDiag

%hook ASVideoNode

- (void)play {
    if (NSThread.isMainThread) {
        ApolloVideoFreezeWatch *watch = ApolloFreezeWatchForNode(self);
        if (watch) {
            [watch note:@"call play"];
        } else if (sWatches.count < kMaxWatches) {
            watch = [ApolloVideoFreezeWatch new];
            watch.node = self;
            [sWatches addObject:watch];
            [watch begin];
        }
    }
    %orig;
}

- (void)pause {
    ApolloFreezeNoteCall(self, @"call pause");
    %orig;
}

- (void)setPlayer:(id)player {
    ApolloFreezeNoteCall(self, [NSString stringWithFormat:@"call setPlayer %p", player]);
    %orig;
}

- (void)setPlayerLayer:(id)layer {
    ApolloFreezeNoteCall(self, [NSString stringWithFormat:@"call setPlayerLayer %p", layer]);
    %orig;
}

- (void)didEnterVisibleState {
    ApolloFreezeNoteCall(self, @"call didEnterVisibleState");
    %orig;
}

- (void)didExitVisibleState {
    ApolloFreezeNoteCall(self, @"call didExitVisibleState");
    %orig;
}

- (void)didExitPreloadState {
    ApolloFreezeNoteCall(self, @"call didExitPreloadState");
    %orig;
}

%end

%end

%ctor {
    sWatches = [NSMutableArray array];
    Class videoNodeClass = objc_getClass("ASVideoNode");
    SEL needed[] = {@selector(play), @selector(pause), @selector(setPlayer:), @selector(setPlayerLayer:),
                    @selector(didEnterVisibleState), @selector(didExitVisibleState), @selector(didExitPreloadState)};
    for (size_t i = 0; i < sizeof(needed) / sizeof(needed[0]); i++) {
        if (![videoNodeClass instancesRespondToSelector:needed[i]]) {
            ApolloLog(@"[VideoFreezeDiag] ctor: ASVideoNode=%p lacks %@ — logging disabled",
                      videoNodeClass, NSStringFromSelector(needed[i]));
            return;
        }
    }
    // batteryLevel reads -1 without this.
    dispatch_async(dispatch_get_main_queue(), ^{
        UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    });
    %init(VideoFreezeDiag, ASVideoNode = videoNodeClass);
    ApolloLog(@"[VideoFreezeDiag] logging installed (#1950)");
}

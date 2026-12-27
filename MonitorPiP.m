#import "MonitorPiP.h"
#import "Localization.h"
#import "Telemetry.h"
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

const NSUInteger MonitorPiPMaximumMetrics = 6;

@interface MonitorPiPSurface : UIView
@end
@implementation MonitorPiPSurface
+ (Class)layerClass { return AVSampleBufferDisplayLayer.class; }
@end

@interface MonitorPiP () <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate>
@end

@protocol PiPDisplayReadiness
- (BOOL)isReadyForDisplay;
@end

@implementation MonitorPiP {
    AVPictureInPictureController *_controller;
    NSUInteger _generation;
    BOOL _launchIssued;
    BOOL _audioSessionActive;
    BOOL _paused;
    NSUInteger _frames;
    NSDictionary *_diagnostics;
    NSError *_audioError;
    CVPixelBufferPoolRef _pixelPool;
    CVPixelBufferRef _lastPixels;
    CGColorSpaceRef _colorSpace;
    CMVideoFormatDescriptionRef _videoFormat;
    CGImageRef _backdrop;
    CGSize _backdropSize;
    NSArray<NSString *> *_backdropMetrics;
    NSArray<NSString *> *_lastReadings;
    BOOL _framePending;
    BOOL _renderQueued;
    NSTimeInterval _lastFrameTime;
    NSTimeInterval _nextRefreshTime;
    NSTimeInterval _refreshInterval;
}

+ (NSArray<NSString *> *)metricKeys {
    return @[@"cpu", @"gpu", @"gpuFPS", @"gpuMemory", @"memoryUsed", @"disk", @"net", @"batteryLevel", @"batteryPower"];
}

+ (NSString *)titleForMetric:(NSString *)metric {
    NSUInteger index = [[self metricKeys] indexOfObject:metric];
    NSArray *names = @[L(@"CPU 利用率"), L(@"GPU 利用率"), L(@"帧率"), L(@"图形内存"), L(@"内存占用"), L(@"存储读写"), L(@"网络上下行"), L(@"电量"), L(@"电池功率")];
    return index < names.count ? names[index] : nil;
}

static NSArray<NSString *> *NormalizedMetrics(NSArray *metrics) {
    NSMutableOrderedSet<NSString *> *valid = [NSMutableOrderedSet orderedSet];
    for (id metric in metrics) {
        if ([[MonitorPiP metricKeys] containsObject:metric]) [valid addObject:metric];
        if (valid.count == MonitorPiPMaximumMetrics) break;
    }
    return valid.array;
}

- (instancetype)init {
    if ((self = [super init])) {
        _preview = [[MonitorPiPSurface alloc] initWithFrame:CGRectZero];
        _preview.hidden = YES;
        _preview.backgroundColor = UIColor.blackColor;
        _metrics = @[@"cpu", @"gpu", @"memoryUsed", @"disk", @"net"];
        NSArray *saved = NormalizedMetrics([NSUserDefaults.standardUserDefaults arrayForKey:@"MonitorPiPMetrics"]);
        if (saved.count) _metrics = saved;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(telemetryChanged:) name:TelemetryDidUpdate object:nil];
    }
    return self;
}

- (BOOL)isActive { return _controller.isPictureInPictureActive; }
- (NSDictionary *)diagnostics { return _diagnostics; }

- (void)recordStage:(NSString *)stage error:(NSError *)error {
    AVSampleBufferDisplayLayer *layer = (AVSampleBufferDisplayLayer *)_preview.layer;
    BOOL ready = [layer respondsToSelector:@selector(isReadyForDisplay)] &&
        [(id<PiPDisplayReadiness>)layer isReadyForDisplay];
    NSMutableDictionary *report = [@{
        @"stage": stage, @"frames": @(_frames), @"inlineVisible": @(_preview.window != nil && !_preview.hidden && layer.bounds.size.height > 0),
        @"possible": @(_controller.isPictureInPicturePossible), @"readyForDisplay": @(ready),
        @"audioSessionActive": @(_audioSessionActive)
    } mutableCopy];
    if (error) { report[@"errorDomain"] = error.domain; report[@"errorCode"] = @(error.code); }
    if (_audioError) { report[@"audioErrorDomain"] = _audioError.domain; report[@"audioErrorCode"] = @(_audioError.code); }
    _diagnostics = report;
}

- (void)setMetrics:(NSArray<NSString *> *)metrics {
    NSArray *valid = NormalizedMetrics(metrics);
    if (!valid.count) return;
    _metrics = valid;
    [NSUserDefaults.standardUserDefaults setObject:_metrics forKey:@"MonitorPiPMetrics"];
    if (_backdrop) { CGImageRelease(_backdrop); _backdrop = NULL; _backdropMetrics = nil; }
    if (_enabled && !_paused) [self render];
}

- (void)setRunning:(BOOL)running {
    if (running == _enabled) return;
    if (!running) {
        if (self.isActive) {
            [_controller stopPictureInPicture];
            return;
        }
        [self finish:nil];
        return;
    }
    if (!AVPictureInPictureController.isPictureInPictureSupported) {
        [self recordStage:@"unsupported" error:nil];
        if (self.onState) self.onState(L(@"此设备无法启动画中画"));
        return;
    }
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *audioError = nil;
    _audioSessionActive = [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
                                       options:AVAudioSessionCategoryOptionMixWithOthers error:&audioError] &&
                          [session setActive:YES error:&audioError];
    _audioError = audioError;
    _enabled = YES;
    _paused = NO;
    _frames = 0;
    _preview.hidden = NO;
    [_preview.window layoutIfNeeded];
    AVSampleBufferDisplayLayer *layer = (AVSampleBufferDisplayLayer *)_preview.layer;
    CMTimebaseRef clock = NULL;
    if (CMTimebaseCreateWithSourceClock(kCFAllocatorDefault, CMClockGetHostTimeClock(), &clock) == noErr) {
        CMTimebaseSetTime(clock, kCMTimeZero);
        CMTimebaseSetRate(clock, 1);
        layer.controlTimebase = clock;
        CFRelease(clock);
    }
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    AVPictureInPictureControllerContentSource *source = [[AVPictureInPictureControllerContentSource alloc]
        initWithSampleBufferDisplayLayer:layer playbackDelegate:self];
    _controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
    _controller.delegate = self;
    _controller.requiresLinearPlayback = YES;
    _controller.canStartPictureInPictureAutomaticallyFromInline = YES;
    [_preview.superview layoutIfNeeded];
    [self render];
    if (self.onState) self.onState(L(@"正在打开画中画…"));
    [self startWhenPossible:++_generation attempts:80];
}

- (void)startWhenPossible:(NSUInteger)generation attempts:(NSUInteger)attempts {
    if (!_enabled || _generation != generation || self.isActive) return;
    if (!attempts) {
        [self recordStage:_launchIssued ? @"start-timeout" : @"not-possible" error:nil];
        [self finish:_launchIssued ? L(@"系统未完成画中画启动。") : (_frames ? L(@"画中画暂不可用。请关闭其他画中画后重试。") : L(@"画中画未收到预览帧。"))];
        return;
    }
    if (!_launchIssued) [self render];
    if (!_launchIssued && _frames >= 4 && _controller.isPictureInPicturePossible &&
        UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        _launchIssued = YES;
        [_controller invalidatePlaybackState];
        [_controller startPictureInPicture];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{
        [self startWhenPossible:generation attempts:attempts - 1];
    });
}

- (void)finish:(NSString *)status {
    ++_generation;
    _enabled = NO;
    _launchIssued = NO;
    _nextRefreshTime = 0;
    _refreshInterval = 0;
    [self releaseRenderResources];
    _controller.delegate = nil;
    _controller = nil;
    _preview.hidden = YES;
    AVSampleBufferDisplayLayer *layer = (AVSampleBufferDisplayLayer *)_preview.layer;
    [layer.sampleBufferRenderer flush];
    layer.controlTimebase = NULL;
    if (_audioSessionActive) [AVAudioSession.sharedInstance setActive:NO error:NULL];
    _audioSessionActive = NO;
    if (self.onState) self.onState(status);
}

- (void)telemetryChanged:(NSNotification *)notification {
    if (!_enabled || _paused || _renderQueued) return;
    // Coalesce bursts into a single render per main-loop turn.
    _renderQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_renderQueued = NO;
        [self renderIfChanged];
    });
}

- (void)renderIfChanged {
    if (!_enabled || _paused) return;
    if (!_launchIssued) return;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval interval = Telemetry.shared.samplingInterval;
    if (_refreshInterval != interval) {
        _refreshInterval = interval;
        _nextRefreshTime = now;
    }
    // Keep the sampling cadence despite small delays in delivering notifications.
    if (now + MIN(0.01, interval / 10) < _nextRefreshTime) return;
    _nextRefreshTime = MAX(_nextRefreshTime + interval, now + interval / 2);
    [self renderForInterval:interval force:NO];
}

static const CGSize PiPCanvasSize = {560, 315};
static const CGFloat PiPRasterScale = 2;

static NSString *Reading(NSDictionary *values, NSString *key, double scale, NSString *unit) {
    NSNumber *value = values[key];
    int digits = [key isEqualToString:@"gpuMemory"] ? 2 : 1;
    return value ? [NSString stringWithFormat:@"%.*f %@", digits, value.doubleValue / scale, unit] : @"—";
}

static NSString *RatePair(NSDictionary *values, NSString *firstKey, NSString *secondKey) {
    NSNumber *first = values[firstKey], *second = values[secondKey];
    if (!first && !second) return @"—";
    NSString *a = first ? [NSString localizedStringWithFormat:@"%.3f", first.doubleValue / 1e6] : @"—";
    NSString *b = second ? [NSString localizedStringWithFormat:@"%.3f", second.doubleValue / 1e6] : @"—";
    return [NSString stringWithFormat:@"%@ / %@ MB/s", a, b];
}

- (NSString *)reading:(NSString *)key values:(NSDictionary *)values {
    if ([key isEqualToString:@"disk"]) return RatePair(values, @"diskRead", @"diskWrite");
    if ([key isEqualToString:@"net"]) return RatePair(values, @"netDown", @"netUp");
    if ([key isEqualToString:@"gpuFPS"]) return Reading(values, @"gpuDisplayFPS", 1, @"FPS");
    if ([key isEqualToString:@"gpuMemory"] || [key isEqualToString:@"memoryUsed"]) return Reading(values, key, 1e9, @"GB");
    if ([key isEqualToString:@"batteryPower"]) {
        NSNumber *power = values[key];
        return power ? [NSString stringWithFormat:@"%+.1f W", power.doubleValue] : @"—";
    }
    return Reading(values, key, 1, @"%");
}

- (void)ensureRenderResources {
    const size_t width = PiPCanvasSize.width * PiPRasterScale;
    const size_t height = PiPCanvasSize.height * PiPRasterScale;
    if (_pixelPool) return;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &_pixelPool) != kCVReturnSuccess) return;
    _colorSpace = CGColorSpaceCreateDeviceRGB();
}

- (void)releaseRenderResources {
    if (_videoFormat) { CFRelease(_videoFormat); _videoFormat = NULL; }
    if (_pixelPool) { CVPixelBufferPoolRelease(_pixelPool); _pixelPool = NULL; }
    if (_lastPixels) { CVPixelBufferRelease(_lastPixels); _lastPixels = NULL; }
    _lastReadings = nil;
    _framePending = NO;
    if (_colorSpace) { CGColorSpaceRelease(_colorSpace); _colorSpace = NULL; }
    if (_backdrop) { CGImageRelease(_backdrop); _backdrop = NULL; _backdropSize = CGSizeZero; _backdropMetrics = nil; }
}

// Font sizes are relative to the video canvas. A 44-point row still fits 28-point
// text with six metrics.
static CGFloat PiPFontSize(NSUInteger count) {
    return MIN(36, 28 + (6 - MIN(6, count)) * 2);
}

// Static background and metric labels only change with the metric list.
- (CGImageRef)backdropForMetrics:(NSArray<NSString *> *)metrics {
    CGSize size = PiPCanvasSize;
    if (_backdrop && CGSizeEqualToSize(_backdropSize, size) && [_backdropMetrics isEqualToArray:metrics]) return _backdrop;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = YES;
    format.scale = PiPRasterScale;
    format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIImage *image = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [[UIColor colorWithRed:0.07 green:0.09 blue:0.12 alpha:1] setFill];
        UIRectFill((CGRect){CGPointZero, size});
        UIFont *font = [UIFont systemFontOfSize:PiPFontSize(metrics.count) weight:UIFontWeightSemibold];
        NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
        paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
        NSDictionary *label = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [UIColor colorWithWhite:0.90 alpha:1],
            NSParagraphStyleAttributeName: paragraph};
        CGFloat lineHeight = metrics.count ? 265.0 / metrics.count : 0;
        CGFloat y = 25 + (lineHeight - font.lineHeight) / 2;
        for (NSString *key in metrics) {
            [[MonitorPiP titleForMetric:key] drawInRect:CGRectMake(24, y, 248, ceil(font.lineHeight)) withAttributes:label];
            y += lineHeight;
        }
    }];
    if (_backdrop) CGImageRelease(_backdrop);
    _backdrop = image.CGImage ? CGImageRetain(image.CGImage) : NULL;
    _backdropSize = size;
    _backdropMetrics = [metrics copy];
    return _backdrop;
}

- (void)render {
    [self renderForInterval:_launchIssued ? Telemetry.shared.samplingInterval : 0.1 force:YES];
}

- (void)renderForInterval:(NSTimeInterval)interval force:(BOOL)force {
    AVSampleBufferDisplayLayer *layer = (AVSampleBufferDisplayLayer *)_preview.layer;
    AVSampleBufferVideoRenderer *renderer = layer.sampleBufferRenderer;
    if (renderer.requiresFlushToResumeDecoding) {
        [renderer flush];
        force = YES;
    }
    if (!renderer.readyForMoreMediaData) return;
    NSDictionary *values = Telemetry.shared.values;
    NSMutableArray<NSString *> *readings = [NSMutableArray arrayWithCapacity:self.metrics.count];
    for (NSString *key in self.metrics) [readings addObject:[self reading:key values:values]];
    if (!_lastPixels || !_backdrop || ![_lastReadings isEqualToArray:readings]) {
        if (![self drawReadings:readings]) return;
    } else if (!force && !_framePending && CACurrentMediaTime() - _lastFrameTime < MAX(interval, 2.0)) {
        return;
    }
    [self enqueueFrameWithDuration:interval layer:layer renderer:renderer];
}

// Buffers already handed to the video renderer stay immutable until released.
- (BOOL)drawReadings:(NSArray<NSString *> *)readings {
    [self ensureRenderResources];
    if (!_pixelPool) return NO;
    CVPixelBufferRef pixels = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pixelPool, &pixels) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(pixels, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(pixels);
        return NO;
    }
    CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pixels),
        CVPixelBufferGetWidth(pixels), CVPixelBufferGetHeight(pixels), 8,
        CVPixelBufferGetBytesPerRow(pixels), _colorSpace,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (context) {
        CGContextScaleCTM(context, PiPRasterScale, PiPRasterScale);
        CGRect canvas = (CGRect){CGPointZero, PiPCanvasSize};
        CGImageRef backdrop = [self backdropForMetrics:self.metrics];
        if (backdrop) {
            CGContextDrawImage(context, canvas, backdrop);
        } else {
            CGContextSetRGBFillColor(context, 0.07, 0.09, 0.12, 1);
            CGContextFillRect(context, canvas);
        }
        CGContextTranslateCTM(context, 0, PiPCanvasSize.height);
        CGContextScaleCTM(context, 1, -1);
        UIGraphicsPushContext(context);
        UIFont *font = [UIFont monospacedDigitSystemFontOfSize:PiPFontSize(readings.count) weight:UIFontWeightSemibold];
        NSDictionary *number = @{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor};
        CGFloat lineHeight = 265.0 / readings.count;
        CGFloat center = 25 + lineHeight / 2;
        for (NSString *reading in readings) {
            CGFloat width = [reading sizeWithAttributes:number].width;
            CGFloat room = 252;
            UIFont *fittingFont = width > room ? [font fontWithSize:font.pointSize * room / width] : font;
            NSDictionary *attributes = width > room ? @{NSFontAttributeName: fittingFont, NSForegroundColorAttributeName: UIColor.whiteColor} : number;
            CGFloat right = PiPCanvasSize.width - 24;
            [reading drawAtPoint:CGPointMake(right - [reading sizeWithAttributes:attributes].width, center - fittingFont.lineHeight / 2) withAttributes:attributes];
            center += lineHeight;
        }
        UIGraphicsPopContext();
        CGContextRelease(context);
    }
    CVPixelBufferUnlockBaseAddress(pixels, 0);
    if (!context) {
        CVPixelBufferRelease(pixels);
        return NO;
    }
    if (_lastPixels) CVPixelBufferRelease(_lastPixels);
    _lastPixels = pixels;
    _lastReadings = [readings copy];
    _framePending = YES;
    return YES;
}

- (void)enqueueFrameWithDuration:(NSTimeInterval)interval layer:(AVSampleBufferDisplayLayer *)layer
                       renderer:(AVSampleBufferVideoRenderer *)renderer {
    if (!_videoFormat) CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, _lastPixels, &_videoFormat);
    if (!_videoFormat) return;
    CFTimeInterval now = CACurrentMediaTime();
    CMTimebaseRef timebase = layer.controlTimebase;
    CMTime pts = timebase ? CMTimeAdd(CMTimebaseGetTime(timebase), CMTimeMake(1, 50)) : CMTimeMakeWithSeconds(now, 600);
    CMSampleTimingInfo timing = {CMTimeMakeWithSeconds(interval, 600), pts, kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, _lastPixels, _videoFormat, &timing, &sample) != noErr) return;
    if (!timebase) {
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
        if (attachments && CFArrayGetCount(attachments)) {
            CFMutableDictionaryRef attachment = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        }
    }
    [renderer enqueueSampleBuffer:sample];
    _framePending = NO;
    ++_frames;
    _lastFrameTime = now;
    CFRelease(sample);
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    [self recordStage:@"active" error:nil];
    if (self.onState) self.onState(L(@"画中画运行中"));
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller { [self finish:nil]; }
- (void)pictureInPictureController:(AVPictureInPictureController *)controller failedToStartPictureInPictureWithError:(NSError *)error {
    [self recordStage:@"start-failed" error:error];
    [self finish:error ? [NSString stringWithFormat:@"%@ (%@ %ld)", error.localizedDescription, error.domain, (long)error.code] : L(@"此设备无法启动画中画")];
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller setPlaying:(BOOL)playing {
    _paused = !playing;
    if (playing) [self render];
    [controller invalidatePlaybackState];
}
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)controller {
    return CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
}
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)controller { return _paused; }
- (void)pictureInPictureController:(AVPictureInPictureController *)controller didTransitionToRenderSize:(CMVideoDimensions)size { }
- (void)pictureInPictureController:(AVPictureInPictureController *)controller skipByInterval:(CMTime)interval completionHandler:(void (^)(void))completion { completion(); }
@end

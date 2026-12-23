/**
 * @file src/platform/macos/sc_capture.m
 * @brief ScreenCaptureKit-based capture implementation for macOS 12.3+.
 * @details Captures both video AND system audio using Apple's ScreenCaptureKit API.
 */
#import "sc_capture.h"

// system includes
#import <Block.h>
#import <os/lock.h>

API_AVAILABLE(macos(12.3))
@implementation SCCapture {
  /// Guards the scalar capture settings and the cached callbacks, which are written from
  /// the capture and encoder threads and read on the ScreenCaptureKit sample queues.
  os_unfair_lock _stateLock;
  /// Backing store of the stopping property: both accessors are custom, so none is synthesized.
  BOOL _stopping;

  /// ScreenCaptureKit deliveries that carried no image content and were not forwarded downstream.
  NSUInteger _idleSampleBuffersSkipped;

  /// Frames dropped as stale, and the current run of consecutive drops (bounded so video never freezes).
  NSUInteger _staleSampleBuffersDropped;
  NSUInteger _consecutiveStaleDrops;
  /// Host time, in seconds, at which the previous frame with an image was delivered to this object.
  double _lastImageArrival;

  /// Newest dropped frame, delivered on the next idle status delivery so a burst's final picture is kept.
  CMSampleBufferRef _pendingStaleSample;
}

+ (BOOL)isAvailable {
    if (@available(macOS 12.3, *)) {
        return YES;
    }
    return NO;
}

+ (NSArray<NSDictionary *> *)displayNames {
    CGDirectDisplayID displays[kMaxDisplays];
    uint32_t count;
    if (CGGetActiveDisplayList(kMaxDisplays, displays, &count) != kCGErrorSuccess) {
        return [NSArray array];
    }

    NSMutableArray *result = [NSMutableArray array];

    for (uint32_t i = 0; i < count; i++) {
        [result addObject:@{
            @"id": [NSNumber numberWithUnsignedInt:displays[i]],
            @"name": [NSString stringWithFormat:@"%d", displays[i]],
            @"displayName": [self getDisplayName:displays[i]] ?: @"Unknown Display",
        }];
    }

    return [NSArray arrayWithArray:result];
}

+ (NSString *)getDisplayName:(CGDirectDisplayID)displayID {
    for (NSScreen *screen in [NSScreen screens]) {
        if ([screen.deviceDescription[@"NSScreenNumber"] isEqualToNumber:[NSNumber numberWithUnsignedInt:displayID]]) {
            return screen.localizedName;
        }
    }
    return nil;
}

- (instancetype)initWithDisplay:(CGDirectDisplayID)displayID
                      frameRate:(int)frameRate
                   captureAudio:(BOOL)captureAudio {
    self = [super init];
    if (self) {
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);

        _stateLock = (os_unfair_lock) OS_UNFAIR_LOCK_INIT;

        self.displayID = displayID;
        self.frameRate = frameRate;
        self.pixelFormat = kCVPixelFormatType_32BGRA;
        self.captureAudio = captureAudio;

        if (mode) {
            self.frameWidth = (int)CGDisplayModeGetPixelWidth(mode);
            self.frameHeight = (int)CGDisplayModeGetPixelHeight(mode);
            CFRelease(mode);
        } else {
            // Virtual displays may not have a CGDisplayMode
            self.frameWidth = (int)CGDisplayPixelsWide(displayID);
            self.frameHeight = (int)CGDisplayPixelsHigh(displayID);
        }

        // Create dispatch queues for video and audio processing
        // Capture delivery is latency critical: a frame that waits behind lower priority work in
        // this queue shows up as end-to-end latency, so the queues match the audio capture thread.
        dispatch_queue_attr_t qos = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, DISPATCH_QUEUE_PRIORITY_HIGH);
        // This file is built without ARC: the properties retain, so drop the creation reference.
        dispatch_queue_t videoQueue = dispatch_queue_create("dev.lizardbyte.sunshine.videoQueue", qos);
        dispatch_queue_t audioQueue = dispatch_queue_create("dev.lizardbyte.sunshine.audioQueue", qos);
        self.videoQueue = videoQueue;
        self.audioQueue = audioQueue;
        dispatch_release(videoQueue);
        dispatch_release(audioQueue);

        // Initialize ScreenCaptureKit
        dispatch_semaphore_t initSemaphore = dispatch_semaphore_create(0);
        __block BOOL initSuccess = NO;

        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
            if (error) {
                NSLog(@"[SCCapture] Failed to get shareable content: %@", error.localizedDescription);
            } else {
                self.shareableContent = content;
                initSuccess = YES;
            }
            dispatch_semaphore_signal(initSemaphore);
        }];

        dispatch_semaphore_wait(initSemaphore, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        dispatch_release(initSemaphore);  // a late completion still holds it through its block

        if (!initSuccess) {
            // Manual retain/release: a failed init owns self. A late completion is still safe: the
            // copied block retained self, so the object lives until that block is done with it.
            [self release];
            return nil;
        }
    }
    return self;
}

- (void)dealloc {
    [self stopCapture];
    self.shareableContent = nil;
    self.hdrColorSpaceName = nil;
    self.shouldAbortStart = nil;
    self.videoQueue = nil;
    self.audioQueue = nil;
    [super dealloc];
}

- (void)setFrameWidth:(int)frameWidth {
    os_unfair_lock_lock(&_stateLock);
    _frameWidth = frameWidth;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)setFrameHeight:(int)frameHeight {
    os_unfair_lock_lock(&_stateLock);
    _frameHeight = frameHeight;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)setPixelFormat:(OSType)pixelFormat {
    os_unfair_lock_lock(&_stateLock);
    _pixelFormat = pixelFormat;
    os_unfair_lock_unlock(&_stateLock);
}

- (BOOL)stopping {
    // Read outside @synchronized by deliverVideoSample, so under the same lock as the setter.
    os_unfair_lock_lock(&_stateLock);
    BOOL stopping = _stopping;
    os_unfair_lock_unlock(&_stateLock);
    return stopping;
}

- (void)setStopping:(BOOL)stopping {
    os_unfair_lock_lock(&_stateLock);
    _stopping = stopping;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)setFrameWidth:(int)frameWidth frameHeight:(int)frameHeight {
    // Write the pair as one update: nv12_zero_device calls this from the encoder thread while the
    // capture thread may be building an SCStreamConfiguration.
    os_unfair_lock_lock(&_stateLock);
    _frameWidth = frameWidth;
    _frameHeight = frameHeight;
    os_unfair_lock_unlock(&_stateLock);
}

- (NSUInteger)idleSampleBuffersSkipped {
    os_unfair_lock_lock(&_stateLock);
    NSUInteger skipped = _idleSampleBuffersSkipped;
    os_unfair_lock_unlock(&_stateLock);
    return skipped;
}

- (NSUInteger)staleSampleBuffersDropped {
    os_unfair_lock_lock(&_stateLock);
    NSUInteger dropped = _staleSampleBuffersDropped;
    os_unfair_lock_unlock(&_stateLock);
    return dropped;
}

/**
 * @brief Decide whether a delivered frame is too old to be worth encoding.
 *
 * When the encoder falls behind, ScreenCaptureKit queues frames (queueDepth 16) and then delivers them
 * back to back, which the client sees as a burst of old frames. A frame is dropped only inside such
 * a burst (it arrived less than half a frame interval after the previous one) and when it is older
 * than two frame intervals, so a steadily late but regular stream is never thinned out. Never more
 * than two in a row are dropped, so a permanently slow encoder still gets every third frame.
 *
 * @param sampleBuffer Delivered sample, whose presentation time is on the host clock.
 * @return YES to drop the frame.
 */
- (BOOL)shouldDropStaleSample:(CMSampleBufferRef)sampleBuffer {
    const CMTime sampleTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!self.dropStaleFrames || !CMTIME_IS_VALID(sampleTime)) {
        return NO;
    }
    const double now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()));
    const double age = now - CMTimeGetSeconds(sampleTime);

    os_unfair_lock_lock(&_stateLock);
    const double interval = 1.0 / (_frameRate > 0 ? _frameRate : 60);
    const BOOL in_burst = now - _lastImageArrival < 0.5 * interval;
    _lastImageArrival = now;
    const BOOL drop = in_burst && age > 2.0 * interval && _consecutiveStaleDrops < 2;
    if (drop) {
        ++_consecutiveStaleDrops;
        ++_staleSampleBuffersDropped;
    } else {
        _consecutiveStaleDrops = 0;
    }
    os_unfair_lock_unlock(&_stateLock);
    return drop;
}

- (SCDisplay *)findDisplayWithID:(CGDirectDisplayID)displayID {
    for (SCDisplay *display in self.shareableContent.displays) {
        if (display.displayID == displayID) {
            return display;
        }
    }
    return nil;
}

- (BOOL)startAbandoned {
    return self.shouldAbortStart && self.shouldAbortStart();
}

- (SCDisplay *)findDisplayWithIDRetrying:(CGDirectDisplayID)displayID {
    // First try with cached content
    SCDisplay *display = [self findDisplayWithID:displayID];
    if (display) return display;

    // Virtual displays may not appear immediately — retry with fresh content
    for (int attempt = 1; attempt <= 3; attempt++) {
        NSLog(@"[SCCapture] Display %u not found in SCShareableContent, refreshing (attempt %d/3)", displayID, attempt);
        for (int slice = 0; slice < 4; slice++) {
            if ([self startAbandoned]) {
                NSLog(@"[SCCapture] Capture start abandoned, the session ended");
                return nil;
            }
            [NSThread sleepForTimeInterval:0.25];
        }

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block BOOL success = NO;

        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *error) {
            if (!error && content) {
                self.shareableContent = content;
                success = YES;
            }
            dispatch_semaphore_signal(sem);
        }];

        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        dispatch_release(sem);

        if (success) {
            display = [self findDisplayWithID:displayID];
            if (display) {
                NSLog(@"[SCCapture] Found display %u after refresh", displayID);
                return display;
            }
        }
    }

    return nil;
}

- (dispatch_semaphore_t)captureVideo:(VideoFrameCallbackBlock)videoCallback
                       audioCallback:(AudioSampleCallbackBlock)audioCallback {
    @synchronized(self) {
        // Stop any existing capture before starting a new one
        if (self.stream) {
            dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
            [self.stream stopCaptureWithCompletionHandler:^(NSError *error) {
                dispatch_semaphore_signal(stopSem);
            }];
            dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            dispatch_release(stopSem);
            self.stream = nil;
        }

        self.stopping = NO;  // Reset stopping flag for new capture cycle
        self.streamFailed = NO;
        self.videoCallback = videoCallback;
        self.audioCallback = audioCallback;
        // The property owns it; display.mm retains the returned semaphore for as long as it waits.
        dispatch_semaphore_t signal = dispatch_semaphore_create(0);
        self.captureSignal = signal;
        dispatch_release(signal);

        SCDisplay *display = [self findDisplayWithIDRetrying:self.displayID];
        if (!display) {
            NSLog(@"[SCCapture] Display not found after retries: %u", self.displayID);
            return nil;
        }

        // Create content filter for the display
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];

        // Configure the stream
        SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];

        // Snapshot the settings as one consistent set: nv12_zero_device can change the capture
        // size/format from the encoder thread while the capture thread starts a new stream.
        int captureWidth;
        int captureHeight;
        int captureFrameRate;
        OSType capturePixelFormat;
        BOOL captureShowsCursor;
        NSInteger captureDynamicRange;

        os_unfair_lock_lock(&_stateLock);
        captureWidth = _frameWidth;
        captureHeight = _frameHeight;
        captureFrameRate = _frameRate;
        capturePixelFormat = _pixelFormat;
        captureShowsCursor = _showsCursor;
        captureDynamicRange = _captureDynamicRange;
        os_unfair_lock_unlock(&_stateLock);

        config.width = captureWidth;
        config.height = captureHeight;
        config.minimumFrameInterval = CMTimeMake(1, captureFrameRate);
        config.pixelFormat = capturePixelFormat;
        if (capturePixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            // The only formats that take a matrix are the 8 bit 4:2:0 ones.
            config.colorMatrix = self.rec601Matrix ? kCGDisplayStreamYCbCrMatrix_ITU_R_601_4 : kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
        }
        // The capture thread keeps a pool of images plus frames in flight through the encoder.
        // A queue shallower than that lets ScreenCaptureKit recycle buffers that are still
        // referenced, so the encoder would read recycled pixels.
        config.queueDepth = 16;
        config.showsCursor = captureShowsCursor;

        // An HDR picture needs the dynamic range and an explicit Rec.2100 color space together. Asking
        // for the dynamic range alone leaves ScreenCaptureKit tagging frames with the display's SDR ICC
        // profile, which is a silent failure measured in section 10.2 of docs/macos_hdr.md: the stream
        // would carry SDR pixels under HDR labels. Only Apple Silicon on macOS 15 or newer can deliver
        // an HDR capture at all, which the caller has already checked.
        if (captureDynamicRange != 0) {
            if (@available(macOS 15.0, *)) {
                config.captureDynamicRange = (SCCaptureDynamicRange) captureDynamicRange;
                if (self.hdrColorSpaceName.length > 0) {
                    config.colorSpaceName = self.hdrColorSpaceName;
                }
                NSLog(@"[SCCapture] HDR capture requested: dynamicRange=%ld colorSpace=%s", (long) captureDynamicRange,
                      self.hdrColorSpaceName.UTF8String ?: "<unset>");
            } else {
                NSLog(@"[SCCapture] HDR capture requested, but ScreenCaptureKit needs macOS 15 or newer; capturing SDR");
            }
        }

        // Enable audio capture - this is the key feature!
        if (self.captureAudio) {
            config.capturesAudio = YES;
            config.excludesCurrentProcessAudio = YES;  // Don't capture our own audio
            config.sampleRate = 48000;
            config.channelCount = 2;
        }

        // Create and configure the stream
        NSError *error = nil;
        // No autorelease pool on the capture thread: release explicitly (the stream keeps what it needs).
        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
        [filter release];
        [config release];
        self.stream = stream;
        [stream release];

        if (!self.stream) {
            NSLog(@"[SCCapture] Failed to create SCStream");
            return nil;
        }

        // Add video output
        if (![self.stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.videoQueue error:&error]) {
            NSLog(@"[SCCapture] Failed to add video output: %@", error.localizedDescription);
            return nil;
        }

        // Add audio output if enabled
        if (self.captureAudio) {
            if (![self.stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self.audioQueue error:&error]) {
                NSLog(@"[SCCapture] Failed to add audio output: %@", error.localizedDescription);
                // Continue without audio - video is more important
            } else {
                NSLog(@"[SCCapture] System audio capture enabled!");
            }
        }

        // Start capture
        dispatch_semaphore_t startSemaphore = dispatch_semaphore_create(0);
        __block BOOL startSuccess = NO;

        [self.stream startCaptureWithCompletionHandler:^(NSError *error) {
            if (error) {
                NSLog(@"[SCCapture] Failed to start capture: %@", error.localizedDescription);
            } else {
                // Size and format show whether the encoder's NV12/P010 request landed before the start.
                NSLog(@"[SCCapture] Capture started successfully with%@ audio, %dx%d, format '%c%c%c%c'", self.captureAudio ? @"" : @"out",
                      captureWidth, captureHeight, (char) (capturePixelFormat >> 24), (char) (capturePixelFormat >> 16),
                      (char) (capturePixelFormat >> 8), (char) capturePixelFormat);
                startSuccess = YES;
            }
            dispatch_semaphore_signal(startSemaphore);
        }];

        // A freshly created (HiDPI) virtual display can take several seconds to start: 3 s was too short
        // and failed every session on a Mac mini running macOS 27. Wait in slices so a session that ends
        // meanwhile is not held up past the 10 s session-join watchdog.
        BOOL started = NO;
        for (int slice = 0; slice < 40 && !started && ![self startAbandoned]; ++slice) {
            started = dispatch_semaphore_wait(startSemaphore, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) == 0;
        }
        if (!started) {
            NSLog(@"[SCCapture] Capture start %@", [self startAbandoned] ? @"abandoned" : @"timed out after 10 s");
        }
        dispatch_release(startSemaphore);

        if (!startSuccess) {
            // A start that completes late must not leave a stream pushing frames nobody waits for.
            [self.stream stopCaptureWithCompletionHandler:^(NSError *stopError) {}];
            self.stream = nil;
            return nil;
        }

        return signal;
    }
}

- (void)stopCapture {
    // Set before taking the lock too: a frame handler blocked on it would hold up the stop's completion.
    self.stopping = YES;
    @synchronized(self) {
        // Reject queued frame deliveries before tearing anything down
        self.stopping = YES;

        if (self.stream) {
            dispatch_semaphore_t stopSemaphore = dispatch_semaphore_create(0);

            [self.stream stopCaptureWithCompletionHandler:^(NSError *error) {
                if (error) {
                    NSLog(@"[SCCapture] Error stopping capture: %@", error.localizedDescription);
                }
                dispatch_semaphore_signal(stopSemaphore);
            }];

            dispatch_semaphore_wait(stopSemaphore, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            dispatch_release(stopSemaphore);
            self.stream = nil;
        }

        // The ivar, not the atomic getter, which would autorelease on a thread without a pool.
        if (_captureSignal) {
            dispatch_semaphore_signal(_captureSignal);
            self.captureSignal = nil;
        }

        self.videoCallback = nil;
        self.audioCallback = nil;
        [self clearPendingStaleSample];
    }
}

- (void)updateShowsCursor:(BOOL)showsCursor {
    @synchronized(self) {
        os_unfair_lock_lock(&_stateLock);
        _showsCursor = showsCursor;
        os_unfair_lock_unlock(&_stateLock);
        // If stream is already running, we need to restart it to apply the new setting
        if (self.stream) {
            // Save current callback blocks
            VideoFrameCallbackBlock vidCb = self.videoCallback;
            AudioSampleCallbackBlock audCb = self.audioCallback;

            // Stop current capture
            dispatch_semaphore_t stopSem = dispatch_semaphore_create(0);
            [self.stream stopCaptureWithCompletionHandler:^(NSError *error) {
                if (error) {
                    NSLog(@"[SCCapture] Error stopping capture for cursor update: %@", error.localizedDescription);
                }
                dispatch_semaphore_signal(stopSem);
            }];
            dispatch_semaphore_wait(stopSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            dispatch_release(stopSem);
            self.stream = nil;

            // Restart with same callbacks
            if (vidCb) {
                [self captureVideo:vidCb audioCallback:audCb];
            }
        }
    }
}

#pragma mark - SCStreamDelegate

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    NSLog(@"[SCCapture] Stream stopped with error: %@", error.localizedDescription);
    if (stream != self.stream) {
        return;  // a late stop from a stream this object has already replaced
    }
    // Stopped from the menu bar sharing indicator: end the session as before rather than restart.
    if (!([error.domain isEqualToString:SCStreamErrorDomain] && error.code == SCStreamErrorUserStopped)) {
        self.streamFailed = YES;
    }
    // The atomic getter hands back a retained, autoreleased copy, so it stays valid here even if
    // stopCapture clears the property meanwhile (ScreenCaptureKit queues drain their own pool).
    dispatch_semaphore_t signal = self.captureSignal;
    if (signal) {
        dispatch_semaphore_signal(signal);
    }
}

#pragma mark - Stale frame handling

- (void)setPendingStaleSample:(CMSampleBufferRef)sampleBuffer {
    CFRetain(sampleBuffer);
    os_unfair_lock_lock(&_stateLock);
    CMSampleBufferRef previous = _pendingStaleSample;
    _pendingStaleSample = sampleBuffer;
    os_unfair_lock_unlock(&_stateLock);
    if (previous) {
        CFRelease(previous);
    }
}

/// Take ownership of the pending stale frame, or NULL when there is none.
- (CMSampleBufferRef)takePendingStaleSample {
    os_unfair_lock_lock(&_stateLock);
    CMSampleBufferRef pending = _pendingStaleSample;
    _pendingStaleSample = NULL;
    os_unfair_lock_unlock(&_stateLock);
    return pending;
}

- (void)clearPendingStaleSample {
    CMSampleBufferRef pending = [self takePendingStaleSample];
    if (pending) {
        CFRelease(pending);
    }
}

/// Hand one captured frame to the video callback.
- (void)deliverVideoSample:(CMSampleBufferRef)sampleBuffer {
    // Take our own reference to the callback under the lock, then deliver outside of it:
    // stopCapture can be called from another thread at any point and releases the callback.
    VideoFrameCallbackBlock callback = nil;
    CMSampleBufferRef delivered = NULL;

    if (self.stopping) {
        return;  // do not queue on the lock stopCapture holds while it waits for the stream to stop
    }
    @synchronized(self) {
        if (!self.stopping && self.videoCallback) {
            callback = Block_copy(self.videoCallback);
            delivered = (CMSampleBufferRef) CFRetain(sampleBuffer);
        }
    }

    if (!callback || !delivered) {
        return;
    }

    bool continueCapture = callback(delivered) ? true : false;

    CFRelease(delivered);
    Block_release(callback);

    if (!continueCapture) {
        self.stopping = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self stopCapture];
        });
    }
}

#pragma mark - SCStreamOutput

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {

    if (type == SCStreamOutputTypeScreen) {
        CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!pixelBuffer) {
            CMSampleBufferRef pending = [self takePendingStaleSample];
            if (pending) {
                [self deliverVideoSample:pending];
                CFRelease(pending);
                return;
            }
            // ScreenCaptureKit emits status deliveries with no image content while the display is
            // idle. video::captureThread() already maintains the minimum frame rate by re-encoding
            // the previous frame, so forwarding the last valid sample here only pushed the same
            // IOSurface through the capture pool a second time.
            os_unfair_lock_lock(&_stateLock);
            ++_idleSampleBuffersSkipped;
            os_unfair_lock_unlock(&_stateLock);
            return;
        }

        if ([self shouldDropStaleSample:sampleBuffer]) {
            // Keep the newest dropped frame: if the display goes idle right after the burst, it is the
            // final picture and must still reach the client.
            [self setPendingStaleSample:sampleBuffer];
            return;
        }

        [self clearPendingStaleSample];
        [self deliverVideoSample:sampleBuffer];
    } else if (type == SCStreamOutputTypeAudio) {
        AudioSampleCallbackBlock callback = nil;

        @synchronized(self) {
            if (!self.stopping && self.audioCallback) {
                callback = Block_copy(self.audioCallback);
            }
        }

        if (!callback) {
            return;
        }

        callback(sampleBuffer);
        Block_release(callback);
    }
}

@end

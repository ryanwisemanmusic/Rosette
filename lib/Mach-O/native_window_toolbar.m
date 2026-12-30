#import "native_window_toolbar.h"
#import "native_window_bridge.h"

#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>
#include <stdlib.h>
#include <strings.h>
#include <string.h>
#include <math.h>
#include <stdatomic.h>
#import <unistd.h>

// The guest owns the main thread and services a custom run loop. Capture
// callbacks need a queue that its park service can drain directly.
static NSMutableArray *RosetteCaptureMainPending(void) {
  static NSMutableArray *pending;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ pending = [NSMutableArray array]; });
  return pending;
}

static void RosetteCaptureOnMain(dispatch_block_t block) {
  NSMutableArray *pending = RosetteCaptureMainPending();
  @synchronized (pending) { [pending addObject:[block copy]]; }
  // Wake the guest owner's park so callbacks and timeouts can be serviced
  // even when the title is waiting for an input message.
  rosette_macho_native_request_toolbar_service();
}

uint32_t rosette_macho_native_toolbar_service(void) {
  if (![NSThread isMainThread]) return 0;
  NSMutableArray *pending = RosetteCaptureMainPending();
  NSArray *ready;
  @synchronized (pending) {
    if (!pending.count) return 0;
    ready = [pending copy];
    [pending removeAllObjects];
  }
  for (dispatch_block_t block in ready) block();
  return (uint32_t)ready.count;
}

static void RosetteCaptureAfterMain(dispatch_time_t when, dispatch_block_t block) {
  dispatch_after(when, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    RosetteCaptureOnMain(block);
  });
}

// Brightness moves in whole steps from the picture as it is (0) to the largest
// lift the window accepts. At either end another step changes nothing.
static const NSInteger kRosetteBrightnessSteps = 7;
static const double kRosetteBrightnessLift = 0.35;

static void RosetteToolbarShowAlert(NSWindow *window, NSString *title,
                                    NSString *message) {
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = title;
  alert.informativeText = message;
  alert.alertStyle = NSAlertStyleInformational;
  if (window) {
    [alert beginSheetModalForWindow:window completionHandler:nil];
  } else {
    [alert runModal];
  }
}

// Screen Recording consent belongs to macOS. Request it only after the user
// chooses Record Video, and offer a direct route to the privacy settings.
static BOOL RosetteScreenRecordingAllowed(NSWindow *window) {
  if (CGPreflightScreenCaptureAccess()) return YES;
  if (CGRequestScreenCaptureAccess() && CGPreflightScreenCaptureAccess()) return YES;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Allow screen recording";
  alert.informativeText = @"Enable Rosette or the terminal app that launched it in "
      @"System Settings → Privacy & Security → Screen & System Audio Recording. "
      @"Quit and relaunch after granting access, then record again.";
  [alert addButtonWithTitle:@"Open Settings"];
  [alert addButtonWithTitle:@"Cancel"];
  void (^handle)(NSModalResponse) = ^(NSModalResponse response) {
    if (response == NSAlertFirstButtonReturn) {
      NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"];
      [[NSWorkspace sharedWorkspace] openURL:url];
    }
  };
  if (window) [alert beginSheetModalForWindow:window completionHandler:handle];
  else handle([alert runModal]);
  return NO;
}

static const char *RosetteUTF8OrEmpty(NSString *value) {
  return value ? value.UTF8String : "";
}

static void RosetteLogVideoCaptureError(NSString *stage, NSError *error) {
  NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
  fprintf(stderr,
          "macho-processor: window video capture error: stage=%s domain=%s code=%ld description=%s failure_reason=%s underlying_domain=%s underlying_code=%ld underlying_description=%s\n",
          RosetteUTF8OrEmpty(stage), RosetteUTF8OrEmpty(error.domain),
          (long)error.code, RosetteUTF8OrEmpty(error.localizedDescription),
          RosetteUTF8OrEmpty(error.localizedFailureReason),
          RosetteUTF8OrEmpty(underlying.domain), (long)underlying.code,
          RosetteUTF8OrEmpty(underlying.localizedDescription));
}

static BOOL RosetteScreenFrameIsComplete(CMSampleBufferRef sampleBuffer,
                                         NSInteger *statusOut) {
  if (statusOut) *statusOut = -1;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (!attachments || CFArrayGetCount(attachments) == 0) return NO;
  CFDictionaryRef frameAttachments = CFArrayGetValueAtIndex(attachments, 0);
  CFNumberRef statusNumber = (CFNumberRef)CFDictionaryGetValue(
      frameAttachments, (__bridge CFStringRef)SCStreamFrameInfoStatus);
  int64_t rawStatus = -1;
  if (!statusNumber || !CFNumberGetValue(statusNumber, kCFNumberSInt64Type, &rawStatus)) {
    return NO;
  }
  if (statusOut) *statusOut = (NSInteger)rawStatus;
  return rawStatus == SCFrameStatusComplete;
}

static BOOL RosetteGfxrCaptureIsArmed(void) {
  const char *raw = getenv("ROSETTE_VULKAN_GFXR");
  if (!raw || raw[0] == '\0') return NO;
  return strcmp(raw, "0") != 0 && strcasecmp(raw, "off") != 0;
}

static NSDictionary<NSFileAttributeKey, id> *RosetteFileAttributes(NSString *path) {
  return [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
}

static NSRect RosetteWindowContentRectOnScreen(NSWindow *window) {
  NSView *contentView = window.contentView;
  if (!contentView) return NSZeroRect;
  NSRect contentRectInWindow = [contentView convertRect:contentView.bounds toView:nil];
  return [window convertRectToScreen:contentRectInWindow];
}

static NSRect RosetteWindowContentRectRelativeToFrame(NSWindow *window) {
  NSRect frame = window.frame;
  NSRect content = RosetteWindowContentRectOnScreen(window);
  return NSMakeRect(content.origin.x - frame.origin.x,
                    content.origin.y - frame.origin.y,
                    content.size.width, content.size.height);
}

static CGImageRef RosetteCreateWindowContentImage(NSWindow *window) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CGImageRef fullImage = CGWindowListCreateImage(
      CGRectNull, kCGWindowListOptionIncludingWindow,
      (CGWindowID)window.windowNumber, kCGWindowImageBoundsIgnoreFraming);
#pragma clang diagnostic pop
  if (!fullImage) return nil;

  NSRect windowFrame = window.frame;
  NSRect contentRect = RosetteWindowContentRectRelativeToFrame(window);
  if (windowFrame.size.width <= 0.0 || windowFrame.size.height <= 0.0 ||
      NSIsEmptyRect(contentRect)) {
    CGImageRelease(fullImage);
    return nil;
  }

  const CGFloat scaleX = (CGFloat)CGImageGetWidth(fullImage) / windowFrame.size.width;
  const CGFloat scaleY = (CGFloat)CGImageGetHeight(fullImage) / windowFrame.size.height;
  const CGFloat top = windowFrame.size.height - contentRect.origin.y - contentRect.size.height;
  CGRect crop = CGRectMake(round(contentRect.origin.x * scaleX), round(top * scaleY),
                           round(contentRect.size.width * scaleX),
                           round(contentRect.size.height * scaleY));
  crop = CGRectIntersection(crop, CGRectMake(0, 0, CGImageGetWidth(fullImage),
                                              CGImageGetHeight(fullImage)));
  CGImageRef contentImage = (CGRectIsNull(crop) || CGRectIsEmpty(crop))
      ? nil : CGImageCreateWithImageInRect(fullImage, crop);
  CGImageRelease(fullImage);
  return contentImage;
}

@interface RosetteWindowVideoCapture : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) NSTask *captureTask;
@property(nonatomic, strong) NSString *captureControlPath;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *writerInput;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *videoAdaptor;
@property(nonatomic, assign) CGRect contentFraction;
@property(nonatomic, strong) AVAssetWriterInput *audioWriterInput;
@property(nonatomic, strong) NSURL *temporaryURL;
@property(nonatomic, strong) dispatch_queue_t sampleQueue;
@property(nonatomic, assign) CMTime sessionStartTime;
@property(atomic, assign) BOOL stopping;
@property(atomic, assign) BOOL started;
@property(atomic, assign) BOOL finishedSuccessfully;
@property(atomic, assign) BOOL finished;
@property(atomic, assign) BOOL stopCompletionClaimed;
@property(atomic, assign) BOOL receivedScreenSample;
@property(nonatomic, assign) uint64_t appendedVideoFrames;
@property(nonatomic, assign) uint64_t appendedAudioSamples;
@property(nonatomic, assign) uint64_t skippedNonCompleteFrames;
@property(nonatomic, assign) uint64_t framesMissingStatus;
@property(nonatomic, assign) BOOL presentRecording;
@property(nonatomic, assign) double recordingStart;
@property(nonatomic, assign) uint32_t pendingRecordingFrames;
@property(nonatomic, copy) void (^didFinish)(void);
- (void)startForWindow:(NSWindow *)window;
- (void)pollCaptureHelper;
- (void)startPresentForWindow:(NSWindow *)window;
- (void)appendPresentedFrame:(NSData *)bytes width:(uint32_t)width
                      height:(uint32_t)height format:(uint32_t)format time:(double)time;
- (void)stop;
- (void)finishWithTitle:(nullable NSString *)title message:(nullable NSString *)message;
@end

// Protected by the class monitor. The producer may be a Vulkan worker.
static RosetteWindowVideoCapture *g_present_recording;
static atomic_bool g_present_recording_active;

int rosette_macho_native_present_recording_active(void) {
  return atomic_load_explicit(&g_present_recording_active, memory_order_acquire);
}

uint32_t rosette_macho_native_present_record_frame(const RosetteMachOReadbackFrame *frame) {
  if (!frame || !frame->pixels || !frame->width || !frame->height ||
      frame->width > (64ull * 1024 * 1024) / 4 / frame->height ||
      frame->length != (uint64_t)frame->width * frame->height * 4 ||
      !(frame->format == 37 || frame->format == 43 || frame->format == 44 ||
        frame->format == 50 || frame->format == 51 || frame->format == 64)) return 4;
  RosetteWindowVideoCapture *capture;
  @synchronized ([RosetteWindowVideoCapture class]) {
    capture = g_present_recording;
    if (!capture || capture.stopping || capture.finished || capture.pendingRecordingFrames >= 2) return 0;
    capture.pendingRecordingFrames++;
  }
  // The Vulkan staging pointer expires when this call returns.
  NSData *bytes = [NSData dataWithBytes:frame->pixels length:(NSUInteger)frame->length];
  uint32_t width = frame->width, height = frame->height, format = frame->format;
  double time = NSProcessInfo.processInfo.systemUptime;
  dispatch_async(capture.sampleQueue, ^{
    if (!capture.stopping && !capture.finished)
      [capture appendPresentedFrame:bytes width:width height:height format:format time:time];
    @synchronized ([RosetteWindowVideoCapture class]) { capture.pendingRecordingFrames--; }
  });
  return 1;
}

// The forwarder resolves these optional callbacks by name.
__attribute__((used, retain)) static int (*const present_recording_active_anchor)(void) =
    rosette_macho_native_present_recording_active;
__attribute__((used, retain)) static uint32_t (*const present_record_frame_anchor)(
    const RosetteMachOReadbackFrame *) = rosette_macho_native_present_record_frame;

@implementation RosetteWindowVideoCapture

- (instancetype)init {
  self = [super init];
  if (self) {
    _sampleQueue = dispatch_queue_create("org.rosette.window-capture",
                                         DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (void)startPresentForWindow:(NSWindow *)window {
  self.window = window;
  self.presentRecording = YES;
  self.recordingStart = NSProcessInfo.processInfo.systemUptime;
  self.temporaryURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
      URLByAppendingPathComponent:[NSString stringWithFormat:@"rosette-capture-%@.mov",
                                    NSUUID.UUID.UUIDString]];
  @synchronized ([RosetteWindowVideoCapture class]) {
    g_present_recording = self;
    atomic_store_explicit(&g_present_recording_active, true, memory_order_release);
  }
  fprintf(stderr, "macho-processor: video recording armed source=completed-vulkan-readback audio=none\n");
  __weak RosetteWindowVideoCapture *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    RosetteWindowVideoCapture *capture = weakSelf;
    if (capture && !capture.started && !capture.stopping && !capture.finished)
      [capture finishWithTitle:@"Video capture unavailable"
                       message:@"No supported Vulkan frames arrived. Keep the game running and retry."];
  });
}

- (void)appendPresentedFrame:(NSData *)bytes width:(uint32_t)width
                      height:(uint32_t)height format:(uint32_t)format time:(double)time {
  if (!self.writer) {
    NSError *error = nil;
    self.writer = [[AVAssetWriter alloc] initWithURL:self.temporaryURL
        fileType:AVFileTypeQuickTimeMovie error:&error];
    // H.264 needs even dimensions.
    uint32_t encodedWidth = width & ~1u, encodedHeight = height & ~1u;
    if (!self.writer || encodedWidth < 2 || encodedHeight < 2) {
      [self finishWithTitle:@"Video capture failed" message:error.localizedDescription ?: @"Invalid video dimensions."];
      return;
    }
    self.writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
        outputSettings:@{AVVideoCodecKey: AVVideoCodecTypeH264,
                         AVVideoWidthKey: @(encodedWidth), AVVideoHeightKey: @(encodedHeight)}];
    self.writerInput.expectsMediaDataInRealTime = YES;
    if (![self.writer canAddInput:self.writerInput]) {
      [self finishWithTitle:@"Video capture failed" message:@"The system rejected the video format."];
      return;
    }
    [self.writer addInput:self.writerInput];
    self.videoAdaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc]
        initWithAssetWriterInput:self.writerInput sourcePixelBufferAttributes:@{
          (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
          (id)kCVPixelBufferWidthKey: @(encodedWidth), (id)kCVPixelBufferHeightKey: @(encodedHeight)}];
    if (![self.writer startWriting]) {
      [self finishWithTitle:@"Video capture failed" message:self.writer.error.localizedDescription];
      return;
    }
    self.sessionStartTime = CMTimeMakeWithSeconds(time - self.recordingStart, 1000000);
    [self.writer startSessionAtSourceTime:self.sessionStartTime];
    self.started = YES;
    fprintf(stderr, "macho-processor: video recording received first Vulkan frame\n");
  }
  if (!self.writerInput.readyForMoreMediaData) return;
  NSDictionary *settings = self.writerInput.outputSettings;
  size_t w = [settings[AVVideoWidthKey] unsignedLongValue], h = [settings[AVVideoHeightKey] unsignedLongValue];
  // The source may have odd dimensions. Its row stride remains the original width.
  size_t sourceWidth = width;
  if (sourceWidth < w || height < h || bytes.length != sourceWidth * (size_t)height * 4) {
    [self finishWithTitle:@"Video capture stopped" message:@"The game resolution changed during recording."];
    return;
  }
  CVPixelBufferRef pixel = NULL;
  if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, NULL, &pixel) != kCVReturnSuccess) return;
  if (CVPixelBufferLockBaseAddress(pixel, 0) != kCVReturnSuccess) { CVPixelBufferRelease(pixel); return; }
  uint8_t *dst = CVPixelBufferGetBaseAddress(pixel);
  size_t stride = CVPixelBufferGetBytesPerRow(pixel);
  const uint8_t *src = bytes.bytes;
  if (dst && src && (format == 44 || format == 50)) {
    // H.264 ignores alpha. Copy native BGRA rows without per-pixel conversion.
    for (size_t y = 0; y < h; ++y)
      memcpy(dst + y * stride, src + y * sourceWidth * 4, w * 4);
  } else if (dst && src) for (size_t y = 0; y < h; ++y) for (size_t x = 0; x < w; ++x) {
    const uint8_t *p = src + (y * sourceWidth + x) * 4;
    uint8_t *q = dst + y * stride + x * 4;
    if (format == 64) {
      uint32_t packed; memcpy(&packed, p, 4);
      q[2] = (packed & 1023) >> 2; q[1] = ((packed >> 10) & 1023) >> 2;
      q[0] = ((packed >> 20) & 1023) >> 2;
    } else if (format == 44 || format == 50) {
      q[0] = p[0]; q[1] = p[1]; q[2] = p[2];
    } else { q[0] = p[2]; q[1] = p[1]; q[2] = p[0]; }
    q[3] = 255;
  }
  CVPixelBufferUnlockBaseAddress(pixel, 0);
  BOOL ok = dst && src && [self.videoAdaptor appendPixelBuffer:pixel
      withPresentationTime:CMTimeMakeWithSeconds(time - self.recordingStart, 1000000)];
  CVPixelBufferRelease(pixel);
  if (ok) self.appendedVideoFrames++;
  else [self finishWithTitle:@"Video capture stopped"
                     message:self.writer.error.localizedDescription ?: @"The video encoder rejected a frame."];
}

- (void)startForWindow:(NSWindow *)window {
  self.window = window;
  self.temporaryURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
      URLByAppendingPathComponent:[NSString stringWithFormat:@"rosette-capture-%@.mov",
                                    NSUUID.UUID.UUIDString]];
  self.captureControlPath = [self.temporaryURL.path stringByAppendingString:@".stop"];
  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [[[NSBundle mainBundle] bundleURL]
      URLByAppendingPathComponent:@"Contents/MacOS/rosette_capture_helper"];
  NSString *logPath = [self.temporaryURL.path stringByAppendingString:@".log"];
  [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
  NSFileHandle *log = [NSFileHandle fileHandleForWritingAtPath:logPath];
  task.standardError = log;
  NSRect frame = window.frame;
  NSRect content = RosetteWindowContentRectRelativeToFrame(window);
  CGFloat fw = MAX(frame.size.width, 1), fh = MAX(frame.size.height, 1);
  task.arguments = @[[NSString stringWithFormat:@"%u", (unsigned)window.windowNumber],
      self.temporaryURL.path, self.captureControlPath,
      [NSString stringWithFormat:@"%.8f", content.origin.x / fw],
      [NSString stringWithFormat:@"%.8f", (fh - content.origin.y - content.size.height) / fh],
      [NSString stringWithFormat:@"%.8f", content.size.width / fw],
      [NSString stringWithFormat:@"%.8f", content.size.height / fh]];
  self.captureTask = task;
  NSError *error = nil;
  if (![task launchAndReturnError:&error]) {
    self.captureTask = nil;
    [self finishWithTitle:@"Video capture failed" message:error.localizedDescription];
    return;
  }
  [self pollCaptureHelper];
  self.started = YES;
  fprintf(stderr, "macho-processor: capture helper requested window=%u log=%s\n",
          (unsigned)window.windowNumber, logPath.UTF8String);
}

- (void)pollCaptureHelper {
  __weak RosetteWindowVideoCapture *weakSelf = self;
  RosetteCaptureAfterMain(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), ^{
    RosetteWindowVideoCapture *capture = weakSelf;
    if (!capture || capture.finished) return;
    NSString *done = [capture.captureControlPath stringByAppendingString:@".done"];
    NSString *result = [NSString stringWithContentsOfFile:done encoding:NSUTF8StringEncoding error:nil];
    // A helper killed by the system cannot write its completion marker.
    // Recover the menu state if the process exited before writing it.
    if (!result && capture.captureTask.isRunning) { [capture pollCaptureHelper]; return; }
    if (!result) {
      fprintf(stderr, "macho-processor: capture helper exited without completion status\n");
      result = @"1";
    }
    capture.finished = YES;
    capture.stopping = NO;
    capture.started = NO;
    capture.finishedSuccessfully = [result isEqualToString:@"0"] &&
        [[NSFileManager defaultManager] fileExistsAtPath:capture.temporaryURL.path];
    capture.captureTask = nil;
    if (!capture.finishedSuccessfully) {
      NSString *logPath = [capture.temporaryURL.path stringByAppendingString:@".log"];
      NSString *log = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
      NSString *reason = nil;
      for (NSString *line in [log componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if ([line hasPrefix:@"capture helper failed: "])
          reason = [line substringFromIndex:[@"capture helper failed: " length]];
      }
      RosetteToolbarShowAlert(capture.window, @"Video capture failed",
          [NSString stringWithFormat:@"%@\nCapture log: %@", reason ?: @"The capture helper exited before finishing.",
           [logPath stringByAbbreviatingWithTildeInPath]]);
    }
    if (capture.didFinish) capture.didFinish();
  });
}

// Copy only the game content from ScreenCaptureKit's window-sized BGRA
// surface. The writer owns the resulting buffer until it has encoded it.
static CVPixelBufferRef RosetteCaptureContentBuffer(CVPixelBufferRef source, CGRect fraction,
                                                   size_t width, size_t height) {
  if (!source || CVPixelBufferGetPixelFormatType(source) != kCVPixelFormatType_32BGRA) return NULL;
  size_t sw = CVPixelBufferGetWidth(source), sh = CVPixelBufferGetHeight(source);
  size_t x = (size_t)MAX(0, llround(fraction.origin.x * sw));
  size_t y = (size_t)MAX(0, llround(fraction.origin.y * sh));
  if (x > sw || y > sh || width > sw - x || height > sh - y) return NULL;
  CVPixelBufferRef output = NULL;
  if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                          NULL, &output) != kCVReturnSuccess) return NULL;
  if (CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
    CVPixelBufferRelease(output);
    return NULL;
  }
  if (CVPixelBufferLockBaseAddress(output, 0) != kCVReturnSuccess) {
    CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(output);
    return NULL;
  }
  const unsigned char *src = CVPixelBufferGetBaseAddress(source);
  unsigned char *dst = CVPixelBufferGetBaseAddress(output);
  size_t srcStride = CVPixelBufferGetBytesPerRow(source), dstStride = CVPixelBufferGetBytesPerRow(output);
  if (src && dst) {
    for (size_t row = 0; row < height; ++row)
      memcpy(dst + row * dstStride, src + (y + row) * srcStride + x * 4, width * 4);
  }
  CVPixelBufferUnlockBaseAddress(output, 0);
  CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
  if (!src || !dst) { CVPixelBufferRelease(output); return NULL; }
  return output;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
          ofType:(SCStreamOutputType)type {
  (void)stream;
  if (self.stopping || self.finished || !CMSampleBufferDataIsReady(sampleBuffer)) {
    return;
  }
  if (type == SCStreamOutputTypeScreen) {
    if (!self.receivedScreenSample) {
      self.receivedScreenSample = YES;
      fprintf(stderr, "macho-processor: screen capture stage=first-screen-sample\n");
    }
    NSInteger frameStatus = -1;
    if (!RosetteScreenFrameIsComplete(sampleBuffer, &frameStatus)) {
      if (frameStatus < 0) {
        self.framesMissingStatus++;
        if (self.framesMissingStatus <= 3) {
          fprintf(stderr,
                  "macho-processor: window video capture skipped screen sample: reason=missing_frame_status count=%llu\n",
                  (unsigned long long)self.framesMissingStatus);
        }
      } else {
        self.skippedNonCompleteFrames++;
        if (self.skippedNonCompleteFrames <= 3) {
          fprintf(stderr,
                  "macho-processor: window video capture skipped screen sample: reason=non_complete_frame status=%ld count=%llu\n",
                  (long)frameStatus, (unsigned long long)self.skippedNonCompleteFrames);
        }
      }
      return;
    }
  }
  if (type == SCStreamOutputTypeAudio) {
    AVAssetWriterInput *audioInput = self.audioWriterInput;
    if (!self.writer || !audioInput ||
        CMTIME_COMPARE_INLINE(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), <,
                              self.sessionStartTime)) {
      return;
    }
    if (audioInput.readyForMoreMediaData &&
        ![audioInput appendSampleBuffer:sampleBuffer]) {
      NSError *writerError = self.writer.error;
      RosetteLogVideoCaptureError(@"audio-sample-append", writerError);
      NSString *message = writerError.localizedDescription ?: @"The movie writer stopped accepting audio samples.";
      [self finishWithTitle:@"Video capture stopped" message:message];
    } else if (audioInput.readyForMoreMediaData) {
      self.appendedAudioSamples++;
    }
    return;
  }
  if (type != SCStreamOutputTypeScreen) return;
  if (!self.writer) {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!format) return;
    CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
    NSError *writerError = nil;
    self.writer = [[AVAssetWriter alloc] initWithURL:self.temporaryURL
                                            fileType:AVFileTypeQuickTimeMovie
                                               error:&writerError];
    if (!self.writer || dimensions.width <= 0 || dimensions.height <= 0) {
      [self finishWithTitle:@"Video capture failed"
                    message:writerError.localizedDescription ?: @"The captured frame had no usable video format."];
      return;
    }
    // H.264 requires even dimensions. Derive them from the actual captured
    // surface because the backing scale may differ from the requested scale.
    size_t width = ((size_t)MAX(2, llround(dimensions.width * self.contentFraction.size.width))) & ~(size_t)1;
    size_t height = ((size_t)MAX(2, llround(dimensions.height * self.contentFraction.size.height))) & ~(size_t)1;
    NSDictionary *settings = @{
      AVVideoCodecKey : AVVideoCodecTypeH264,
      AVVideoWidthKey : @(width),
      AVVideoHeightKey : @(height),
    };
    self.writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                           outputSettings:settings
                                                         sourceFormatHint:format];
    self.writerInput.expectsMediaDataInRealTime = YES;
    if (![self.writer canAddInput:self.writerInput]) {
      [self finishWithTitle:@"Video capture failed"
                    message:@"The system video encoder rejected the window format."];
      return;
    }
    [self.writer addInput:self.writerInput];
    self.videoAdaptor = [[AVAssetWriterInputPixelBufferAdaptor alloc]
        initWithAssetWriterInput:self.writerInput sourcePixelBufferAttributes:@{
          (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
          (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height)
        }];
    NSDictionary *audioSettings = @{
      AVFormatIDKey : @(kAudioFormatMPEG4AAC),
      AVSampleRateKey : @48000,
      AVNumberOfChannelsKey : @2,
      AVEncoderBitRateKey : @128000,
    };
    self.audioWriterInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                outputSettings:audioSettings];
    self.audioWriterInput.expectsMediaDataInRealTime = YES;
    if (![self.writer canAddInput:self.audioWriterInput]) {
      [self finishWithTitle:@"Video capture failed"
                    message:@"The system movie writer rejected the captured audio format."];
      return;
    }
    [self.writer addInput:self.audioWriterInput];
    if (![self.writer startWriting]) {
      RosetteLogVideoCaptureError(@"writer-start", self.writer.error);
      NSString *message = self.writer.error.localizedDescription ?: @"Could not open the movie file for writing.";
      [self finishWithTitle:@"Video capture failed" message:message];
      return;
    }
    self.sessionStartTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    [self.writer startSessionAtSourceTime:self.sessionStartTime];
  }
  if (self.writerInput.readyForMoreMediaData) {
    NSDictionary *settings = self.writerInput.outputSettings;
    size_t width = [settings[AVVideoWidthKey] unsignedLongValue];
    size_t height = [settings[AVVideoHeightKey] unsignedLongValue];
    CVPixelBufferRef cropped = RosetteCaptureContentBuffer(CMSampleBufferGetImageBuffer(sampleBuffer),
                                                           self.contentFraction, width, height);
    if (!cropped) {
      [self finishWithTitle:@"Video capture stopped" message:@"The captured window size changed or its pixels were unavailable."];
      return;
    }
    BOOL appended = [self.videoAdaptor appendPixelBuffer:cropped
                                    withPresentationTime:CMSampleBufferGetPresentationTimeStamp(sampleBuffer)];
    CVPixelBufferRelease(cropped);
    if (!appended) {
      RosetteLogVideoCaptureError(@"video-frame-append", self.writer.error);
      [self finishWithTitle:@"Video capture stopped"
                      message:self.writer.error.localizedDescription ?: @"The movie writer stopped accepting frames."];
    } else self.appendedVideoFrames++;
  }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  (void)stream;
  if (error && !self.stopping) {
    RosetteLogVideoCaptureError(@"stream-stop", error);
    [self finishWithTitle:@"Video capture stopped" message:error.localizedDescription];
  } else if (error) {
    RosetteLogVideoCaptureError(@"stream-stop-during-finish", error);
  }
}

- (void)stop {
  if (self.captureTask) {
    if (self.stopping) return;
    self.stopping = YES;
    [@"stop" writeToFile:self.captureControlPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return;
  }
  [self finishWithTitle:nil message:nil];
}

- (void)finishWithTitle:(NSString *)title message:(NSString *)message {
  // Serialize lifecycle transitions on the main queue, including failures
  // reported by the sample queue.
  if (![NSThread isMainThread]) {
    RosetteCaptureOnMain(^{ [self finishWithTitle:title message:message]; });
    return;
  }
  if (self.stopping || self.finished) return;
  self.stopping = YES;
  if (self.presentRecording) {
    @synchronized ([RosetteWindowVideoCapture class]) {
      if (g_present_recording == self) {
        atomic_store_explicit(&g_present_recording_active, false, memory_order_release);
        g_present_recording = nil;
      }
    }
  }
  __weak RosetteWindowVideoCapture *weakSelf = self;
  // A stalled asset writer must not permanently disable the toolbar.
  RosetteCaptureAfterMain(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), ^{
    RosetteWindowVideoCapture *capture = weakSelf;
    if (!capture || !capture.stopping || capture.finished) return;
    capture.finished = YES;
    capture.started = NO;
    capture.stopping = NO;
    capture.finishedSuccessfully = NO;
    SCStream *stream = capture.stream;
    if (stream) [stream stopCaptureWithCompletionHandler:^(NSError *error) { (void)error; }];
    dispatch_async(capture.sampleQueue, ^{
      [capture.writer cancelWriting];
      if (capture.temporaryURL) [[NSFileManager defaultManager] removeItemAtURL:capture.temporaryURL error:nil];
      capture.writer = nil;
      capture.writerInput = nil;
      capture.videoAdaptor = nil;
      capture.audioWriterInput = nil;
      capture.stream = nil;
    });
    RosetteToolbarShowAlert(capture.window, @"Video capture timed out",
                            @"The capture service or movie writer did not finish. You can start a new recording.");
    if (capture.didFinish) capture.didFinish();
  });
  void (^finishAfterStoppingStream)(NSError *) = ^(NSError *stopError) {
    RosetteWindowVideoCapture *strongSelf = weakSelf;
    if (!strongSelf) return;
    @synchronized (strongSelf) {
      if (strongSelf.stopCompletionClaimed) return;
      strongSelf.stopCompletionClaimed = YES;
    }
    dispatch_async(strongSelf.sampleQueue, ^{
      AVAssetWriter *writer = strongSelf.writer;
      AVAssetWriterInput *input = strongSelf.writerInput;
      AVAssetWriterInput *audioInput = strongSelf.audioWriterInput;
      fprintf(stderr,
              "macho-processor: window video capture finishing: title=%s message=%s video_frames=%llu audio_samples=%llu skipped_non_complete_frames=%llu frames_missing_status=%llu\n",
              RosetteUTF8OrEmpty(title), RosetteUTF8OrEmpty(message),
              (unsigned long long)strongSelf.appendedVideoFrames,
              (unsigned long long)strongSelf.appendedAudioSamples,
              (unsigned long long)strongSelf.skippedNonCompleteFrames,
              (unsigned long long)strongSelf.framesMissingStatus);
      if (stopError) {
        RosetteLogVideoCaptureError(@"stream-stop-completion", stopError);
      }
      if (!writer || writer.status != AVAssetWriterStatusWriting) {
        if (writer) {
          fprintf(stderr,
                  "macho-processor: window video capture writer not writing at stop: status=%ld\n",
                  (long)writer.status);
          RosetteLogVideoCaptureError(@"writer-not-writing", writer.error);
        }
        if (writer) [writer cancelWriting];
        RosetteCaptureOnMain(^{
          if (strongSelf.finished) return;
          strongSelf.finished = YES;
          strongSelf.finishedSuccessfully = NO;
          if (strongSelf.temporaryURL) {
            [[NSFileManager defaultManager] removeItemAtURL:strongSelf.temporaryURL error:nil];
          }
          if (title) {
            RosetteToolbarShowAlert(strongSelf.window, title,
                message ?: writer.error.localizedDescription ?: stopError.localizedDescription ?: @"Video capture did not complete.");
          } else {
            RosetteToolbarShowAlert(strongSelf.window, @"No video frames captured",
                stopError.localizedDescription ?: @"The window produced no frames while capture was active.");
          }
          strongSelf.stream = nil;
          strongSelf.writer = nil;
          strongSelf.writerInput = nil;
          strongSelf.videoAdaptor = nil;
          strongSelf.audioWriterInput = nil;
          strongSelf.started = NO;
          strongSelf.stopping = NO;
          if (strongSelf.didFinish) strongSelf.didFinish();
        });
        return;
      }
      if (input) [input markAsFinished];
      if (audioInput) [audioInput markAsFinished];
      [writer finishWritingWithCompletionHandler:^{
        RosetteCaptureOnMain(^{
          if (strongSelf.finished) return;
          strongSelf.finished = YES;
          strongSelf.finishedSuccessfully = !title && !stopError &&
              writer.status == AVAssetWriterStatusCompleted;
          fprintf(stderr,
                  "macho-processor: window video capture writer finished: status=%ld success=%s\n",
                  (long)writer.status, strongSelf.finishedSuccessfully ? "true" : "false");
          if (!strongSelf.finishedSuccessfully) {
            RosetteLogVideoCaptureError(@"writer-finish", writer.error ?: stopError);
          }
          strongSelf.stream = nil;
          strongSelf.writer = nil;
          strongSelf.writerInput = nil;
          strongSelf.videoAdaptor = nil;
          strongSelf.audioWriterInput = nil;
          strongSelf.started = NO;
          strongSelf.stopping = NO;
          if (title) {
            RosetteToolbarShowAlert(strongSelf.window, title,
                message ?: writer.error.localizedDescription ?: stopError.localizedDescription ?: @"Video capture failed.");
          } else if (strongSelf.finishedSuccessfully) {
            // The toolbar controller asks for a destination only after the
            // stream and asset writer have both stopped cleanly.
          } else {
            RosetteToolbarShowAlert(strongSelf.window, @"Video capture failed",
                                    writer.error.localizedDescription ?: stopError.localizedDescription ?: @"The movie file did not finish cleanly.");
          }
          if (!strongSelf.finishedSuccessfully && strongSelf.temporaryURL) {
            [[NSFileManager defaultManager] removeItemAtURL:strongSelf.temporaryURL error:nil];
          }
          if (strongSelf.didFinish) strongSelf.didFinish();
        });
      }];
    });
  };
  SCStream *stream = self.stream;
  if (stream) {
    [stream stopCaptureWithCompletionHandler:finishAfterStoppingStream];
    // Stop completion is asynchronous. Recover the controls if the service
    // never responds, while still finalizing any frames already written.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      NSError *timeout = [NSError errorWithDomain:@"RosetteCapture" code:1
          userInfo:@{NSLocalizedDescriptionKey: @"Screen capture did not stop in time."}];
      finishAfterStoppingStream(timeout);
    });
  } else {
    finishAfterStoppingStream(nil);
  }
}

@end

// Rosette's controls are menus in the macOS menu bar, not a window toolbar: a
// toolbar stays over the picture in fullscreen, while the system hides the menu
// bar there until the pointer reaches the top of the screen.
@interface RosetteNativeMenuController : NSObject <NSMenuItemValidation>
@property(nonatomic, weak) NSWindow *window;
@property(nonatomic, strong) NSMenuItem *frameItem;
@property(nonatomic, assign) BOOL fpsVisible;
@property(nonatomic, assign) NSInteger brightnessStep;
@property(nonatomic, strong) RosetteWindowVideoCapture *videoCapture;
@property(nonatomic, assign) BOOL captureTestScheduled;
@property(nonatomic, assign) uint64_t gfxrGeneration;
@property(nonatomic, assign) BOOL gfxrCapturePending;
- (void)installOnWindow:(NSWindow *)window;
- (void)pollGfxrAtPath:(NSString *)sourcePath
           generation:(uint64_t)generation
         baselineSize:(unsigned long long)baselineSize
         baselineDate:(NSDate *)baselineDate
         previousSize:(unsigned long long)previousSize
         previousDate:(NSDate *)previousDate
         stableChecks:(NSUInteger)stableChecks
             attempts:(NSUInteger)attempts;
- (void)saveCompletedGfxrAtPath:(NSString *)sourcePath generation:(uint64_t)generation;
@end

@implementation RosetteNativeMenuController

- (void)installOnWindow:(NSWindow *)window {
  if (!window) return;
  self.window = window;
  // Explicit diagnostic mode exercises the same menu action without
  // requiring synthetic input. Normal launches never start recording here.
  const char *testSeconds = getenv("ROSETTE_CAPTURE_TEST_SECONDS");
  if (testSeconds && !self.captureTestScheduled) {
    int seconds = atoi(testSeconds);
    if (seconds >= 2 && seconds <= 60) {
      self.captureTestScheduled = YES;
      __weak RosetteNativeMenuController *weakSelf = self;
      RosetteCaptureAfterMain(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), ^{
        RosetteNativeMenuController *controller = weakSelf;
        if (!controller || controller.videoCapture) return;
        fprintf(stderr, "macho-processor: screen capture test start\n");
        [controller toggleVideoCapture:nil];
        RosetteCaptureAfterMain(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), ^{
          RosetteNativeMenuController *active = weakSelf;
          if (active.videoCapture && !active.videoCapture.stopping) [active.videoCapture stop];
        });
      });
    }
  }
}

- (NSMenuItem *)addItem:(NSString *)title
                 action:(SEL)action
                    key:(NSString *)key
                     to:(NSMenu *)menu {
  NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:key];
  item.target = self;
  return item;
}

- (NSMenu *)submenu:(NSString *)title of:(NSMenu *)bar {
  NSMenuItem *holder = [bar addItemWithTitle:title action:nil keyEquivalent:@""];
  NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
  holder.submenu = menu;
  return menu;
}

- (NSMenu *)buildMenuBar {
  NSMenu *bar = [[NSMenu alloc] initWithTitle:@""];

  NSMenu *app = [self submenu:@"Rosette" of:bar];
  [app addItemWithTitle:@"Hide Rosette" action:@selector(hide:) keyEquivalent:@"h"];
  NSMenuItem *others = [app addItemWithTitle:@"Hide Others"
                                      action:@selector(hideOtherApplications:)
                               keyEquivalent:@"h"];
  others.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
  [app addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
  [app addItem:[NSMenuItem separatorItem]];
  [self addItem:@"Quit Game" action:@selector(quit:) key:@"q" to:app];

  NSMenu *capture = [self submenu:@"Capture" of:bar];
  [self addItem:@"Take Screenshot…" action:@selector(captureScreenshot:) key:@"s" to:capture];
  [self addItem:@"Record Video" action:@selector(toggleVideoCapture:) key:@"r" to:capture];
  [self addItem:@"Capture GFXR Frame…" action:@selector(saveGfxrCapture:) key:@"" to:capture];

  NSMenu *view = [self submenu:@"View" of:bar];
  [self addItem:@"Show FPS Counter" action:@selector(toggleFPS:) key:@"f" to:view];
  [view addItem:[NSMenuItem separatorItem]];
  [self addItem:@"Increase Brightness" action:@selector(increaseBrightness:) key:@"+" to:view];
  // The plus sign needs Shift on many keyboards. Accept the key without it.
  NSMenuItem *plain = [self addItem:@"Increase Brightness"
                             action:@selector(increaseBrightness:) key:@"=" to:view];
  plain.hidden = YES;
  plain.allowsKeyEquivalentWhenHidden = YES;
  [self addItem:@"Decrease Brightness" action:@selector(decreaseBrightness:) key:@"-" to:view];
  [view addItem:[NSMenuItem separatorItem]];
  // Information only: without an action the system draws it as plain text.
  self.frameItem = [view addItemWithTitle:@"No frame yet" action:nil keyEquivalent:@""];
  [view addItem:[NSMenuItem separatorItem]];
  NSMenuItem *full = [view addItemWithTitle:@"Enter Full Screen"
                                     action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
  full.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;

  NSMenu *windows = [self submenu:@"Window" of:bar];
  [windows addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  return bar;
}

// Every control always works. What an item says is read from the current state
// each time its menu opens, so nothing has to be kept in step with it.
- (BOOL)validateMenuItem:(NSMenuItem *)item {
  if (item.action == @selector(toggleFPS:)) {
    item.state = self.fpsVisible ? NSControlStateValueOn : NSControlStateValueOff;
  } else if (item.action == @selector(toggleVideoCapture:)) {
    item.title = self.videoCapture ? @"Stop Recording" : @"Record Video";
  }
  return YES;
}

// The same way out as the window's close button (native_window_quit.h), which
// refuses to be pressed in full screen. A 32-bit program ends by itself once
// its window is closed.
- (void)quit:(id)sender {
  if (self.window && !rosette_macho_native_quit_ends_run()) [self.window performClose:sender];
  else [NSApp terminate:sender];
}

- (void)captureScreenshot:(id)sender {
  (void)sender;
  NSWindow *window = self.window;
  if (!window) return;
  CGImageRef image = RosetteCreateWindowContentImage(window);
  if (!image) {
    RosetteToolbarShowAlert(window, @"Screenshot failed",
                            @"macOS could not return the game-content image. Check Screen Recording permission in System Settings, then retry.");
    return;
  }
  NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
  CGImageRelease(image);
  NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (!png) {
    RosetteToolbarShowAlert(window, @"Screenshot failed", @"Could not encode the captured window as PNG.");
    return;
  }
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.allowedContentTypes = @[UTTypePNG];
  panel.nameFieldStringValue = @"Rosette Screenshot.png";
  [panel beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
    if (response != NSModalResponseOK || !panel.URL) return;
    NSError *error = nil;
    if (![png writeToURL:panel.URL options:NSDataWritingAtomic error:&error]) {
      RosetteToolbarShowAlert(window, @"Screenshot save failed",
                              error.localizedDescription ?: @"Could not write the PNG file.");
    }
  }];
}

- (void)toggleFPS:(id)sender {
  (void)sender;
  self.fpsVisible = !self.fpsVisible;
  (void)rosette_macho_native_window_set_fps_visible(self.fpsVisible ? 1 : 0);
}

- (void)moveBrightnessBy:(NSInteger)steps {
  const NSInteger wanted =
      MIN(MAX(self.brightnessStep + steps, 0), kRosetteBrightnessSteps);
  if (wanted == self.brightnessStep) return;
  self.brightnessStep = wanted;
  (void)rosette_macho_native_window_set_post_brightness(
      (float)(kRosetteBrightnessLift * (double)wanted / (double)kRosetteBrightnessSteps));
}

- (void)increaseBrightness:(id)sender {
  (void)sender;
  [self moveBrightnessBy:1];
}

- (void)decreaseBrightness:(id)sender {
  (void)sender;
  [self moveBrightnessBy:-1];
}

- (void)toggleVideoCapture:(id)sender {
  (void)sender;
  if (self.videoCapture) {
    if (self.videoCapture.stopping) {
      RosetteToolbarShowAlert(self.window, @"Video capture is stopping",
                              @"Wait for the movie file to finish writing.");
      return;
    }
    [self.videoCapture stop];
    return;
  }
  NSWindow *window = self.window;
  if (!window) return;
  RosetteWindowVideoCapture *capture = [[RosetteWindowVideoCapture alloc] init];
  self.videoCapture = capture;
  __weak RosetteNativeMenuController *weakController = self;
  __weak RosetteWindowVideoCapture *weakCapture = capture;
  capture.didFinish = ^{
    RosetteNativeMenuController *strongController = weakController;
    RosetteWindowVideoCapture *strongCapture = weakCapture;
    if (!strongController || !strongCapture || strongController.videoCapture != strongCapture) return;
    strongController.videoCapture = nil;
    if (!strongCapture.finishedSuccessfully || !strongCapture.temporaryURL) return;
    if (getenv("ROSETTE_CAPTURE_TEST_SECONDS")) {
      fprintf(stderr, "macho-processor: screen capture test movie=%s\n",
              strongCapture.temporaryURL.fileSystemRepresentation);
      return;
    }

    NSWindow *captureWindow = strongController.window;
    NSURL *temporaryURL = strongCapture.temporaryURL;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[UTTypeQuickTimeMovie];
    panel.nameFieldStringValue = @"Rosette Capture.mov";
    [panel beginSheetModalForWindow:captureWindow completionHandler:^(NSModalResponse response) {
      NSFileManager *fileManager = [NSFileManager defaultManager];
      if (response != NSModalResponseOK || !panel.URL) {
        [fileManager removeItemAtURL:temporaryURL error:nil];
        RosetteToolbarShowAlert(captureWindow, @"Recording discarded",
                                @"The completed recording was not saved.");
        return;
      }

      NSURL *destinationURL = panel.URL;
      BOOL hasScopedAccess = [destinationURL startAccessingSecurityScopedResource];
      NSURL *directoryURL = [destinationURL URLByDeletingLastPathComponent];
      NSString *stagingName = [NSString stringWithFormat:@".rosette-capture-%@.mov",
                               [NSUUID UUID].UUIDString];
      NSURL *stagingURL = [directoryURL URLByAppendingPathComponent:stagingName];
      NSError *saveError = nil;
      BOOL saved = [fileManager copyItemAtURL:temporaryURL toURL:stagingURL error:&saveError];
      if (saved && [fileManager fileExistsAtPath:destinationURL.path]) {
        saved = [fileManager replaceItemAtURL:destinationURL
                                withItemAtURL:stagingURL
                               backupItemName:nil
                                      options:0
                             resultingItemURL:nil
                                        error:&saveError];
      } else if (saved) {
        saved = [fileManager moveItemAtURL:stagingURL toURL:destinationURL error:&saveError];
      }
      if (!saved) {
        [fileManager removeItemAtURL:stagingURL error:nil];
        if (hasScopedAccess) [destinationURL stopAccessingSecurityScopedResource];
        RosetteToolbarShowAlert(captureWindow, @"Video save failed",
                                saveError.localizedDescription ?: @"Could not move the completed recording to the selected location.");
        return;
      }
      [fileManager removeItemAtURL:temporaryURL error:nil];
      if (hasScopedAccess) [destinationURL stopAccessingSecurityScopedResource];
      RosetteToolbarShowAlert(captureWindow, @"Video saved",
                              [destinationURL.path stringByAbbreviatingWithTildeInPath]);
    }];
  };
  const char *source = getenv("ROSETTE_VIDEO_CAPTURE_SOURCE");
  if (source && strcmp(source, "vulkan") == 0) {
    [capture startPresentForWindow:window];
  } else if (RosetteScreenRecordingAllowed(window)) {
    [capture startForWindow:window];
  } else {
    if (capture.didFinish) capture.didFinish();
  }
}

- (void)saveGfxrCapture:(id)sender {
  (void)sender;
  NSWindow *window = self.window;
  if (self.gfxrCapturePending) {
    RosetteToolbarShowAlert(window, @"GFXR capture is already pending",
        @"Finish or cancel the current capture before starting another one.");
    return;
  }
  if (!RosetteGfxrCaptureIsArmed()) {
    RosetteToolbarShowAlert(window, @"Vulkan capture is not armed",
        @"GFXReconstruct must be loaded before Vulkan creates its instance. Quit and relaunch Rosette with ROSETTE_VULKAN_GFXR=hotkey, then use Capture GFXR.");
    return;
  }
  const char *capture_path = getenv("GFXRECON_CAPTURE_FILE");
  if (!capture_path || capture_path[0] == '\0') {
    RosetteToolbarShowAlert(window, @"Capture output is not configured",
        @"The capture layer is armed but did not publish GFXRECON_CAPTURE_FILE. Restart with the Rosette Vulkan capture launcher and retry.");
    return;
  }
  NSString *sourcePath = [NSString stringWithUTF8String:capture_path];
  NSDictionary *baseline = RosetteFileAttributes(sourcePath);
  unsigned long long baselineSize = [baseline[NSFileSize] unsignedLongLongValue];
  NSDate *baselineDate = baseline[NSFileModificationDate];
  self.gfxrCapturePending = YES;
  const uint64_t generation = ++self.gfxrGeneration;
  RosetteToolbarShowAlert(window, @"Ready for GFXR capture",
      [NSString stringWithFormat:@"Press the configured GFXReconstruct hotkey (%s by default) once in the game. After the dump finishes, choose where to save it.",
          getenv("GFXRECON_CAPTURE_TRIGGER") ?: "F10"]);
  [self pollGfxrAtPath:sourcePath generation:generation
        baselineSize:baselineSize baselineDate:baselineDate previousSize:0
        previousDate:nil stableChecks:0 attempts:0];
}

- (void)pollGfxrAtPath:(NSString *)sourcePath
            generation:(uint64_t)generation
          baselineSize:(unsigned long long)baselineSize
          baselineDate:(NSDate *)baselineDate
          previousSize:(unsigned long long)previousSize
          previousDate:(NSDate *)previousDate
          stableChecks:(NSUInteger)stableChecks
              attempts:(NSUInteger)attempts {
  if (generation != self.gfxrGeneration) return;
  NSDictionary *attributes = RosetteFileAttributes(sourcePath);
  unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
  NSDate *date = attributes[NSFileModificationDate];
  const BOOL changed = attributes && size > 0 &&
      (size != baselineSize || (date && ![date isEqualToDate:baselineDate]));
  const BOOL stable = changed && size == previousSize &&
      ((date == nil && previousDate == nil) || [date isEqualToDate:previousDate]);
  if (stable && stableChecks >= 2) {
    [self saveCompletedGfxrAtPath:sourcePath generation:generation];
    return;
  }
  if (attempts >= 240) {
    self.gfxrCapturePending = NO;
    RosetteToolbarShowAlert(self.window, @"No new GFXR capture detected",
        @"The capture file did not change within two minutes. Confirm the Vulkan layer is armed and trigger a one-frame capture before retrying.");
    return;
  }
  const NSUInteger nextStableChecks = stable ? stableChecks + 1 : 0;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                 dispatch_get_main_queue(), ^{
    [self pollGfxrAtPath:sourcePath generation:generation
          baselineSize:baselineSize baselineDate:baselineDate previousSize:size
          previousDate:date stableChecks:nextStableChecks attempts:attempts + 1];
  });
}

- (void)saveCompletedGfxrAtPath:(NSString *)sourcePath generation:(uint64_t)generation {
  if (generation != self.gfxrGeneration) return;
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"gfxr"] ?: UTTypeData];
  panel.nameFieldStringValue = @"Rosette Vulkan Capture.gfxr";
  [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
    if (generation != self.gfxrGeneration) return;
    self.gfxrCapturePending = NO;
    if (response != NSModalResponseOK || !panel.URL) return;
    NSString *destination = panel.URL.path;
    if ([sourcePath isEqualToString:destination]) {
      RosetteToolbarShowAlert(self.window, @"GFXR capture saved",
                              @"The completed capture is already at the selected path.");
      return;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *temporary = [destination stringByAppendingFormat:@".rosette-%@",
                          NSUUID.UUID.UUIDString];
    NSError *copyError = nil;
    if (![manager copyItemAtPath:sourcePath toPath:temporary error:&copyError]) {
      RosetteToolbarShowAlert(self.window, @"GFXR save failed",
          copyError.localizedDescription ?: @"Could not stage the capture file.");
      return;
    }
    NSURL *destinationURL = [NSURL fileURLWithPath:destination];
    NSURL *temporaryURL = [NSURL fileURLWithPath:temporary];
    BOOL saved = NO;
    if ([manager fileExistsAtPath:destination]) {
      saved = [manager replaceItemAtURL:destinationURL
                          withItemAtURL:temporaryURL
                         backupItemName:nil
                                options:0
                       resultingItemURL:nil
                                  error:&copyError];
    } else {
      saved = [manager moveItemAtURL:temporaryURL toURL:destinationURL error:&copyError];
    }
    if (saved) {
      RosetteToolbarShowAlert(self.window, @"GFXR capture saved",
          [destination stringByAbbreviatingWithTildeInPath]);
    } else {
      [manager removeItemAtPath:temporary error:nil];
      RosetteToolbarShowAlert(self.window, @"GFXR save failed",
          copyError.localizedDescription ?: @"Could not copy the capture file.");
    }
  }];
}

@end

static RosetteNativeMenuController *g_menu_controller;

void rosette_macho_native_menu_install(NSWindow *window) {
  if (!g_menu_controller) {
    g_menu_controller = [[RosetteNativeMenuController alloc] init];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    NSApp.mainMenu = [g_menu_controller buildMenuBar];
  }
  [g_menu_controller installOnWindow:window];
}

void rosette_macho_native_menu_set_frame(uint64_t frame) {
  g_menu_controller.frameItem.title =
      [NSString stringWithFormat:@"Frame %llu", (unsigned long long)frame];
}

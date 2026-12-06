/**
 * @file src/platform/macos/lock_capture.mm
 * @brief CGDisplayStream lock screen capture, resolved at runtime (see lock_capture.h).
 */
#include "src/platform/macos/lock_capture.h"

#include <atomic>
#include <CoreVideo/CVPixelBuffer.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach_time.h>

#if __has_feature(objc_arc)
  #error "lock_capture.mm releases dispatch objects by hand: build it without ARC"
#endif

namespace {
  // Mirrors of the SDK declarations, so the build does not depend on them (CGDisplayStream is deprecated).
  enum : int32_t {
    frame_complete = 0,  // kCGDisplayStreamFrameStatusFrameComplete
    frame_idle = 1,  // kCGDisplayStreamFrameStatusFrameIdle
    frame_blank = 2,  // kCGDisplayStreamFrameStatusFrameBlank
    stopped = 3,  // kCGDisplayStreamFrameStatusStopped
  };

  typedef void (^frame_handler_t)(int32_t status, uint64_t display_time, IOSurfaceRef surface, const void *update);
  typedef CFTypeRef (*create_fn)(CGDirectDisplayID display, size_t width, size_t height, int32_t pixel_format, CFDictionaryRef properties, dispatch_queue_t queue, frame_handler_t handler);
  typedef CGError (*start_stop_fn)(CFTypeRef stream);

  CFStringRef property_key(const char *name) {
    const auto key = (const CFStringRef *) dlsym(RTLD_DEFAULT, name);
    return key ? *key : nullptr;
  }
}  // namespace

struct lock_capture_s {
  CFTypeRef stream;
  dispatch_queue_t queue;
  dispatch_semaphore_t stopped;
  start_stop_fn stop;
  std::atomic<bool> stopping;
};

static void free_capture(lock_capture_t *capture) {
  if (capture->stream) {
    CFRelease(capture->stream);  // also releases the handler block
  }
  dispatch_release(capture->queue);
  dispatch_release(capture->stopped);
  delete capture;
}

lock_capture_t *lock_capture_start(CGDirectDisplayID display, uint32_t width, uint32_t height, uint32_t pixel_format, uint32_t fps, lock_capture_frame_cb callback, void *context) {
  const auto create = (create_fn) dlsym(RTLD_DEFAULT, "CGDisplayStreamCreateWithDispatchQueue");
  const auto start = (start_stop_fn) dlsym(RTLD_DEFAULT, "CGDisplayStreamStart");
  const auto stop = (start_stop_fn) dlsym(RTLD_DEFAULT, "CGDisplayStreamStop");
  if (!create || !start || !stop || !callback || width == 0 || height == 0 || width > 8192 || height > 8192) {
    return nullptr;
  }
  fps = fps < 1 ? 1 : (fps > 30 ? 30 : fps);

  mach_timebase_info_data_t timebase;
  mach_timebase_info(&timebase);

  auto capture = new lock_capture_s {};
  capture->queue = dispatch_queue_create("lumen.lock_capture", DISPATCH_QUEUE_SERIAL);
  capture->stopped = dispatch_semaphore_create(0);
  capture->stop = stop;

  CFMutableDictionaryRef properties = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (CFStringRef key = property_key("kCGDisplayStreamMinimumFrameTime")) {
    const double frame_time = 1.0 / fps;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &frame_time);
    CFDictionarySetValue(properties, key, value);
    CFRelease(value);
  }
  if (CFStringRef key = property_key("kCGDisplayStreamShowCursor")) {
    CFDictionarySetValue(properties, key, kCFBooleanTrue);
  }

  // The stream copies the block; it only captures plain values and the capture pointer.
  capture->stream = create(display, width, height, (int32_t) pixel_format, properties, capture->queue, ^(int32_t status, uint64_t display_time, IOSurfaceRef surface, const void *) {
    if (status == stopped) {
      dispatch_semaphore_signal(capture->stopped);
    } else if (status == frame_complete && surface && !capture->stopping) {
      callback(surface, (uint64_t) ((unsigned __int128) display_time * timebase.numer / timebase.denom), context);
    }
  });
  CFRelease(properties);

  if (!capture->stream || start(capture->stream) != kCGErrorSuccess) {
    dispatch_sync(capture->queue, ^ {});  // the handler must not outlive the struct
    free_capture(capture);
    return nullptr;
  }
  return capture;
}

void lock_capture_stop(lock_capture_t *capture) {
  if (!capture) {
    return;
  }
  capture->stopping = true;  // no new callback once stop has begun, even if the stream lingers
  capture->stop(capture->stream);
  if (dispatch_semaphore_wait(capture->stopped, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
    // shortcut: a stream that never reports Stopped leaks its struct, queue and stream; rare,
    // revisit if logs show stop timeouts. Still wait for a running callback: the caller frees its context.
    dispatch_sync(capture->queue, ^ {});
    return;
  }
  dispatch_sync(capture->queue, ^ {});  // let the Stopped handler (and any frame before it) return
  free_capture(capture);
}

bool lock_capture_surface_is_black(IOSurfaceRef surface) {
  if (!surface || IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) != KERN_SUCCESS) {
    return false;
  }

  const OSType format = IOSurfaceGetPixelFormat(surface);
  const bool video_range = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
  const bool biplanar = video_range || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
  const bool bgra = format == kCVPixelFormatType_32BGRA;

  bool black = false;
  if (biplanar || bgra) {
    const auto base = (const uint8_t *) (biplanar ? IOSurfaceGetBaseAddressOfPlane(surface, 0) : IOSurfaceGetBaseAddress(surface));
    const size_t stride = biplanar ? IOSurfaceGetBytesPerRowOfPlane(surface, 0) : IOSurfaceGetBytesPerRow(surface);
    const size_t width = biplanar ? IOSurfaceGetWidthOfPlane(surface, 0) : IOSurfaceGetWidth(surface);
    const size_t height = biplanar ? IOSurfaceGetHeightOfPlane(surface, 0) : IOSurfaceGetHeight(surface);
    if (base && width && height) {
      constexpr size_t grid = 64;
      uint64_t sum = 0;
      for (size_t gy = 0; gy < grid; gy++) {
        const uint8_t *row = base + (2 * gy + 1) * height / (2 * grid) * stride;
        for (size_t gx = 0; gx < grid; gx++) {
          const size_t x = (2 * gx + 1) * width / (2 * grid);
          sum += biplanar ? row[x] : (row[x * 4] + row[x * 4 + 1] + row[x * 4 + 2]) / 3;
        }
      }
      const uint64_t mean = sum / (grid * grid);
      black = mean < (video_range ? 20u : 4u);
    }
  }

  IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
  return black;
}

bool lock_capture_screen_locked(void) {
  CFDictionaryRef session = CGSessionCopyCurrentDictionary();
  if (!session) {
    return false;
  }
  const auto locked = (CFBooleanRef) CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
  const bool result = locked && CFGetTypeID(locked) == CFBooleanGetTypeID() && CFBooleanGetValue(locked);
  CFRelease(session);
  return result;
}

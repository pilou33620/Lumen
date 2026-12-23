/**
 * @file src/platform/macos/display.mm
 * @brief Definitions for display capture on macOS.
 */
// system includes
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

// local includes
#include "src/config.h"
#include "src/logging.h"
#include "src/platform/common.h"
#include "src/platform/macos/av_img_t.h"
#include "src/platform/macos/av_video.h"
#include "src/platform/macos/capture_guard.h"
#include "src/platform/macos/hdr_capture.h"
#include "src/platform/macos/lock_capture.h"
#include "src/platform/macos/lock_screen_protocol.h"
#include "src/platform/macos/misc.h"
#include "src/platform/macos/nv12_zero_device.h"
#include "src/utility.h"
#import "src/platform/macos/sc_capture.h"

// Avoid conflict between AVFoundation and libavutil both defining AVMediaType
#define AVMediaType AVMediaType_FFmpeg
#include "src/video.h"
#undef AVMediaType

namespace fs = std::filesystem;

namespace platf {
  using namespace std::literals;

  /**
   * @brief Fill a locked CoreVideo pixel buffer with black.
   *
   * @param buffer Pixel buffer that is already locked for writing.
   */
  static void zero_planes(CVPixelBufferRef buffer) {
    auto plane_count = CVPixelBufferGetPlaneCount(buffer);
    if (plane_count == 0) {
      auto size = (std::size_t) CVPixelBufferGetBytesPerRow(buffer) * (std::size_t) CVPixelBufferGetHeight(buffer);
      std::memset(CVPixelBufferGetBaseAddress(buffer), 0, size);
      return;
    }

    for (auto plane = 0u; plane < plane_count; ++plane) {
      auto size = (std::size_t) CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * (std::size_t) CVPixelBufferGetHeightOfPlane(buffer, plane);
      // Zero chroma is green in NV12/P010: neutral chroma is the mid value (0x80, or 0x8080 for P010).
      std::memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), plane == 0 ? 0 : 0x80, size);
    }
  }

  /**
   * @brief Create an IOSurface backed pixel buffer, as the zero copy encoder expects.
   *
   * @param width Width in pixels.
   * @param height Height in pixels.
   * @param pixel_format CoreVideo pixel format.
   * @return The pixel buffer (+1 reference), or NULL on failure.
   */
  static CVPixelBufferRef create_pixel_buffer(int width, int height, OSType pixel_format) {
    CVPixelBufferRef pixelBuffer = NULL;
    NSDictionary *attrs = @{
      (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVReturn status = CVPixelBufferCreate(
      kCFAllocatorDefault, width, height,
      pixel_format,
      (__bridge CFDictionaryRef)attrs,
      &pixelBuffer);
    return status == kCVReturnSuccess ? pixelBuffer : NULL;
  }

  /**
   * @brief Wrap a pixel buffer in an untimed CMSampleBuffer for the av_img pipeline.
   *
   * @param pixelBuffer Pixel buffer to wrap; the sample buffer retains it.
   * @return The sample buffer (+1 reference), or NULL on failure.
   */
  static CMSampleBufferRef wrap_sample_buffer(CVPixelBufferRef pixelBuffer) {
    CMVideoFormatDescriptionRef formatDesc = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &formatDesc);

    CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
    CMSampleBufferRef sampleBuffer = NULL;
    CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, YES, NULL, NULL, formatDesc, &timing, &sampleBuffer);

    if (formatDesc) CFRelease(formatDesc);
    return sampleBuffer;
  }

  /**
   * @brief Process a CMSampleBuffer frame into an img_t for the encoder pipeline.
   * Shared between AVFoundation and ScreenCaptureKit capture backends.
   */
  static bool process_frame(CMSampleBufferRef sampleBuffer, img_t *img) {
    // Check for valid pixel data before processing (SCK can deliver status frames without image content)
    CVPixelBufferRef pixBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixBuf) {
      return false;
    }

    // Measurement point for the capture backend queue: how long a composed frame waited before
    // this handler ran. This is the number the capture queue QoS class controls.
    const auto sample_time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_VALID(sample_time)) {
      const auto host_time = CMClockGetTime(CMClockGetHostTimeClock());
      const auto queued_ms = (CMTimeGetSeconds(host_time) - CMTimeGetSeconds(sample_time)) * 1000.0;
      if (queued_ms >= 0.0) {
        static logging::min_max_avg_periodic_logger<double> capture_queue_logger {debug, "Video: sample queue delivery", "ms"};
        capture_queue_logger.collect_and_log(queued_ms);
      }
    }

    auto new_sample_buffer = std::make_shared<av_sample_buf_t>(sampleBuffer);
    auto new_pixel_buffer = std::make_shared<av_pixel_buf_t>(new_sample_buffer->buf);

    auto av_img = (av_img_t *) img;

    auto old_data_retainer = std::make_shared<temp_retain_av_img_t>(
      av_img->sample_buffer,
      av_img->pixel_buffer,
      img->data
    );

    av_img->sample_buffer = new_sample_buffer;
    av_img->pixel_buffer = new_pixel_buffer;

    // The zero copy encode path reads the CVPixelBufferRef itself, so taking the CPU base address
    // here would lock the IOSurface on every captured frame for nothing.
    img->data = requires_cpu_copy(new_pixel_buffer->buf) ? new_pixel_buffer->data() : nullptr;

    fill_img_geometry(img, new_pixel_buffer->buf);

    old_data_retainer = nullptr;
    return true;
  }

  // ── Lock screen source (ScreenCaptureKit sees nothing while locked) ──

  /**
   * @brief One plane of a lock screen frame in host memory.
   */
  struct lock_plane_t {
    const std::uint8_t *data;  ///< First row.
    std::size_t bytes_per_row;  ///< Row stride.
    std::size_t rows;  ///< Number of rows.
  };

  /**
   * @brief Read exactly size bytes from a socket.
   *
   * @param fd Connected socket.
   * @param buf Destination.
   * @param size Bytes to read.
   * @return False when the socket closed or failed first.
   */
  static bool read_full(int fd, void *buf, std::size_t size) {
    auto p = static_cast<std::uint8_t *>(buf);
    while (size > 0) {
      const auto n = recv(fd, p, size, 0);
      if (n < 0 && errno == EINTR) {
        continue;
      }
      if (n <= 0) {
        return false;
      }
      p += n;
      size -= (std::size_t) n;
    }
    return true;
  }

  /**
   * @brief Feeds the stream with the macOS lock screen while the session is locked.
   *
   * Tries CGDisplayStream in this process first (lock_capture.h). macOS may blank the lock screen
   * for that capturer, so if it only shows black the source switches to the root helper daemon
   * (lock_screen_protocol.h). Callbacks and the reader thread use `this`; stop() waits for both, so
   * the owner just has to destroy the source before releasing the guard.
   */
  struct lock_source_t {
    SunshineCaptureCallbackGuard *guard;  ///< Not retained: the owning capture() destroys this source before releasing it.
    const int width;  ///< Pushed frame width (the encoder size).
    const int height;  ///< Pushed frame height.
    const OSType format;  ///< Pushed pixel format, the one ScreenCaptureKit was configured with.
    const OSType source_format;  ///< Format asked from the sources: 8 bit 4:2:0 is widened to P010 here.
    const bool hdr;  ///< The stream is labelled PQ, so widened SDR values are converted to it.
    CGDirectDisplayID display_id {};  ///< Display being captured.
    std::uint32_t fps {};  ///< Requested frame rate.
    std::atomic<std::uint64_t> pushed {};  ///< Frames pushed since the last report.
    std::chrono::steady_clock::time_point next_report {std::chrono::steady_clock::now() + std::chrono::seconds {20}};  ///< Next pushed frames report.

    lock_capture_t *in_process {};  ///< Strategy 1 capture, or NULL.
    std::chrono::steady_clock::time_point in_process_start;  ///< When strategy 1 started.
    std::atomic<int> black_frames {};  ///< Black frames seen by strategy 1 before any content.
    std::atomic<bool> saw_content {};  ///< Strategy 1 delivered a non-black frame.

    int fd {-1};  ///< Strategy 2 socket to the helper daemon, or -1.
    std::thread reader;  ///< Strategy 2 frame reader.
    std::atomic<bool> stopping {};  ///< Set before the socket is shut down on purpose.
    std::atomic<bool> reader_done {};  ///< The reader thread has returned (stream closed or invalid).
    std::atomic<std::uint64_t> helper_frames {};  ///< Frames the current helper stream delivered.
    bool helper_tried {};  ///< Strategy 1 already tried to hand over to strategy 2.
    int helper_restarts {};  ///< Reconnections after the helper stream ended during this lock.

    /**
     * @brief Bind the source to the capture's guard and output frame layout.
     *
     * @param guard Capture callback guard, alive for the whole life of this source.
     * @param width Output width.
     * @param height Output height.
     * @param format Output pixel format.
     * @param hdr Whether the session streams an HDR (PQ) picture.
     */
    lock_source_t(SunshineCaptureCallbackGuard *guard, int width, int height, OSType format, bool hdr):
        guard {guard},
        width {width},
        height {height},
        format {format},
        source_format {source_format_for(format)},
        hdr {hdr} {
    }

    /**
     * @brief Format to ask the sources for: they deliver 8 bit only, so P010 is widened here.
     *
     * @param format Output pixel format.
     * @return The source pixel format.
     */
    static OSType source_format_for(OSType format) {
      switch (format) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
          return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
          return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        default:
          return format;
      }
    }

    ~lock_source_t() {
      stop();
    }

    /**
     * @brief Start strategy 1, or strategy 2 when strategy 1 is known blank or fails to start.
     *
     * @param display Display to capture.
     * @param frame_rate Frame rate, already clamped to [1, LUMEN_LOCK_MAX_FPS].
     */
    void start(CGDirectDisplayID display, std::uint32_t frame_rate) {
      display_id = display;
      fps = frame_rate;
      // Tried again on every lock: a black fade while locking must not disable it for good.
      in_process = lock_capture_start(display_id, (std::uint32_t) width, (std::uint32_t) height, source_format, fps, on_in_process_frame, this);
      if (in_process) {
        in_process_start = std::chrono::steady_clock::now();
        BOOST_LOG(info) << "Lock screen: capturing display "sv << display_id << " in process (CGDisplayStream) at "sv << fps << " fps"sv;
        return;
      }
      BOOST_LOG(warning) << "Lock screen: in-process capture failed to start, trying the lock screen helper"sv;
      start_helper();
    }

    /**
     * @brief Called from the capture loop: switch to strategy 2 on a blank capture, report progress.
     */
    void poll() {
      const auto now = std::chrono::steady_clock::now();
      if (in_process && !saw_content && !helper_tried && (black_frames >= 10 || now - in_process_start >= std::chrono::seconds {1})) {
        helper_tried = true;
        BOOST_LOG(warning) << "Lock screen: in-process capture showed only black ("sv << black_frames.load() << " frames), switching to the lock screen helper"sv;
        if (start_helper()) {
          lock_capture_stop(in_process);
          in_process = nullptr;
        } else {
          // Without the helper, keep the in-process capture: the black may only be the locking fade.
          BOOST_LOG(info) << "Lock screen: keeping the in-process capture"sv;
        }
      }
      // The helper's capture process ends on an unlock race, a slow reader or a restart: reconnect.
      // A stream that ended before its first frame was refused (macOS shows a capture confirmation
      // for each new attempt), so it is not retried until the next lock.
      if (fd >= 0 && reader_done && helper_restarts < 3) {
        if (helper_frames == 0) {
          BOOST_LOG(warning) << "Lock screen: the lock screen helper sent no image. macOS probably refused the capture: "
                                "on the Mac, allow cc.saxcave.lumax.lockscreen in the screen recording prompt, then lock again"sv;
          helper_restarts = 3;
        } else {
          ++helper_restarts;
          stop_helper();
          BOOST_LOG(info) << "Lock screen: reconnecting to the lock screen helper (attempt "sv << helper_restarts << ")"sv;
          start_helper();
        }
      }

      if (now >= next_report) {
        next_report = now + std::chrono::seconds {20};
        BOOST_LOG(info) << "Lock screen: pushed "sv << pushed.exchange(0) << " frames in the last 20 s ("sv << (in_process ? "in process"sv : fd >= 0 ? "helper"sv : "no source"sv) << ")"sv;
      }
    }

    /**
     * @brief Stop both strategies; returns once no callback or reader can touch this source.
     */
    void stop() {
      lock_capture_stop(in_process);
      in_process = nullptr;
      stop_helper();
    }

    /**
     * @brief Stop strategy 2; returns once the reader thread has finished.
     */
    void stop_helper() {
      if (fd >= 0) {
        stopping = true;
        shutdown(fd, SHUT_RDWR);  // wakes the reader's blocking recv
        if (reader.joinable()) {
          reader.join();
        }
        close(fd);
        fd = -1;
      }
    }

    /**
     * @brief Strategy 1 frame callback, on lock_capture's private queue.
     *
     * @param surface Captured frame, valid only during the call.
     * @param context The lock_source_t.
     */
    static void on_in_process_frame(IOSurfaceRef surface, std::uint64_t, void *context) {
      auto source = static_cast<lock_source_t *>(context);
      if (!source->saw_content) {
        if (lock_capture_surface_is_black(surface)) {
          ++source->black_frames;
          return;
        }
        source->saw_content = true;
      }

      if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) != KERN_SUCCESS) {
        return;
      }
      lock_plane_t planes[2] {};
      const std::size_t plane_count = IOSurfaceGetPlaneCount(surface);
      if (plane_count == 0) {
        planes[0] = {static_cast<const std::uint8_t *>(IOSurfaceGetBaseAddress(surface)), IOSurfaceGetBytesPerRow(surface), IOSurfaceGetHeight(surface)};
      }
      for (std::size_t p = 0; p < std::min<std::size_t>(plane_count, 2); ++p) {
        planes[p] = {static_cast<const std::uint8_t *>(IOSurfaceGetBaseAddressOfPlane(surface, p)), IOSurfaceGetBytesPerRowOfPlane(surface, p), IOSurfaceGetHeightOfPlane(surface, p)};
      }
      source->push_frame(planes, plane_count == 0 ? 1 : plane_count);
      IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
    }

    /**
     * @brief Strategy 2: connect to the root helper daemon and start the reader thread.
     *
     * @return False when the helper could not be reached.
     */
    bool start_helper() {
      const int s = socket(AF_UNIX, SOCK_STREAM, 0);
      if (s < 0) {
        BOOST_LOG(error) << "Lock screen: socket() failed: "sv << std::strerror(errno);
        return false;
      }
      int one = 1;
      setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

      sockaddr_un addr {};
      addr.sun_family = AF_UNIX;
      std::strncpy(addr.sun_path, LUMEN_LOCK_SOCKET_PATH, sizeof(addr.sun_path) - 1);
      if (connect(s, (const sockaddr *) &addr, sizeof(addr)) != 0) {
        BOOST_LOG(warning) << "Lock screen helper is not installed or refused the connection (run the Lumax installer again): "sv << LUMEN_LOCK_SOCKET_PATH << ": "sv << std::strerror(errno);
        close(s);
        return false;
      }

      const lock_request_t request {LUMEN_LOCK_MAGIC, LUMEN_LOCK_VERSION, display_id, (std::uint32_t) width, (std::uint32_t) height, source_format, fps};
      if (send(s, &request, sizeof(request), 0) != (ssize_t) sizeof(request)) {
        BOOST_LOG(error) << "Lock screen: could not send the request to the lock screen helper: "sv << std::strerror(errno);
        close(s);
        return false;
      }

      fd = s;
      stopping = false;
      reader_done = false;
      helper_frames = 0;
      reader = std::thread([this]() {
        read_helper_frames();
        reader_done = true;
      });
      BOOST_LOG(info) << "Lock screen: streaming display "sv << display_id << " from the lock screen helper at "sv << fps << " fps"sv;
      return true;
    }

    /**
     * @brief Check a frame header from the root helper against the request.
     *
     * @param h Header read from the socket.
     * @return True when the payload can be read and copied safely.
     */
    bool valid_header(const lock_frame_header_t &h) const {
      const bool bgra = source_format == kCVPixelFormatType_32BGRA;
      if (h.magic != LUMEN_LOCK_MAGIC || h.width != (std::uint32_t) width || h.height != (std::uint32_t) height ||
          h.pixel_format != source_format || h.plane_count != (bgra ? 0u : 2u) || h.plane_height[0] != h.height) {
        return false;
      }
      if (!bgra && h.plane_height[1] != h.height / 2 && h.plane_height[1] != (h.height + 1) / 2) {
        return false;
      }

      // Strides must hold a row and may only add alignment padding, which also caps the payload.
      const std::uint64_t min_row[2] = {bgra ? h.width * 4ull : h.width, (h.width + 1ull) & ~1ull};
      std::uint64_t payload = 0;
      for (int p = 0; p < (bgra ? 1 : 2); ++p) {
        if (h.bytes_per_row[p] < min_row[p] || h.bytes_per_row[p] > min_row[p] + 4096) {
          return false;
        }
        payload += (std::uint64_t) h.bytes_per_row[p] * h.plane_height[p];
      }
      return payload == h.payload_size;
    }

    /**
     * @brief Strategy 2 reader thread: validate and push every frame until the socket closes.
     */
    void read_helper_frames() {
      std::vector<std::uint8_t> payload;
      lock_frame_header_t h;
      while (read_full(fd, &h, sizeof(h))) {
        if (!valid_header(h)) {
          BOOST_LOG(error) << "Lock screen: invalid frame from the lock screen helper, disconnecting"sv;
          return;
        }
        payload.resize(h.payload_size);
        if (!read_full(fd, payload.data(), payload.size())) {
          break;
        }
        const lock_plane_t planes[2] = {
          {payload.data(), h.bytes_per_row[0], h.plane_height[0]},
          {payload.data() + (std::size_t) h.bytes_per_row[0] * h.plane_height[0], h.bytes_per_row[1], h.plane_height[1]},
        };
        push_frame(planes, h.plane_count == 0 ? 1 : 2);
        ++helper_frames;
      }
      if (!stopping) {
        BOOST_LOG(warning) << "Lock screen: the lock screen helper closed the stream"sv;
      }
    }

    /**
     * @brief Copy a lock screen frame into a new pixel buffer and push it like a ScreenCaptureKit frame.
     *
     * Called on lock_capture's queue or the reader thread; the guard serializes the push with the
     * capture thread. Any failure drops the frame.
     *
     * @param planes Source planes in source_format (one for BGRA, two for 4:2:0).
     * @param plane_count Number of planes.
     */
    void push_frame(const lock_plane_t *planes, std::size_t plane_count) {
      // The reader thread has no autorelease pool, and create_pixel_buffer autoreleases.
      @autoreleasepool {
        CVPixelBufferRef pixelBuffer = create_pixel_buffer(width, height, format);
        if (!pixelBuffer) {
          return;
        }
        auto pixel_release = util::fail_guard([pixelBuffer]() {
          CVPixelBufferRelease(pixelBuffer);
        });

        const std::size_t dst_planes = CVPixelBufferGetPlaneCount(pixelBuffer);
        if (plane_count != (dst_planes == 0 ? 1 : dst_planes)) {
          return;
        }
        const bool widen = format != source_format;  // 8 bit to P010: the value goes in the high byte

        CVPixelBufferLockBaseAddress(pixelBuffer, 0);
        for (std::size_t p = 0; p < plane_count; ++p) {
          auto dst = static_cast<std::uint8_t *>(dst_planes ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, p) : CVPixelBufferGetBaseAddress(pixelBuffer));
          const std::size_t dst_stride = dst_planes ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, p) : CVPixelBufferGetBytesPerRow(pixelBuffer);
          const std::size_t rows = std::min(planes[p].rows, dst_planes ? CVPixelBufferGetHeightOfPlane(pixelBuffer, p) : CVPixelBufferGetHeight(pixelBuffer));
          const std::size_t row_bytes = std::min(planes[p].bytes_per_row, widen ? dst_stride / 2 : dst_stride);
          const std::uint16_t *table = hdr ? (p == 0 ? macos_hdr::sdr_to_pq_tables().luma : macos_hdr::sdr_to_pq_tables().chroma).data() : nullptr;
          for (std::size_t r = 0; r < rows; ++r) {
            const std::uint8_t *src = planes[p].data + r * planes[p].bytes_per_row;
            if (widen) {
              auto dst_row = reinterpret_cast<std::uint16_t *>(dst + r * dst_stride);
              for (std::size_t i = 0; i < row_bytes; ++i) {
                dst_row[i] = table ? table[src[i]] : (std::uint16_t) (src[i] << 8);
              }
            } else {
              std::memcpy(dst + r * dst_stride, src, row_bytes);
            }
          }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

        CMSampleBufferRef sampleBuffer = wrap_sample_buffer(pixelBuffer);
        if (!sampleBuffer) {
          return;
        }
        auto sample_release = util::fail_guard([sampleBuffer]() {
          CFRelease(sampleBuffer);
        });

        std::shared_ptr<img_t> img_out;
        if (![guard pullImage:&img_out] || !process_frame(sampleBuffer, img_out.get()) || ![guard pushImage:&img_out captured:YES]) {
          return;
        }
        ++pushed;
      }
    }
  };

  // ── AVFoundation capture backend (AVCaptureScreenInput) ──────────────

  struct av_display_t: public display_t {
    AVVideo *av_capture {};
    CGDirectDisplayID display_id {};

    ~av_display_t() override {
      [av_capture release];
    }

    capture_e capture(const push_captured_image_cb_t &push_captured_image_cb, const pull_free_image_cb_t &pull_free_image_cb, bool *cursor) override {
      streamed_display = display_id;
      // AVFoundation delivers frames on its own output queue while the polling loop below runs on
      // the capture thread. Both paths touch the image pool owned by video::captureThread(), so
      // every callback goes through the guard to keep that pool single threaded. The guard is
      // owned by an object retained by the capture block, so a late frame cannot call into the
      // capture thread's callbacks after this function returns.
      auto guard = [[SunshineCaptureCallbackGuard alloc] initWithPushCallback:push_captured_image_cb pullCallback:pull_free_image_cb];
      auto guard_release = util::fail_guard([&guard]() {
        [guard detach];
        [guard release];
      });

      auto signal = [av_capture capture:^(CMSampleBufferRef sampleBuffer) {
        std::shared_ptr<img_t> img_out;
        if (![guard pullImage:&img_out]) {
          // got interrupt signal
          // returning false here stops capture backend
          return false;
        }
        if (!process_frame(sampleBuffer, img_out.get())) {
          return true;  // skip this frame but continue capturing
        }
        if (![guard pushImage:&img_out captured:YES]) {
          // got interrupt signal
          // returning false here stops capture backend
          return false;
        }
        return true;
      }];

      if (!signal) {
        BOOST_LOG(error) << "AVFoundation capture failed to start"sv;
        return capture_e::error;
      }

      // Poll with timeout instead of waiting forever, so the capture thread
      // can respond to session shutdown and not deadlock on teardown.
      while (dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC)) != 0) {
        std::shared_ptr<img_t> probe_img;
        if (![guard pullImage:&probe_img]) {
          // Session is shutting down. Signal the semaphore so we exit the wait.
          // Don't call stopCapture here — the callback will detect shutdown on its
          // next invocation and do a clean teardown. Force-stopping AVFoundation
          // corrupts capture state for this display, causing black frames on reconnect.
          dispatch_semaphore_signal(signal);
          break;
        }
      }
      return capture_e::ok;
    }

    std::shared_ptr<img_t> alloc_img() override {
      return std::make_shared<av_img_t>();
    }

    std::unique_ptr<avcodec_encode_device_t> make_avcodec_encode_device(pix_fmt_e pix_fmt) override {
      if (pix_fmt == pix_fmt_e::yuv420p) {
        av_capture.pixelFormat = kCVPixelFormatType_32BGRA;
        return std::make_unique<avcodec_encode_device_t>();
      } else if (pix_fmt == pix_fmt_e::nv12 || pix_fmt == pix_fmt_e::p010) {
        auto device = std::make_unique<nv12_zero_device>();
        device->init(static_cast<void *>(av_capture), pix_fmt, setResolution, setPixelFormat);
        return device;
      } else {
        BOOST_LOG(error) << "Unsupported Pixel Format."sv;
        return nullptr;
      }
    }

    int dummy_img(img_t *img) override {
      if (!platf::is_screen_capture_allowed()) {
        return 1;
      }

      // Create a synthetic dummy frame to avoid starting a capture session.
      // Starting and stopping AVFoundation capture for dummy_img can cause
      // timeouts on virtual displays and interfere with the main capture.
      int w = av_capture.frameWidth;
      int h = av_capture.frameHeight;

      // Match the pixel format the capture backend is configured for: a dummy frame in a fixed
      // format would be handed to a zero copy encoder that expects NV12/P010.
      CVPixelBufferRef pixelBuffer = NULL;
      NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
      };
      CVReturn status = CVPixelBufferCreate(
        kCFAllocatorDefault, w, h,
        av_capture.pixelFormat,
        (__bridge CFDictionaryRef)attrs,
        &pixelBuffer);

      if (status != kCVReturnSuccess || !pixelBuffer) {
        BOOST_LOG(error) << "AVFoundation dummy_img: failed to create pixel buffer"sv;
        return 1;
      }

      CVPixelBufferLockBaseAddress(pixelBuffer, 0);
      zero_planes(pixelBuffer);
      CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

      auto av_img = (av_img_t *)img;
      CMVideoFormatDescriptionRef formatDesc = NULL;
      CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &formatDesc);

      CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
      CMSampleBufferRef sampleBuffer = NULL;
      CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, YES, NULL, NULL, formatDesc, &timing, &sampleBuffer);

      if (formatDesc) CFRelease(formatDesc);

      if (sampleBuffer) {
        auto new_sample = std::make_shared<av_sample_buf_t>(sampleBuffer);
        auto new_pixel = std::make_shared<av_pixel_buf_t>(new_sample->buf);
        av_img->sample_buffer = new_sample;
        av_img->pixel_buffer = new_pixel;
        img->data = requires_cpu_copy(new_pixel->buf) ? new_pixel->data() : nullptr;
        CFRelease(sampleBuffer);
      }

      // Read the geometry before dropping our reference to the pixel buffer
      fill_img_geometry(img, pixelBuffer);

      CVPixelBufferRelease(pixelBuffer);
      return 0;
    }

    /**
     * @brief Update the AVFoundation capture resolution.
     *
     * Called by nv12_zero_device on the encoder thread, so the backend stores the value under its
     * own lock.
     */
    static void setResolution(void *display, int width, int height) {
      [static_cast<AVVideo *>(display) setFrameWidth:width frameHeight:height];
    }

    /**
     * @brief Update the AVFoundation capture pixel format.
     *
     * Called by nv12_zero_device on the encoder thread.
     */
    static void setPixelFormat(void *display, OSType pixelFormat) {
      static_cast<AVVideo *>(display).pixelFormat = pixelFormat;
    }
  };

  // ── ScreenCaptureKit capture backend (macOS 12.3+) ──────────────────

  /**
   * @brief Look up how much EDR headroom the screen being captured can reach.
   *
   * macOS reports HDR capability per screen rather than per display mode, and there is no public API
   * that puts a display into HDR mode, so this is the only query available for deciding whether a
   * captured picture carries HDR. A screen that cannot do HDR at all reports 1.0, measured in
   * section 10.1 of `docs/macos_hdr.md`.
   *
   * @param display_id The CoreGraphics display being captured.
   * @return The AppKit screen's maximum potential EDR headroom, or 1.0 when the display has no screen.
   */
  static double display_potential_edr(CGDirectDisplayID display_id) {
    for (NSScreen *screen in [NSScreen screens]) {
      const NSNumber *screen_number = screen.deviceDescription[@"NSScreenNumber"];
      if (screen_number.unsignedIntValue == display_id) {
        return screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
      }
    }

    BOOST_LOG(warning) << "Display "sv << display_id << " has no AppKit screen; assuming it cannot display HDR"sv;
    return 1.0;
  }

  /**
   * @brief Report whether the running system version exposes ScreenCaptureKit's HDR capture.
   *
   * Split out from `platform_supports_hdr_capture()` so that the `@available` block does not have to
   * wrap the CPU query.
   *
   * @return True on macOS 15 and newer.
   */
  static bool platform_supports_hdr_os() {
    if (@available(macOS 15.0, *)) {
      return true;
    }
    return false;
  }

  /**
   * @brief Report whether this machine can deliver an HDR ScreenCaptureKit capture.
   *
   * `SCStreamConfiguration.captureDynamicRange` appeared in macOS 15, and ScreenCaptureKit only offers
   * an HDR picture on Apple Silicon. Upstream PR 5817 checks the same two things, so a capture asked
   * for HDR on an Intel Mac or an older system silently stays SDR unless the platform is checked too.
   *
   * @return True when ScreenCaptureKit can be asked for an HDR picture.
   */
  static bool platform_supports_hdr_capture() {
    if (!platform_supports_hdr_os()) {
      return false;
    }

    // Apple reports this sysctl as set on Apple Silicon even when the process runs under Rosetta,
    // which is the case a plain __arm64__ test would get wrong.
    int arm64 {};
    size_t size = sizeof(arm64);
    if (sysctlbyname("hw.optional.arm64", &arm64, &size, nullptr, 0) != 0) {
      BOOST_LOG(warning) << "Could not read hw.optional.arm64; assuming this machine cannot capture HDR"sv;
      return false;
    }

    return arm64 != 0;
  }

  struct sc_display_t: public display_t {
    SCCapture *sc_capture {};  ///< ScreenCaptureKit capture object driving this display backend.
    CGDirectDisplayID display_id {};  ///< Output display being captured.

    /**
     * @brief True when the captured picture is an HDR one.
     *
     * Set once while the capture is configured, because the screen's capability and the configured
     * dynamic range are both settled there. See `is_hdr()`.
     */
    bool hdr_capture {};

    /**
     * @brief The captured screen's potential EDR headroom when the capture was configured.
     */
    double maximum_potential_edr {1.0};

    /**
     * @brief Report whether the captured picture carries HDR.
     *
     * macOS has no HDR display mode to query, so this is the decision taken when the capture was
     * configured: an HDR dynamic range was asked for, the machine can deliver one, the screen reports
     * EDR headroom above unity, and the client negotiated a 10 bit dynamic range. The last condition
     * is checked again by `colorspace_from_client_config()` before the stream is labelled HDR; it is
     * checked here because the captured pixels themselves would be wrong otherwise.
     *
     * @return True when captured frames are PQ-encoded Rec.2100 samples.
     */
    bool is_hdr() override {
      return hdr_capture;
    }

    /**
     * @brief Fill in the HDR10 metadata for a captured macOS screen.
     *
     * macOS publishes no mastering display or content light level metadata for a screen, measured in
     * section 10.2 of `docs/macos_hdr.md`, so the mastering block is written from the BT.2020
     * specification and the luminances come from `macos_hdr::mastering_defaults()`. Those luminances are
     * configuration options with an environment override on purpose: this host renders the picture with
     * its SDR white at 100 cd/m2, measured in section 10.3 of `docs/macos_hdr.md`, and the mastering
     * block is the only lever that can re-reference it without spending a GPU pass on tone mapping on the
     * zero-copy path. The default is derived from this screen's EDR headroom, so it needs no tuning on a
     * host whose display is not the one it was measured on.
     *
     * @param metadata The metadata to fill in, in the units `video.cpp` writes into the encoder.
     * @return True, because the synthesised values are always usable.
     */
    bool get_hdr_metadata(SS_HDR_METADATA &metadata) override {
      const auto defaults = macos_hdr::mastering_defaults(maximum_potential_edr, macos_hdr::mastering_config_t {
                                                                   .max_luminance_nits = config::video.vt.hdr_max_luminance_macos,
                                                                   .min_luminance_nits = config::video.vt.hdr_min_luminance_macos,
                                                                   .max_cll_nits = config::video.vt.hdr_max_cll_macos,
                                                                   .max_fall_nits = config::video.vt.hdr_max_fall_macos,
                                                                 });

      // Chromaticities travel as integers normalised to 50000, the peak luminance in nits and the
      // black luminance in ten-thousandths of a nit, which is what `video.cpp` turns back into the
      // rational values the encoder expects.
      macos_hdr::scale_chromaticity(macos_hdr::kBt2020RedX, macos_hdr::kBt2020RedY, metadata.displayPrimaries[0].x, metadata.displayPrimaries[0].y);
      macos_hdr::scale_chromaticity(macos_hdr::kBt2020GreenX, macos_hdr::kBt2020GreenY, metadata.displayPrimaries[1].x, metadata.displayPrimaries[1].y);
      macos_hdr::scale_chromaticity(macos_hdr::kBt2020BlueX, macos_hdr::kBt2020BlueY, metadata.displayPrimaries[2].x, metadata.displayPrimaries[2].y);
      macos_hdr::scale_chromaticity(macos_hdr::kWhitePointX, macos_hdr::kWhitePointY, metadata.whitePoint.x, metadata.whitePoint.y);

      metadata.maxDisplayLuminance = (std::uint16_t) std::llround(defaults.max_luminance_nits);
      metadata.minDisplayLuminance = (std::uint16_t) std::llround(defaults.min_luminance_nits * 10000.0);
      metadata.maxContentLightLevel = defaults.max_cll_nits;
      metadata.maxFrameAverageLightLevel = defaults.max_fall_nits;

      BOOST_LOG(info) << "Synthesised HDR10 metadata for a macOS screen: peak "sv << defaults.max_luminance_nits << " nits, black "sv << defaults.min_luminance_nits << " nits, maxCLL "sv << defaults.max_cll_nits << " nits, maxFALL "sv << defaults.max_fall_nits << " nits"sv;
      return true;
    }

    /**
     * @brief Spacing between reports of skipped idle ScreenCaptureKit deliveries.
     */
    static constexpr std::chrono::seconds idle_report_interval {20};

    ~sc_display_t() override {
      [sc_capture stopCapture];
      [sc_capture release];
    }

    capture_e capture(const push_captured_image_cb_t &push_captured_image_cb, const pull_free_image_cb_t &pull_free_image_cb, bool *cursor) override {
      streamed_display = display_id;
      sc_capture.showsCursor = *cursor;
      sc_capture.dropStaleFrames = config::video.drop_stale_frames_macos;

      // ScreenCaptureKit delivers frames on its sample handler queue while the polling loop below
      // runs on the capture thread. Both paths touch the image pool owned by
      // video::captureThread(), so every callback goes through the guard to keep that pool single
      // threaded. The guard is owned by an object retained by the capture block, so a frame that
      // arrives after this function returns cannot call into destroyed callbacks.
      auto guard = [[SunshineCaptureCallbackGuard alloc] initWithPushCallback:push_captured_image_cb pullCallback:pull_free_image_cb];
      auto guard_release = util::fail_guard([&guard]() {
        [guard detach];
        [guard release];
      });

      // While the screen is locked a lock_source_t feeds the stream and ScreenCaptureKit frames are
      // dropped. Shared ownership because the capture block can outlive this function.
      auto lock_active = std::make_shared<std::atomic<bool>>(false);
      // Declared after the guard so it is destroyed first: no lock frame can reach a released guard.
      std::unique_ptr<lock_source_t> lock_source;
      auto lock_source_stop = util::fail_guard([&lock_source]() {
        lock_source.reset();
      });

      // A session that ends while the display is still being looked for makes the guarded pull fail.
      sc_capture.shouldAbortStart = ^BOOL {
        std::shared_ptr<img_t> probe_img;
        return ![guard pullImage:&probe_img];
      };
      auto signal = [sc_capture captureVideo:^(CMSampleBufferRef sampleBuffer) {
        if (lock_active->load(std::memory_order_relaxed)) {
          return true;  // the lock screen source owns the stream
        }
        std::shared_ptr<img_t> img_out;
        if (![guard pullImage:&img_out]) {
          return false;
        }
        if (!process_frame(sampleBuffer, img_out.get())) {
          return true;  // skip this frame but continue capturing
        }
        if (![guard pushImage:&img_out captured:YES]) {
          return false;
        }
        return true;
      } audioCallback:nil];
      sc_capture.shouldAbortStart = nil;  // releases the guard it captured

      if (!signal && lock_capture_screen_locked()) {
        // A session started on a locked Mac: stream the lock screen until it is unlocked, then
        // reinit so ScreenCaptureKit is started again on the unlocked desktop.
        BOOST_LOG(warning) << "SCCapture could not start while the screen is locked, streaming the lock screen until it is unlocked"sv;
        [sc_capture stopCapture];  // a start that completes late must not push frames alongside the lock source
        lock_source = std::make_unique<lock_source_t>(guard, sc_capture.frameWidth, sc_capture.frameHeight, sc_capture.pixelFormat, hdr_capture);
        lock_source->start(display_id, (std::uint32_t) std::clamp(sc_capture.frameRate, 1, (int) LUMEN_LOCK_MAX_FPS));
        while (lock_capture_screen_locked()) {
          std::this_thread::sleep_for(200ms);
          std::shared_ptr<img_t> probe_img;
          if (![guard pullImage:&probe_img]) {
            return capture_e::ok;  // session ending
          }
          lock_source->poll();
        }
        return capture_e::reinit;
      }
      if (!signal) {
        BOOST_LOG(error) << "SCCapture failed to start video capture"sv;
        return capture_e::error;
      }
      // stopCapture releases the capture's own reference while this loop may still wait on it.
      dispatch_retain(signal);
      auto signal_release = util::fail_guard([signal]() {
        dispatch_release(signal);
      });

      // Poll with timeout instead of waiting forever, so the capture thread
      // can respond to session shutdown or cursor toggle without reconnecting.
      bool session_ending = false;
      std::uint64_t reported_idle_skips {};
      std::uint64_t reported_stale_drops {};
      auto next_idle_report = std::chrono::steady_clock::now() + idle_report_interval;

      while (dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) != 0) {
        // If cursor toggle occurred, stop capture cleanly so video loop reinitializes with new setting
        if (sc_capture.showsCursor != *cursor) {
          [sc_capture stopCapture];
          return capture_e::reinit;
        }

        if (const bool locked = lock_capture_screen_locked(); locked != (lock_source != nullptr)) {
          if (locked) {
            BOOST_LOG(warning) << "macOS screen is locked: ScreenCaptureKit cannot capture the lock screen, streaming it from a lock screen capture instead"sv;
            lock_source = std::make_unique<lock_source_t>(guard, sc_capture.frameWidth, sc_capture.frameHeight, sc_capture.pixelFormat, hdr_capture);
            lock_active->store(true);
            lock_source->start(display_id, (std::uint32_t) std::clamp(sc_capture.frameRate, 1, (int) LUMEN_LOCK_MAX_FPS));
          } else {
            BOOST_LOG(info) << "macOS screen unlocked: back to ScreenCaptureKit"sv;
            lock_source.reset();
            lock_active->store(false);
          }
        }
        if (lock_source) {
          lock_source->poll();
        }

        // Report how many status deliveries were skipped, so the effect of not re-delivering the
        // cached frame is visible in the log instead of inferred from the client's frame rate.
        if (auto now = std::chrono::steady_clock::now(); now >= next_idle_report) {
          next_idle_report = now + idle_report_interval;
          const auto skipped = (std::uint64_t) [sc_capture idleSampleBuffersSkipped];
          if (skipped != reported_idle_skips) {
            BOOST_LOG(debug) << "Video: skipped "sv << (skipped - reported_idle_skips) << " idle sample buffers, "sv << skipped << " total"sv;
            reported_idle_skips = skipped;
          }
          const auto stale = (std::uint64_t) [sc_capture staleSampleBuffersDropped];
          if (stale != reported_stale_drops) {
            BOOST_LOG(info) << "Video: dropped "sv << (stale - reported_stale_drops) << " stale frames (older than two frame intervals), "sv << stale << " total"sv;
            reported_stale_drops = stale;
          }
        }

        // Check if the session is ending - a detached guard or a stopped capture context makes
        // the guarded pull return NO. This is needed because SCCapture may not deliver frames on
        // an idle display, so the video callback never gets a chance to detect shutdown.
        std::shared_ptr<img_t> probe_img;
        if (![guard pullImage:&probe_img]) {
          [sc_capture stopCapture];
          session_ending = true;
          break;
        }
      }

      // Always stop the stream before returning so that no new frame callback can be scheduled
      // once the capture thread's callbacks go out of scope. stopCapture is idempotent.
      [sc_capture stopCapture];
      if (sc_capture.streamFailed && !session_ending) {
        // Reinitialize instead of ending every session: the display was likely recreated or removed.
        BOOST_LOG(warning) << "ScreenCaptureKit stopped the stream, reinitializing the capture"sv;
        return capture_e::reinit;
      }
      return capture_e::ok;
    }

    std::shared_ptr<img_t> alloc_img() override {
      return std::make_shared<av_img_t>();
    }

    std::unique_ptr<avcodec_encode_device_t> make_avcodec_encode_device(pix_fmt_e pix_fmt) override {
      if (pix_fmt == pix_fmt_e::yuv420p) {
        sc_capture.pixelFormat = kCVPixelFormatType_32BGRA;
        return std::make_unique<avcodec_encode_device_t>();
      } else if (pix_fmt == pix_fmt_e::nv12 || pix_fmt == pix_fmt_e::p010) {
        auto device = std::make_unique<nv12_zero_device>();
        device->init(static_cast<void *>(sc_capture), pix_fmt, setResolution, setPixelFormat);
        return device;
      } else {
        BOOST_LOG(error) << "Unsupported Pixel Format."sv;
        return nullptr;
      }
    }

    int dummy_img(img_t *img) override {
      if (!platf::is_screen_capture_allowed()) {
        return 1;
      }

      // Create a synthetic dummy frame instead of starting a separate capture.
      // Starting and stopping a capture just for dummy_img causes SCK to
      // not deliver frames to the subsequent main capture stream.
      int w = sc_capture.frameWidth;
      int h = sc_capture.frameHeight;

      // Match the pixel format the capture backend is configured for: a dummy frame in a fixed
      // format would be handed to a zero copy encoder that expects NV12/P010.
      CVPixelBufferRef pixelBuffer = create_pixel_buffer(w, h, sc_capture.pixelFormat);
      if (!pixelBuffer) {
        BOOST_LOG(error) << "SCCapture dummy_img: failed to create pixel buffer"sv;
        return 1;
      }

      // Fill with black
      CVPixelBufferLockBaseAddress(pixelBuffer, 0);
      zero_planes(pixelBuffer);
      CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

      auto av_img = (av_img_t *)img;
      CMSampleBufferRef sampleBuffer = wrap_sample_buffer(pixelBuffer);
      if (sampleBuffer) {
        auto new_sample = std::make_shared<av_sample_buf_t>(sampleBuffer);
        auto new_pixel = std::make_shared<av_pixel_buf_t>(new_sample->buf);
        av_img->sample_buffer = new_sample;
        av_img->pixel_buffer = new_pixel;
        img->data = requires_cpu_copy(new_pixel->buf) ? new_pixel->data() : nullptr;
        CFRelease(sampleBuffer);
      }

      // Read the geometry before dropping our reference to the pixel buffer
      fill_img_geometry(img, pixelBuffer);

      CVPixelBufferRelease(pixelBuffer);
      return 0;
    }

    /**
     * @brief Update the ScreenCaptureKit capture resolution.
     *
     * Called by nv12_zero_device on the encoder thread, so the backend stores the value under its
     * own lock.
     */
    static void setResolution(void *display, int width, int height) {
      [static_cast<SCCapture *>(display) setFrameWidth:width frameHeight:height];
    }

    /**
     * @brief Update the ScreenCaptureKit capture pixel format.
     *
     * Called by nv12_zero_device on the encoder thread.
     */
    static void setPixelFormat(void *display, OSType pixelFormat) {
      static_cast<SCCapture *>(display).pixelFormat = pixelFormat;
    }
  };

  // ── Display factory ─────────────────────────────────────────────────

  static std::shared_ptr<display_t> make_display(platf::mem_type_e hwdevice_type, const std::string &display_name, const video::config_t &config) {
    if (hwdevice_type != platf::mem_type_e::system && hwdevice_type != platf::mem_type_e::videotoolbox) {
      BOOST_LOG(error) << "Could not initialize display with the given hw device type."sv;
      return nullptr;
    }

    CGDirectDisplayID selected_display_id;

    // Check if a virtual display is active — use it preferentially
    auto vd_id = platf::virtual_display_get_id();
    if (vd_id != 0) {
      BOOST_LOG(info) << "Using virtual display (id: "sv << vd_id << ") for capture"sv;
      selected_display_id = (CGDirectDisplayID) vd_id;
    } else {
      // Default to main display
      selected_display_id = CGMainDisplayID();

      // Print all displays available with it's name and id
      auto display_array = [AVVideo displayNames];
      BOOST_LOG(info) << "Detecting displays"sv;
      for (NSDictionary *item in display_array) {
        NSNumber *display_id = item[@"id"];
        NSString *name = item[@"displayName"];
        BOOST_LOG(info) << "Detected display: "sv << name.UTF8String << " (id: "sv << [NSString stringWithFormat:@"%@", display_id].UTF8String << ") connected: true"sv;
        if (!display_name.empty() && std::atoi(display_name.c_str()) == [display_id unsignedIntValue]) {
          selected_display_id = [display_id unsignedIntValue];
        }
      }
    }
    BOOST_LOG(info) << "Configuring selected display ("sv << selected_display_id << ") to stream"sv;

    // ScreenCaptureKit capture backend — handles virtual display reconnection
    // reliably. AVFoundation's AVCaptureScreenInput stops delivering frames
    // when a virtual display is destroyed and recreated between sessions.
    if (@available(macOS 12.3, *)) {
      if ([SCCapture isAvailable]) {
        auto disp = std::make_shared<sc_display_t>();
        disp->display_id = selected_display_id;
        disp->sc_capture = [[SCCapture alloc] initWithDisplay:selected_display_id frameRate:config.framerate captureAudio:NO];

        if (!disp->sc_capture) {
          BOOST_LOG(error) << "SCCapture setup failed, trying AVFoundation..."sv;
        } else {
          // macOS never switches a display into HDR mode, so the dynamic range has to be requested
          // from ScreenCaptureKit for every stream. The screen's capability and the machine's are
          // settled here, once, because the capture cannot change underneath a running encoder and
          // `is_hdr()` is what the encoder's colorspace decision reads.
          const auto requested_range = macos_hdr::dynamic_range_from_view(config::video.vt.capture_dynamic_range_macos);
          disp->maximum_potential_edr = display_potential_edr(selected_display_id);
          const bool platform_supports_hdr = platform_supports_hdr_capture();
          disp->hdr_capture = macos_hdr::hdr_capture_enabled(macos_hdr::hdr_capture_request_t {
            .range = requested_range,
            .maximum_potential_edr = disp->maximum_potential_edr,
            .platform_supports_hdr = platform_supports_hdr,
            .session_requests_10bit = config.dynamicRange > 0,
          });

          if (disp->hdr_capture) {
            // Raw SCCaptureDynamicRange values: 1 is the picture tuned to the host panel, 2 is the
            // canonical Rec.2100 one a remote client wants. The color space is not optional next to
            // the dynamic range, see sc_capture.h.
            disp->sc_capture.captureDynamicRange = requested_range == macos_hdr::capture_dynamic_range_e::hdr_canonical ? 2 : 1;
            disp->sc_capture.hdrColorSpaceName = (NSString *) kCGColorSpaceITUR_2100_PQ;

            BOOST_LOG(info) << "Capturing "sv << macos_hdr::to_string(requested_range) << " HDR from display "sv << selected_display_id << ", screen headroom "sv << disp->maximum_potential_edr << "x"sv;
          } else if (requested_range != macos_hdr::capture_dynamic_range_e::sdr) {
            BOOST_LOG(warning) << "capture_dynamic_range_macos = "sv << macos_hdr::to_string(requested_range) << " but capturing SDR: screen headroom "sv << disp->maximum_potential_edr << "x, this machine can capture HDR: "sv << (platform_supports_hdr ? "yes"sv : "no"sv) << ", the client negotiated 10 bit: "sv << (config.dynamicRange > 0 ? "yes"sv : "no"sv);
          }

          if (hwdevice_type == platf::mem_type_e::videotoolbox) {
            // The encode thread asks for the same format, but after a reinit it does so once the stream has
            // already started in BGRA, which costs a CPU map and a conversion per frame until the session ends.
            disp->sc_capture.pixelFormat = config.dynamicRange > 0 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            // ScreenCaptureKit, not the encoder, converts to YCbCr then, so it needs the matrix the stream declares.
            const auto colorspace = video::colorspace_from_client_config(config, disp->hdr_capture).colorspace;
            disp->sc_capture.rec601Matrix = colorspace == video::colorspace_e::rec601;
          }

          disp->width = disp->sc_capture.frameWidth;
          disp->height = disp->sc_capture.frameHeight;
          disp->env_width = disp->width;
          disp->env_height = disp->height;
          return disp;
        }
      }
    }

    // Fallback: AVFoundation capture backend
    auto disp = std::make_shared<av_display_t>();
    disp->display_id = selected_display_id;
    disp->av_capture = [[AVVideo alloc] initWithDisplay:selected_display_id frameRate:config.framerate];

    if (!disp->av_capture) {
      BOOST_LOG(error) << "Video setup failed."sv;
      return nullptr;
    }

    disp->width = disp->av_capture.frameWidth;
    disp->height = disp->av_capture.frameHeight;
    disp->env_width = disp->width;
    disp->env_height = disp->height;

    return disp;
  }

  std::shared_ptr<display_t> display(platf::mem_type_e hwdevice_type, const std::string &display_name, const video::config_t &config) {
    // Called on long-lived threads (nvhttp's encoder probe, the capture thread) that have no
    // autorelease pool, so the temporary objects would otherwise pile up until the thread exits.
    @autoreleasepool {
      return make_display(hwdevice_type, display_name, config);
    }
  }

  std::vector<std::string> display_names(mem_type_e hwdevice_type) {
    __block std::vector<std::string> display_names;

    @autoreleasepool {
      auto display_array = [AVVideo displayNames];

      display_names.reserve([display_array count]);
      [display_array enumerateObjectsUsingBlock:^(NSDictionary *_Nonnull obj, NSUInteger idx, BOOL *_Nonnull stop) {
        NSString *name = obj[@"name"];
        display_names.emplace_back(name.UTF8String);
      }];
    }

    return display_names;
  }

  /**
   * @brief Returns if GPUs/drivers have changed since the last call to this function.
   * @return `true` if a change has occurred or if it is unknown whether a change occurred.
   */
  bool needs_encoder_reenumeration() {
    // We don't track GPU state, so we will always reenumerate. Fortunately, it is fast on macOS.
    return true;
  }
}  // namespace platf

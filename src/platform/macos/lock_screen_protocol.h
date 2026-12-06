/**
 * @file src/platform/macos/lock_screen_protocol.h
 * @brief Wire format between Lumen and the root lock-screen helper (lumen_lock_helper).
 * @details ScreenCaptureKit returns nothing while the macOS session is locked. The helper, started by
 * a LaunchDaemon, captures the lock screen with CGDisplayStream inside the console user's GUI session
 * and streams raw frames to Lumen over a Unix socket. Plain C so both sides share it.
 *
 * Flow: Lumen connects to LUMEN_LOCK_SOCKET_PATH, sends one lock_request_t, then reads
 * lock_frame_header_t + payload repeatedly until either side closes the socket.
 * All integers are host byte order (both ends run on the same Mac).
 */
#pragma once

#include <stdint.h>

#define LUMEN_LOCK_SOCKET_PATH "/var/run/cc.saxcave.lumax.lockscreen.sock"  ///< Created by the daemon, root-owned.
#define LUMEN_LOCK_MAGIC 0x4C4B5343u  ///< "LKSC"
#define LUMEN_LOCK_VERSION 1u
#define LUMEN_LOCK_MAX_DIMENSION 8192u  ///< Larger requests and frames are rejected.
#define LUMEN_LOCK_MAX_FPS 30u  ///< The lock screen barely changes; higher requests are clamped.

/**
 * @brief Sent once by Lumen right after connecting.
 */
typedef struct {
  uint32_t magic;  ///< LUMEN_LOCK_MAGIC.
  uint32_t version;  ///< LUMEN_LOCK_VERSION.
  uint32_t display_id;  ///< CGDirectDisplayID to capture (the display Lumen streams).
  uint32_t width;  ///< Output width in pixels (the encoder size).
  uint32_t height;  ///< Output height in pixels.
  uint32_t pixel_format;  ///< kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, ...FullRange or kCVPixelFormatType_32BGRA.
  uint32_t fps;  ///< Wanted frame rate, clamped to [1, LUMEN_LOCK_MAX_FPS].
} lock_request_t;

/**
 * @brief Precedes every frame. Planes follow tightly packed (bytes_per_row as given, no padding between planes).
 */
typedef struct {
  uint32_t magic;  ///< LUMEN_LOCK_MAGIC.
  uint32_t width;  ///< Equals the requested width.
  uint32_t height;  ///< Equals the requested height.
  uint32_t pixel_format;  ///< Equals the requested pixel format.
  uint32_t plane_count;  ///< 0 for BGRA (one packed plane), 2 for the 4:2:0 bi-planar formats.
  uint32_t bytes_per_row[2];  ///< Row stride of plane 0 and plane 1 (plane 1 unused for BGRA).
  uint32_t plane_height[2];  ///< Rows of plane 0 and plane 1 (height and height / 2 for 4:2:0).
  uint32_t payload_size;  ///< Sum of bytes_per_row[i] * plane_height[i]; must match exactly.
  uint64_t host_time_ns;  ///< Capture time from mach_absolute_time, in nanoseconds.
} lock_frame_header_t;

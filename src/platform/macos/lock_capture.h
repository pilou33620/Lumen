/**
 * @file src/platform/macos/lock_capture.h
 * @brief CGDisplayStream capture used for the macOS lock screen, shared by Lumen and lumen_lock_helper.
 * @details CGDisplayStream is deprecated, so its functions are resolved at runtime with dlsym: the
 * build does not depend on the SDK still declaring them, and a macOS that removed them just makes
 * lock_capture_start() return NULL.
 */
#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <IOSurface/IOSurfaceRef.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct lock_capture_s lock_capture_t;  ///< Opaque capture handle.

/**
 * @brief Called on a private serial queue for every new frame.
 * @param surface Frame (pixel format and size as requested). Valid only during the call: retain or
 * copy it (IOSurfaceLock + memcpy) before returning.
 * @param host_time_ns Capture time, mach_absolute_time converted to nanoseconds.
 * @param context The context passed to lock_capture_start().
 */
typedef void (*lock_capture_frame_cb)(IOSurfaceRef surface, uint64_t host_time_ns, void *context);

/**
 * @brief Start capturing a display, scaled to width x height, at most fps frames per second.
 * @return Handle, or NULL if CGDisplayStream is missing or refuses to start (permission, bad display).
 */
lock_capture_t *lock_capture_start(CGDirectDisplayID display, uint32_t width, uint32_t height, uint32_t pixel_format, uint32_t fps, lock_capture_frame_cb callback, void *context);

/**
 * @brief Stop and free. Returns only after the last callback has finished. NULL is ignored.
 */
void lock_capture_stop(lock_capture_t *capture);

/**
 * @brief Whether a frame looks fully black (mean luma, or mean of B/G/R, below a small threshold
 * on a sparse sample grid). Used to detect a macOS that blanks the lock screen for this capturer.
 */
bool lock_capture_surface_is_black(IOSurfaceRef surface);

/**
 * @brief Whether the console session currently shows the lock screen (CGSSessionScreenIsLocked).
 */
bool lock_capture_screen_locked(void);

#ifdef __cplusplus
}
#endif

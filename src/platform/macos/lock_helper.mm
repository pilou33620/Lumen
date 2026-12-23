/**
 * @file src/platform/macos/lock_helper.mm
 * @brief lumen_lock_helper: captures the macOS lock screen for Lumen (see lock_screen_protocol.h).
 * @details `--daemon` runs as root under launchd. It listens on LUMEN_LOCK_SOCKET_PATH, accepts only
 * the console user's Lumen binary, and starts `--capture` in that user's GUI session through
 * `launchctl asuser`, handing over the client socket as fd 3. `--capture` streams CGDisplayStream
 * frames to fd 3. Capture only: this helper never injects input.
 */
#include "src/platform/macos/lock_capture.h"
#include "src/platform/macos/lock_screen_protocol.h"

#include <atomic>
#include <cerrno>
#include <cinttypes>
#include <climits>
#include <csignal>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <chrono>
#include <cstring>
#include <ctime>
#include <vector>

#include <CoreVideo/CVPixelBuffer.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <poll.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <mach/kern_return.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace {
  constexpr int client_fd = 3;  ///< Where the capture process finds the Lumen socket.

  void log_line(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

  void log_line(const char *fmt, ...) {
    char line[1024];
    const time_t now = time(nullptr);
    struct tm local;
    localtime_r(&now, &local);
    size_t n = strftime(line, sizeof(line), "%Y-%m-%d %H:%M:%S ", &local);
    n += snprintf(line + n, sizeof(line) - n, "[%d] ", getpid());
    va_list args;
    va_start(args, fmt);
    vsnprintf(line + n, sizeof(line) - n, fmt, args);
    va_end(args);
    fprintf(stderr, "%s\n", line);
  }

  bool is_420(uint32_t format) {
    return format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
  }

  /**
   * @return Why the capture parameters are invalid, or nullptr when they are fine.
   */
  const char *check_request(uint32_t display, uint32_t width, uint32_t height, uint32_t format) {
    if (display == 0) {
      return "display_id is 0";
    }
    if (width == 0 || height == 0 || width > LUMEN_LOCK_MAX_DIMENSION || height > LUMEN_LOCK_MAX_DIMENSION) {
      return "size out of range";
    }
    if (!is_420(format) && format != kCVPixelFormatType_32BGRA) {
      return "unsupported pixel format";
    }
    if (is_420(format) && (width % 2 || height % 2)) {
      return "odd size for a 4:2:0 format";
    }
    return nullptr;
  }

  uint32_t clamp_fps(uint32_t fps) {
    return fps < 1 ? 1 : fps > LUMEN_LOCK_MAX_FPS ? LUMEN_LOCK_MAX_FPS : fps;
  }

  bool parse_u32(const char *text, uint32_t &out) {
    if (*text < '0' || *text > '9') {
      return false;
    }
    char *end = nullptr;
    errno = 0;
    const unsigned long value = strtoul(text, &end, 10);
    if (errno || *end || value > UINT32_MAX) {
      return false;
    }
    out = (uint32_t) value;
    return true;
  }

  /**
   * @brief Read the request within 2 s in total, so a client trickling bytes cannot hold the daemon.
   */
  bool read_request(int fd, lock_request_t &request) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds {2};
    auto p = (uint8_t *) &request;
    size_t size = sizeof(request);
    while (size) {
      const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - std::chrono::steady_clock::now()).count();
      pollfd pfd {fd, POLLIN, 0};
      if (left <= 0 || poll(&pfd, 1, (int) left) <= 0) {
        return false;
      }
      const ssize_t n = read(fd, p, size);
      if (n < 0 && errno == EINTR) {
        continue;
      }
      if (n <= 0) {
        return false;
      }
      p += n;
      size -= (size_t) n;
    }
    return true;
  }

  bool write_all(int fd, const void *buffer, size_t size) {
    auto p = (const uint8_t *) buffer;
    while (size) {
      const ssize_t n = write(fd, p, size);
      if (n < 0 && errno == EINTR) {
        continue;
      }
      if (n < 0) {
        return false;
      }
      p += n;
      size -= (size_t) n;
    }
    return true;
  }

  // ---- --daemon ----

  char helper_path[PATH_MAX];  ///< Real path of this executable.
  pid_t capture_pid = 0;  ///< Current capture process (launchctl), 0 if none.

  void on_sigchld(int) {
    // Only there to interrupt accept(), so children are reaped and logged promptly.
  }

  void reap_children() {
    int status;
    pid_t pid;
    while ((pid = waitpid(-1, &status, WNOHANG)) > 0) {
      if (WIFEXITED(status)) {
        log_line("capture process %d exited with code %d", pid, WEXITSTATUS(status));
      } else {
        log_line("capture process %d killed by signal %d", pid, WTERMSIG(status));
      }
      if (pid == capture_pid) {
        capture_pid = 0;
      }
    }
  }

  /**
   * @return Console user's uid, or 0 at the login window or with no console user.
   */
  uid_t console_uid() {
    uid_t uid = 0;
    const CFStringRef name = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
    if (!name) {
      return 0;
    }
    const bool login_window = CFStringCompare(name, CFSTR("loginwindow"), 0) == kCFCompareEqualTo;
    CFRelease(name);
    return login_window ? 0 : uid;
  }

  /**
   * @brief Accept only the console user's Lumen binary, installed beside this helper.
   */
  bool peer_allowed(int fd, uid_t &uid) {
    uid_t peer_uid;
    gid_t peer_gid;
    if (getpeereid(fd, &peer_uid, &peer_gid) != 0) {
      log_line("connection refused: getpeereid failed: %s", strerror(errno));
      return false;
    }
    uid = console_uid();
    if (uid == 0 || peer_uid != uid) {
      log_line("connection refused: peer uid %u is not the console user (uid %u)", peer_uid, uid);
      return false;
    }

    pid_t pid = 0;
    socklen_t len = sizeof(pid);
    char raw[PROC_PIDPATHINFO_MAXSIZE];
    char peer[PATH_MAX];
    // The audit token pins the process image that connected: a peer that connects, forks, then execs
    // Lumax keeps the same pid, but its token no longer matches, so proc_pidpath_audittoken fails.
    audit_token_t token {};
    socklen_t token_len = sizeof(token);
    static_cast<void>(getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len));  // for the log only
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &token_len) != 0 || proc_pidpath_audittoken(&token, raw, sizeof(raw)) <= 0 ||
        !realpath(raw, peer)) {
      log_line("connection refused: cannot resolve the binary of peer pid %d", pid);
      return false;
    }

    char expected[PATH_MAX];
    if (!realpath(LUMEN_PEER_PATH, expected)) {
      log_line("connection refused: %s not found", LUMEN_PEER_PATH);
      return false;
    }
    if (strcmp(peer, expected) != 0) {
      log_line("connection refused: peer pid %d runs %s, not %s", pid, peer, expected);
      return false;
    }
    return true;
  }

  void start_capture(int fd, uid_t uid, const lock_request_t &request, uint32_t fps) {
    if (capture_pid > 0) {
      log_line("new client, stopping capture process %d", capture_pid);
      kill(capture_pid, SIGTERM);
    }

    char uid_arg[16], display[16], width[16], height[16], format[16], fps_arg[16];
    snprintf(uid_arg, sizeof(uid_arg), "%u", uid);
    snprintf(display, sizeof(display), "%u", request.display_id);
    snprintf(width, sizeof(width), "%u", request.width);
    snprintf(height, sizeof(height), "%u", request.height);
    snprintf(format, sizeof(format), "%u", request.pixel_format);
    snprintf(fps_arg, sizeof(fps_arg), "%u", fps);
    const char *argv[] = {"/bin/launchctl", "asuser", uid_arg, helper_path, "--capture", display, width, height, format, fps_arg, nullptr};

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fd, client_fd);
    if (fd != client_fd) {
      posix_spawn_file_actions_addclose(&actions, fd);
    }
    pid_t pid;
    const int err = posix_spawn(&pid, argv[0], &actions, nullptr, (char *const *) argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (err) {
      log_line("posix_spawn of launchctl failed: %s", strerror(err));
      return;
    }
    capture_pid = pid;
    log_line("capture process %d started for uid %u: display %u, %ux%u, format 0x%08x, %u fps", pid, uid, request.display_id, request.width, request.height, request.pixel_format, fps);
  }

  void handle_client(int fd) {
    uid_t uid;
    if (!peer_allowed(fd, uid)) {
      return;
    }

    lock_request_t request;
    if (!read_request(fd, request)) {
      log_line("connection dropped: no complete request within 2 s");
      return;
    }

    const char *reason = request.magic != LUMEN_LOCK_MAGIC     ? "bad magic" :
                         request.version != LUMEN_LOCK_VERSION ? "unsupported version" :
                                                                 check_request(request.display_id, request.width, request.height, request.pixel_format);
    if (reason) {
      log_line("request refused: %s", reason);
      return;
    }
    start_capture(fd, uid, request, clamp_fps(request.fps));
  }

  int run_daemon() {
    signal(SIGPIPE, SIG_IGN);
    struct sigaction action {};
    action.sa_handler = on_sigchld;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_NOCLDSTOP;  // no SA_RESTART: SIGCHLD must interrupt accept()
    sigaction(SIGCHLD, &action, nullptr);

    char raw[PATH_MAX];
    uint32_t raw_size = sizeof(raw);
    if (_NSGetExecutablePath(raw, &raw_size) != 0 || !realpath(raw, helper_path)) {
      log_line("cannot resolve the helper's own path");
      return 1;
    }

    sockaddr_un addr {};
    addr.sun_family = AF_UNIX;
    strlcpy(addr.sun_path, LUMEN_LOCK_SOCKET_PATH, sizeof(addr.sun_path));
    unlink(LUMEN_LOCK_SOCKET_PATH);
    const int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    // Anyone may connect: access is checked per client in peer_allowed().
    if (listener < 0 || fcntl(listener, F_SETFD, FD_CLOEXEC) != 0 || bind(listener, (const sockaddr *) &addr, sizeof(addr)) != 0 ||
        chmod(LUMEN_LOCK_SOCKET_PATH, 0666) != 0 || listen(listener, 4) != 0) {
      log_line("cannot listen on %s: %s", LUMEN_LOCK_SOCKET_PATH, strerror(errno));
      return 1;
    }
    log_line("listening on %s, accepting %s", LUMEN_LOCK_SOCKET_PATH, LUMEN_PEER_PATH);

    for (;;) {
      reap_children();
      const int fd = accept(listener, nullptr, nullptr);
      if (fd < 0) {
        if (errno != EINTR) {
          log_line("accept failed: %s", strerror(errno));
          sleep(1);
        }
        continue;
      }
      handle_client(fd);
      close(fd);
    }
  }

  // ---- --capture ----

  struct capture_state_t {
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t format = 0;
    std::vector<uint8_t> buffer;  ///< Header + tightly packed planes, reused across frames.
    uint64_t frame_index = 0;
    bool warned = false;
    std::atomic<bool> failed {false};
    std::atomic<uint64_t> sent {0};
    std::atomic<uint64_t> sampled {0};
    std::atomic<uint64_t> black {0};
    dispatch_semaphore_t done = nullptr;
  } state;

  // Runs on lock_capture's serial queue, so buffer, frame_index and warned need no lock.
  void on_frame(IOSurfaceRef surface, uint64_t host_time_ns, void *) {
    if (state.failed || IOSurfaceLock(surface, kIOSurfaceLockReadOnly, nullptr) != KERN_SUCCESS) {
      return;
    }

    const bool planar = is_420(state.format);
    const uint32_t planes = planar ? 2 : 1;
    lock_frame_header_t header {};
    header.magic = LUMEN_LOCK_MAGIC;
    header.width = state.width;
    header.height = state.height;
    header.pixel_format = state.format;
    header.plane_count = planar ? 2 : 0;
    header.bytes_per_row[0] = planar ? state.width : state.width * 4;
    header.plane_height[0] = state.height;
    if (planar) {
      header.bytes_per_row[1] = state.width;  // interleaved CbCr at half horizontal resolution
      header.plane_height[1] = state.height / 2;
    }
    header.payload_size = header.bytes_per_row[0] * header.plane_height[0] + header.bytes_per_row[1] * header.plane_height[1];
    header.host_time_ns = host_time_ns;

    bool ok = IOSurfaceGetWidth(surface) == state.width && IOSurfaceGetHeight(surface) == state.height &&
              IOSurfaceGetPixelFormat(surface) == state.format && (!planar || IOSurfaceGetPlaneCount(surface) == 2);
    if (ok) {
      state.buffer.resize(sizeof(header) + header.payload_size);
      memcpy(state.buffer.data(), &header, sizeof(header));
      uint8_t *dst = state.buffer.data() + sizeof(header);
      for (uint32_t plane = 0; ok && plane < planes; ++plane) {
        const auto src = (const uint8_t *) (planar ? IOSurfaceGetBaseAddressOfPlane(surface, plane) : IOSurfaceGetBaseAddress(surface));
        const size_t stride = planar ? IOSurfaceGetBytesPerRowOfPlane(surface, plane) : IOSurfaceGetBytesPerRow(surface);
        ok = src && stride >= header.bytes_per_row[plane];
        for (uint32_t row = 0; ok && row < header.plane_height[plane]; ++row) {
          memcpy(dst, src + row * stride, header.bytes_per_row[plane]);
          dst += header.bytes_per_row[plane];
        }
      }
    }
    if (!ok && !state.warned) {
      state.warned = true;
      log_line("skipping frames: surface is %zux%zu format 0x%08x, expected %ux%u format 0x%08x", IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface), (unsigned) IOSurfaceGetPixelFormat(surface), state.width, state.height, state.format);
    }
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, nullptr);
    if (!ok) {
      return;
    }

    if (state.frame_index++ % 30 == 0) {
      state.sampled++;
      if (lock_capture_surface_is_black(surface)) {
        state.black++;
      }
    }

    if (!write_all(client_fd, state.buffer.data(), state.buffer.size())) {
      log_line("write to Lumen failed (%s), stopping", strerror(errno));
      state.failed = true;
      dispatch_semaphore_signal(state.done);
      return;
    }
    state.sent++;
  }

  int run_capture(int argc, char **argv) {
    uint32_t display, width, height, format, fps;
    if (argc != 7 || !parse_u32(argv[2], display) || !parse_u32(argv[3], width) || !parse_u32(argv[4], height) ||
        !parse_u32(argv[5], format) || !parse_u32(argv[6], fps)) {
      log_line("usage: lumen_lock_helper --capture <display> <width> <height> <pixel_format> <fps>");
      return 1;
    }
    if (const char *reason = check_request(display, width, height, format)) {
      log_line("invalid capture arguments: %s", reason);
      return 1;
    }
    fps = clamp_fps(fps);

    struct stat st;
    if (fstat(client_fd, &st) != 0 || !S_ISSOCK(st.st_mode)) {
      log_line("fd %d is not a socket: launchctl asuser did not pass the client fd", client_fd);
      return 2;
    }
    signal(SIGPIPE, SIG_IGN);
    // A Lumen that stops reading must not block the capture queue (and lock_capture_stop) forever.
    const timeval send_timeout {5, 0};
    setsockopt(client_fd, SOL_SOCKET, SO_SNDTIMEO, &send_timeout, sizeof(send_timeout));
    // The default 8 KB would block and wake both processes about 1500 times per 4K frame.
    const int send_buffer = 1 << 20;
    setsockopt(client_fd, SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof(send_buffer));

    // The daemon may only hand out the lock screen: never the unlocked desktop.
    if (!lock_capture_screen_locked()) {
      log_line("screen is not locked, refusing to capture");
      return 4;
    }

    state.width = width;
    state.height = height;
    state.format = format;
    state.done = dispatch_semaphore_create(0);
    log_line("capture starting: uid %u euid %u, display %u, %ux%u, format 0x%08x, %u fps, screen %s", getuid(), geteuid(), display, width, height, format, fps, lock_capture_screen_locked() ? "locked" : "unlocked");

    const dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    signal(SIGTERM, SIG_IGN);  // handled by the dispatch source below
    const dispatch_source_t sigterm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, queue);
    dispatch_source_set_event_handler(sigterm, ^{
      log_line("SIGTERM received, stopping");
      dispatch_semaphore_signal(state.done);
    });
    dispatch_resume(sigterm);

    lock_capture_t *capture = lock_capture_start(display, width, height, format, fps, on_frame, nullptr);
    if (!capture) {
      log_line("CGDisplayStream unavailable or refused: Screen Recording permission?");
      return 3;
    }

    // Every second: stop as soon as the session is unlocked. Every 10 s, the main diagnostic on the
    // Mac: are frames flowing, and are they black?
    __block int ticks = 0;
    const dispatch_source_t stats = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(stats, dispatch_time(DISPATCH_TIME_NOW, (int64_t) NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(stats, ^{
      if (!lock_capture_screen_locked()) {
        log_line("screen unlocked, stopping");
        dispatch_semaphore_signal(state.done);
        return;
      }
      if (++ticks % 10 != 0) {
        return;
      }
      const uint64_t sent = state.sent.exchange(0);
      const uint64_t black = state.black.exchange(0);
      const uint64_t sampled = state.sampled.exchange(0);
      log_line("last 10 s: %" PRIu64 " frames sent, %" PRIu64 " of %" PRIu64 " sampled frames black", sent, black, sampled);
    });
    dispatch_resume(stats);

    dispatch_semaphore_wait(state.done, DISPATCH_TIME_FOREVER);
    lock_capture_stop(capture);
    log_line("capture stopped");
    return state.failed ? 1 : 0;
  }
}  // namespace

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--daemon") == 0) {
    return run_daemon();
  }
  if (argc >= 2 && strcmp(argv[1], "--capture") == 0) {
    return run_capture(argc, argv);
  }
  fprintf(stderr, "usage: %s --daemon | --capture <display> <width> <height> <pixel_format> <fps>\n", argv[0]);
  return 1;
}

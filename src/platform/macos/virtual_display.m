/**
 * @file src/platform/macos/virtual_display.m
 * @brief CGVirtualDisplay-based virtual display management for macOS 14+.
 *
 * Spawns a helper subprocess (vd_helper) to create and hold the virtual display.
 * This avoids process-level state in Sunshine (TCC, frameworks, etc.) that prevents
 * CGVirtualDisplay from registering with WindowServer when created in-process.
 *
 * This file is compiled with ARC (-fobjc-arc). See macos.cmake.
 */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include "virtual_display.h"

extern char **environ;

// State protected by mutex
static pthread_mutex_t vd_mutex = PTHREAD_MUTEX_INITIALIZER;
static pid_t vd_helper_pid = 0;
static uint32_t vd_display_id = 0;
static int vd_width = 0;
static int vd_height = 0;
static int vd_fps = 0;
static bool vd_hidpi = false;
static bool vd_reused = false;

// Forget a vd_helper that exited on its own (e.g. macOS removed the display): kill(pid, 0) still
// succeeds on an unreaped zombie, so the stale display would be reused and capture a black screen.
// Caller holds vd_mutex.
static void reap_exited_helper(void) {
  if (vd_helper_pid > 0 && waitpid(vd_helper_pid, NULL, WNOHANG) != 0) {
    NSLog(@"[Sunshine] vd_helper (pid=%d, display=%u) exited on its own, forgetting it", vd_helper_pid, vd_display_id);
    vd_helper_pid = 0;
    vd_display_id = 0;
    vd_width = 0;
    vd_height = 0;
    vd_fps = 0;
    vd_hidpi = false;
  }
}

// Stop a vd_helper and always collect it: SIGTERM lets it remove its display cleanly, SIGKILL
// after 2 s bounds the wait if WindowServer is stuck, and the final waitpid leaves no zombie.
static void stop_helper(pid_t pid) {
  kill(pid, SIGTERM);
  for (int i = 0; i < 20; i++) {
    if (waitpid(pid, NULL, WNOHANG) != 0) return;
    usleep(100000); // 100ms
  }
  NSLog(@"[Sunshine] vd_helper (pid=%d) did not exit after SIGTERM, killing it", pid);
  kill(pid, SIGKILL);
  waitpid(pid, NULL, 0);
}

// Get the path to the vd_helper binary (same directory as sunshine)
static NSString *helperPath(void) {
  NSString *mainExe = [[NSBundle mainBundle] executablePath];
  if (!mainExe) {
    // Fallback: use /proc/self or _NSGetExecutablePath
    char buf[4096];
    uint32_t size = sizeof(buf);
    if (_NSGetExecutablePath(buf, &size) == 0) {
      mainExe = [[NSString stringWithUTF8String:buf] stringByResolvingSymlinksInPath];
    }
  }
  if (!mainExe) return nil;
  NSString *dir = [mainExe stringByDeletingLastPathComponent];
  return [dir stringByAppendingPathComponent:@"vd_helper"];
}

uint32_t virtual_display_create(int width, int height, int fps, bool hidpi) {
  pthread_mutex_lock(&vd_mutex);
  vd_reused = false;
  reap_exited_helper();

  // Reuse existing persistent vd_helper if alive and parameters match
  // CGDisplayIsOnline: macOS may have removed the display (WindowServer or GPU reset) under a live helper.
  if (vd_helper_pid > 0 && vd_display_id != 0 && kill(vd_helper_pid, 0) == 0 && CGDisplayIsOnline(vd_display_id) &&
      vd_width == width && vd_height == height && vd_fps == fps && vd_hidpi == hidpi) {
    NSLog(@"[Sunshine] Reusing persistent virtual display %u (pid=%d, %dx%d@%dHz)",
          vd_display_id, vd_helper_pid, width, height, fps);
    kill(vd_helper_pid, SIGUSR1);
    uint32_t online = 0;
    CGGetOnlineDisplayList(0, NULL, &online);
    usleep(online > 1 ? 1000000 : 250000);  // main-display swap, plus mirroring when there are other displays
    vd_reused = true;
    uint32_t reused_id = vd_display_id;
    pthread_mutex_unlock(&vd_mutex);
    return reused_id;
  }

  // Destroy existing display if resolution/fps changed or child exited
  if (vd_helper_pid > 0) {
    NSLog(@"[Sunshine] Killing existing vd_helper (pid=%d, display=%u) before creating new one",
          vd_helper_pid, vd_display_id);
    stop_helper(vd_helper_pid);
    vd_helper_pid = 0;
    vd_display_id = 0;
    vd_width = 0;
    vd_height = 0;
    vd_fps = 0;
  }

  NSString *helper = helperPath();
  if (!helper) {
    NSLog(@"[Sunshine] Could not determine vd_helper path");
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  if (![[NSFileManager defaultManager] isExecutableFileAtPath:helper]) {
    NSLog(@"[Sunshine] vd_helper not found at: %@", helper);
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  NSLog(@"[Sunshine] Spawning vd_helper: %@ %d %d %d hidpi=%d", helper, width, height, fps, hidpi);

  // Set up pipe for reading displayID from child's stdout
  int pipefd[2];
  if (pipe(pipefd) != 0) {
    NSLog(@"[Sunshine] pipe() failed: %s", strerror(errno));
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  // Build argv
  char widthStr[16], heightStr[16], fpsStr[16];
  snprintf(widthStr, sizeof(widthStr), "%d", width);
  snprintf(heightStr, sizeof(heightStr), "%d", height);
  snprintf(fpsStr, sizeof(fpsStr), "%d", fps);

  const char *argv[] = {
    [helper fileSystemRepresentation],
    widthStr,
    heightStr,
    fpsStr,
    hidpi ? "hidpi" : "native",
    NULL
  };

  // Set up posix_spawn file actions: child's stdout → pipe write end
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
  posix_spawn_file_actions_addclose(&actions, pipefd[0]);
  posix_spawn_file_actions_addclose(&actions, pipefd[1]);

  // The helper outlives sessions: it must not keep copies of Lumax's sockets (a listening port would
  // stay bound after a Lumax restart). Only its stdout pipe and stderr (logs) are inherited.
  posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

  pid_t pid;
  int err = posix_spawn(&pid, argv[0], &actions, &attr, (char *const *)argv, environ);
  posix_spawnattr_destroy(&attr);
  posix_spawn_file_actions_destroy(&actions);

  // Close write end in parent
  close(pipefd[1]);

  if (err != 0) {
    NSLog(@"[Sunshine] posix_spawn failed: %s", strerror(err));
    close(pipefd[0]);
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  NSLog(@"[Sunshine] vd_helper spawned (pid=%d)", pid);

  // Read displayID from child's stdout (with timeout)
  char buf[64] = {0};
  ssize_t n = 0;
  fd_set readfds;
  struct timeval tv;
  tv.tv_sec = 10;
  tv.tv_usec = 0;
  FD_ZERO(&readfds);
  FD_SET(pipefd[0], &readfds);

  int sel = select(pipefd[0] + 1, &readfds, NULL, NULL, &tv);
  if (sel > 0) {
    n = read(pipefd[0], buf, sizeof(buf) - 1);
  }
  close(pipefd[0]);

  if (n <= 0) {
    NSLog(@"[Sunshine] vd_helper produced no output, killing");
    stop_helper(pid);  // SIGKILL after 2 s: a helper stuck in WindowServer ignores SIGTERM
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  uint32_t displayID = (uint32_t)strtoul(buf, NULL, 10);
  if (displayID == 0) {
    NSLog(@"[Sunshine] vd_helper returned displayID=0, killing");
    stop_helper(pid);  // SIGKILL after 2 s: a helper stuck in WindowServer ignores SIGTERM
    pthread_mutex_unlock(&vd_mutex);
    return 0;
  }

  vd_helper_pid = pid;
  vd_display_id = displayID;
  vd_width = width;
  vd_height = height;
  vd_fps = fps;
  vd_hidpi = hidpi;

  NSLog(@"[Sunshine] Virtual display %u created via vd_helper (pid=%d)", displayID, pid);

  // Wait until this process sees the display too, instead of a fixed delay on the session start path:
  // up to 5s, then a short settle for the mode switch. ScreenCaptureKit retries on its own if it lags.
  BOOL found = NO;
  uint32_t displayCount = 0;
  for (int attempt = 0; attempt < 50 && !found; attempt++) {
    CGDirectDisplayID activeDisplays[32];
    if (CGGetActiveDisplayList(32, activeDisplays, &displayCount) == kCGErrorSuccess) {
      for (uint32_t i = 0; i < displayCount; i++) {
        if (activeDisplays[i] == displayID && CGDisplayBounds(displayID).size.width > 0) { found = YES; break; }
      }
    }
    if (!found) usleep(100000);  // 100ms
  }
  usleep(500000);  // 500ms
  NSLog(@"[Sunshine] Parent sees display %u: %@ in CGGetActiveDisplayList (%u total)",
        displayID, found ? @"FOUND" : @"NOT found", displayCount);

  pthread_mutex_unlock(&vd_mutex);
  return displayID;
}

void virtual_display_deactivate(void) {
  pthread_mutex_lock(&vd_mutex);
  reap_exited_helper();

  if (vd_helper_pid > 0 && kill(vd_helper_pid, 0) == 0) {
    NSLog(@"[Sunshine] Deactivating virtual display %u (keeping vd_helper pid=%d alive)",
          vd_display_id, vd_helper_pid);
    kill(vd_helper_pid, SIGUSR2);
  }

  pthread_mutex_unlock(&vd_mutex);
}

void virtual_display_destroy(void) {
  pthread_mutex_lock(&vd_mutex);

  if (vd_helper_pid > 0) {
    uint32_t old_id = vd_display_id;
    pid_t old_pid = vd_helper_pid;
    NSLog(@"[Sunshine] Destroying virtual display %u (killing vd_helper pid=%d)", old_id, old_pid);
    stop_helper(old_pid);
    vd_helper_pid = 0;
    vd_display_id = 0;
    vd_width = 0;
    vd_height = 0;
    vd_fps = 0;
    vd_reused = false;
    NSLog(@"[Sunshine] Destroyed virtual display %u", old_id);
  }

  pthread_mutex_unlock(&vd_mutex);
}

bool virtual_display_was_reused(void) {
  pthread_mutex_lock(&vd_mutex);
  bool result = vd_reused;
  pthread_mutex_unlock(&vd_mutex);
  return result;
}

uint32_t virtual_display_get_id(void) {
  pthread_mutex_lock(&vd_mutex);
  reap_exited_helper();
  uint32_t result = vd_display_id;
  pthread_mutex_unlock(&vd_mutex);
  return result;
}

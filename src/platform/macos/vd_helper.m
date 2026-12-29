/**
 * @file src/platform/macos/vd_helper.m
 * @brief Helper process to create and hold a CGVirtualDisplay.
 *
 * Spawned by Sunshine to create virtual displays in a clean process context.
 * Usage: vd_helper <width> <height> <fps> [hidpi|native]
 * Outputs: displayID on stdout (or "0" on failure)
 * Stays alive holding the display until SIGTERM is received.
 *
 * CGVirtualDisplay creates the display object, then we:
 *   1. SLSConfigureDisplayEnabled activates it in WindowServer's display list
 *   2. CGConfigureDisplayMirrorOfDisplay(kCGNullDirectDisplay) forces extend mode
 *      (macOS may auto-mirror new displays, hiding them from CGGetActiveDisplayList)
 *   3. The other displays mirror ours while streaming, so no window can open outside the stream
 * Compiled with ARC (-fobjc-arc).
 */
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <signal.h>
#include <unistd.h>

#include "vd_mode_policy.h"

#include <stdarg.h>
#include <sys/stat.h>
#include <time.h>

/**
 * @brief Write a timestamped line to stderr, which openLogFile() points at the log file.
 * @param fmt printf format.
 */
static void vdlog(const char *fmt, ...) {
  char stamp[32];
  const time_t now = time(NULL);
  strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", localtime(&now));
  fprintf(stderr, "[%s] [vd_helper] ", stamp);
  va_list args;
  va_start(args, fmt);
  vfprintf(stderr, fmt, args);
  va_end(args);
}

/**
 * @brief Send stderr to ~/.config/sunshine/vd_helper.log: Lumax's own stderr is not kept when it runs as an app.
 */
static void openLogFile(void) {
  const char *home = getenv("HOME");
  if (!home) return;
  char path[1024];
  snprintf(path, sizeof(path), "%s/.config/sunshine", home);
  mkdir(path, 0755);
  strlcat(path, "/vd_helper.log", sizeof(path));
  struct stat st;
  const BOOL tooBig = stat(path, &st) == 0 && st.st_size > 1024 * 1024;
  if (freopen(path, tooBig ? "w" : "a", stderr)) {
    setvbuf(stderr, NULL, _IOLBF, 0);
  }
}

// Private CGVirtualDisplay API interface declarations (macOS 14+)
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate
             transferFunction:(unsigned int)transferFunction;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray *modes;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (retain, nonatomic) dispatch_queue_t queue;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) unsigned int displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// SkyLight private C functions for display configuration (linked directly)
extern CGError SLSBeginDisplayConfiguration(CGDisplayConfigRef *);
extern CGError SLSConfigureDisplayEnabled(CGDisplayConfigRef, CGDirectDisplayID, bool);
extern CGError SLSConfigureDisplayOrigin(CGDisplayConfigRef, CGDirectDisplayID, int32_t, int32_t);
extern CGError SLSCompleteDisplayConfiguration(CGDisplayConfigRef, CGConfigureOption, uint32_t);

// Static storage to keep objects alive (ARC retains static references)
static CGVirtualDisplay *keepAlive = nil;
static CGVirtualDisplayDescriptor *keepDesc = nil;

static volatile sig_atomic_t shouldExit = 0;
static volatile sig_atomic_t pendingMainAction = 0; // 1 = make virtual main, 2 = restore original main

// Only set flags here: dispatch and CoreFoundation calls are not async-signal-safe, and the main
// loop already polls these flags every 250ms.
static void handle_signal(int sig) {
  (void)sig;
  shouldExit = 1;
}

static void handle_main_signal(int sig) {
  pendingMainAction = (sig == SIGUSR1) ? 1 : 2;
}

static BOOL checkDisplayInList(uint32_t targetID, uint32_t *outCount) {
  CGDirectDisplayID activeDisplays[32];
  uint32_t displayCount = 0;
  if (CGGetActiveDisplayList(32, activeDisplays, &displayCount) == kCGErrorSuccess) {
    if (outCount) *outCount = displayCount;
    for (uint32_t i = 0; i < displayCount; i++) {
      if (activeDisplays[i] == targetID) return YES;
    }
  }
  return NO;
}

/**
 * @brief Width of the virtual display in global display coordinates (points, not pixels).
 *
 * In HiDPI mode a 3840 pixel wide display is 1920 points wide, and display origins are in points.
 *
 * @param virtualID The virtual display.
 * @param fallbackWidth Width to use while the display has no bounds yet.
 * @return Width in points.
 */
static int32_t displayWidthInPoints(CGDirectDisplayID virtualID, int fallbackWidth) {
  const CGFloat w = CGDisplayBounds(virtualID).size.width;
  return w > 0 ? (int32_t)w : (int32_t)fallbackWidth;
}

/**
 * @brief Position the virtual display at origin (0, 0) so macOS makes it the main display.
 *
 * @param virtualID CoreGraphics display ID of the virtual display.
 * @param virtualWidth Width of the virtual display used to offset the previous main display.
 */
static void makeVirtualDisplayMain(CGDirectDisplayID virtualID, int virtualWidth) {
  CGDirectDisplayID prevMain = CGMainDisplayID();
  if (prevMain == virtualID) {
    return;
  }
  CGDisplayConfigRef config = NULL;
  CGError err = CGBeginDisplayConfiguration(&config);
  if (err != kCGErrorSuccess || !config) {
    vdlog("CGBeginDisplayConfiguration for main switch failed: %d\n", err);
    return;
  }
  CGConfigureDisplayOrigin(config, virtualID, 0, 0);
  if (prevMain != 0 && prevMain != virtualID) {
    CGConfigureDisplayOrigin(config, prevMain, displayWidthInPoints(virtualID, virtualWidth), 0);
  }
  err = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
  vdlog("Set virtual display %u as main (prev=%u): %d\n", virtualID, prevMain, err);
}

/**
 * @brief Restore the original display to origin (0, 0) when streaming pauses.
 *
 * @param virtualID CoreGraphics display ID of the virtual display.
 * @param originalMainID CoreGraphics display ID of the original main display.
 */
static void restoreOriginalMain(CGDirectDisplayID virtualID, CGDirectDisplayID originalMainID) {
  if (originalMainID == 0 || originalMainID == virtualID || !CGDisplayIsOnline(originalMainID)) {
    return;
  }
  if (CGMainDisplayID() == originalMainID) {
    return;
  }
  CGDisplayConfigRef config = NULL;
  CGError err = CGBeginDisplayConfiguration(&config);
  if (err != kCGErrorSuccess || !config) {
    vdlog("CGBeginDisplayConfiguration for restore failed: %d\n", err);
    return;
  }
  const int32_t origWidth = (int32_t)CGDisplayBounds(originalMainID).size.width;
  CGConfigureDisplayOrigin(config, originalMainID, 0, 0);
  CGConfigureDisplayOrigin(config, virtualID, (int32_t)origWidth, 0);
  err = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
  vdlog("Restored original main display %u: %d\n", originalMainID, err);
}

/**
 * Force the virtual display into "extend" mode (not mirrored) and make it the
 * main display at origin (0, 0) so macOS input injection targets it directly.
 */
static void forceExtendMode(CGDirectDisplayID virtualID, int virtualWidth) {
  CGDirectDisplayID mainDisplay = CGMainDisplayID();

  // Check if main display is now mirroring our virtual display
  CGDirectDisplayID mainMirrorTarget = CGDisplayMirrorsDisplay(mainDisplay);
  if (mainMirrorTarget == virtualID) {
    vdlog("Main display is mirroring us (%u), un-mirroring main\n", virtualID);
    CGDisplayConfigRef config = NULL;
    CGBeginDisplayConfiguration(&config);
    if (config) {
      CGConfigureDisplayMirrorOfDisplay(config, mainMirrorTarget, kCGNullDirectDisplay);
      CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    }
  }

  // Check if our display is in a mirror set
  if (CGDisplayIsInMirrorSet(virtualID)) {
    vdlog("Display %u is in mirror set, un-mirroring\n", virtualID);
    CGDisplayConfigRef config = NULL;
    CGBeginDisplayConfiguration(&config);
    if (config) {
      CGConfigureDisplayMirrorOfDisplay(config, virtualID, kCGNullDirectDisplay);
      CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    }
  }

  // Also check if virtual display is mirroring main
  CGDirectDisplayID virtualMirrorTarget = CGDisplayMirrorsDisplay(virtualID);
  if (virtualMirrorTarget != 0) {
    vdlog("Display %u mirrors %u, un-mirroring\n", virtualID, virtualMirrorTarget);
    CGDisplayConfigRef config = NULL;
    CGBeginDisplayConfiguration(&config);
    if (config) {
      CGConfigureDisplayMirrorOfDisplay(config, virtualID, kCGNullDirectDisplay);
      CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    }
  }

  // Make the virtual display the main display at (0, 0) and shift previous main to the right.
  {
    CGDisplayConfigRef config = NULL;
    CGBeginDisplayConfiguration(&config);
    if (config) {
      CGConfigureDisplayOrigin(config, virtualID, 0, 0);
      if (mainDisplay != 0 && mainDisplay != virtualID) {
        CGConfigureDisplayOrigin(config, mainDisplay, displayWidthInPoints(virtualID, virtualWidth), 0);
      }
      CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    }
  }
}

/**
 * @brief Create a CGVirtualDisplayMode, optionally requesting HDR/EDR transfer function.
 *
 * @param width Pixel width of the display mode.
 * @param height Pixel height of the display mode.
 * @param fps Refresh rate in Hz.
 * @param tryHDR Whether to request the HDR/EDR transfer function (transferFunction = 1).
 * @return A configured CGVirtualDisplayMode instance, or nil on failure.
 */
static CGVirtualDisplayMode *createDisplayMode(unsigned int width, unsigned int height, double fps, BOOL tryHDR) {
  CGVirtualDisplayMode *mode = nil;
  if (tryHDR) {
    mode = [[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:fps transferFunction:1];
  }
  if (!mode) {
    mode = [[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:fps];
  }
  return mode;
}

/**
 * @brief Build the list of CGVirtualDisplayMode entries for the virtual display.
 *
 * Always includes the requested native mode and its half-resolution HiDPI pair.
 * For 4:3 streams, also registers mainstream 4:3 resolutions and their 2x
 * backing stores so macOS System Settings offers crisp HiDPI scaling options.
 *
 * @param width Requested pixel width.
 * @param height Requested pixel height.
 * @param fps Refresh rate in Hz.
 * @param tryHDR Whether to request the HDR/EDR transfer function.
 * @return Non-empty array of CGVirtualDisplayMode objects, or nil if native mode failed.
 */
static NSArray<CGVirtualDisplayMode *> *buildDisplayModes(int width, int height, double fps, BOOL tryHDR) {
  CGVirtualDisplayMode *nativeMode = createDisplayMode((unsigned int)width, (unsigned int)height, fps, tryHDR);
  if (!nativeMode) {
    return nil;
  }

  NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray arrayWithObject:nativeMode];
  NSMutableSet<NSString *> *seen = [NSMutableSet setWithObject:[NSString stringWithFormat:@"%dx%d", width, height]];

  void (^addIfNew)(int, int) = ^(int w, int h) {
    if (w <= 0 || h <= 0) {
      return;
    }
    NSString *key = [NSString stringWithFormat:@"%dx%d", w, h];
    if ([seen containsObject:key]) {
      return;
    }
    CGVirtualDisplayMode *m = createDisplayMode((unsigned int)w, (unsigned int)h, fps, tryHDR);
    if (m) {
      [seen addObject:key];
      [modes addObject:m];
    }
  };

  addIfNew(width / 2, height / 2);

  // Register mainstream 4:3 resolutions (and 2x backing stores for HiDPI) when 4:3 is requested
  if (abs(width * 3 - height * 4) <= 4) {
    static const int kFourThreeModes[][2] = {
      {800, 600},
      {1024, 768},
      {1152, 864},
      {1280, 960},
      {1400, 1050},
      {1440, 1080},
      {1600, 1200},
      {1920, 1440},
      {2048, 1536},
      {2304, 1728},
      {2560, 1920},
      {2800, 2100},
      {2880, 2160},
      {3200, 2400},
    };
    for (size_t i = 0; i < sizeof(kFourThreeModes) / sizeof(kFourThreeModes[0]); i++) {
      addIfNew(kFourThreeModes[i][0], kFourThreeModes[i][1]);
    }
  }

  return modes;
}

/**
 * @brief Switch the mode for the whole login session, not only for this process.
 *
 * CGDisplaySetDisplayMode only lasts for the calling process: when a game that switched the mode quits,
 * macOS goes back to the session setting, which is the display's default 1x mode and not ours.
 *
 * @param displayID Display to switch.
 * @param mode Mode to use.
 * @return The CoreGraphics result.
 */
static CGError setSessionMode(CGDirectDisplayID displayID, CGDisplayModeRef mode) {
  CGDisplayConfigRef config = NULL;
  CGError err = CGBeginDisplayConfiguration(&config);
  if (err != kCGErrorSuccess || !config) {
    return err != kCGErrorSuccess ? err : kCGErrorFailure;
  }
  CGConfigureDisplayWithDisplayMode(config, displayID, mode, NULL);
  return CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
}

// The session's mode: a game that leaves the display in its own resolution gets it back when the game quits.
static CGDirectDisplayID watchedID = 0;
static CGDisplayModeRef wantedMode = NULL;
static pid_t modeChangerPid = 0;  // app that was frontmost when the mode left wantedMode
static CGDisplayModeRef lastSeenMode = NULL;  // mode at the previous evaluateMode()

/**
 * @brief Whether two modes have the same size in points and in pixels.
 * @param a First mode.
 * @param b Second mode.
 * @return true when they match.
 */
static BOOL sameMode(CGDisplayModeRef a, CGDisplayModeRef b) {
  return CGDisplayModeGetWidth(a) == CGDisplayModeGetWidth(b) && CGDisplayModeGetHeight(a) == CGDisplayModeGetHeight(b) &&
         CGDisplayModeGetPixelWidth(a) == CGDisplayModeGetPixelWidth(b) &&
         CGDisplayModeGetPixelHeight(a) == CGDisplayModeGetPixelHeight(b);
}

/**
 * @brief Put the display back in the session's mode unless it already is.
 * @param why Logged reason.
 */
static void restoreWantedMode(const char *why) {
  modeChangerPid = 0;
  CGDisplayModeRef current = CGDisplayCopyDisplayMode(watchedID);
  const BOOL differs = wantedMode && current && !sameMode(current, wantedMode);
  CGDisplayModeRelease(current);
  if (!differs) return;
  CGError err = setSessionMode(watchedID, wantedMode);
  vdlog("%s: restored %zux%zu: %d\n", why, CGDisplayModeGetWidth(wantedMode),
          CGDisplayModeGetHeight(wantedMode), err);
}

/**
 * @brief Whether the app was launched within the last five minutes.
 * @param app The app.
 * @return true for a recent launch.
 */
static BOOL launchedRecently(NSRunningApplication *app) {
  return app.launchDate && app.launchDate.timeIntervalSinceNow > -300;  // a game can load for minutes before it comes to the front
}

/**
 * @brief React to the virtual display's current mode, see vd_mode_action().
 */
static void evaluateMode(void) {
  CGDisplayModeRef current = CGDisplayCopyDisplayMode(watchedID);
  if (!current || !wantedMode) {
    CGDisplayModeRelease(current);
    return;
  }
  NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
  NSString *bundle = front.bundleIdentifier;
  const BOOL settings = [bundle isEqualToString:@"com.apple.systempreferences"] || [bundle isEqualToString:@"com.apple.controlcenter"];
  const BOOL wanted = sameMode(current, wantedMode);
  const BOOL changed = !lastSeenMode || !sameMode(current, lastSeenMode);
  CGDisplayModeRelease(lastSeenMode);
  lastSeenMode = CGDisplayModeRetain(current);
  // Settings merely being in front is not a choice: only a mode that just changed was picked there.
  const vd_mode_action_t action = settings && !wanted && !changed ?
                                    VD_MODE_KEEP :
                                    vd_mode_action(wanted, settings, modeChangerPid, modeChangerPid != 0 && kill(modeChangerPid, 0) == 0,
                                                   front.processIdentifier, launchedRecently(front));
  if (action != VD_MODE_KEEP) {
    vdlog("Mode is %zux%zu, front %s (pid=%d), credited pid=%d: action %d\n", CGDisplayModeGetWidth(current),
            CGDisplayModeGetHeight(current), bundle.UTF8String ?: "?", front.processIdentifier, modeChangerPid, (int)action);
  }
  switch (action) {
    case VD_MODE_KEEP:
      if (wanted) modeChangerPid = 0;
      break;
    case VD_MODE_ADOPT:
      CGDisplayModeRelease(wantedMode);
      wantedMode = CGDisplayModeRetain(current);
      modeChangerPid = 0;
      break;
    case VD_MODE_CREDIT_FRONT:
      modeChangerPid = front.processIdentifier;
      break;
    case VD_MODE_RESTORE:
      restoreWantedMode("mode left by a game");
      break;
  }
  CGDisplayModeRelease(current);
}

static BOOL mirrorOthers = NO;  // streaming: the other displays must mirror the virtual one

/**
 * @brief Make every other display mirror the virtual display, or stop mirroring it.
 *
 * Only for this process: macOS undoes it when the helper exits, even after a crash.
 *
 * @param virtualID The virtual display.
 * @param mirrored YES to mirror, NO to stop.
 * @return YES when a display was reconfigured.
 */
static BOOL setOthersMirrored(CGDirectDisplayID virtualID, BOOL mirrored) {
  // Online, not active: a monitor that is asleep or already mirrored is missing from the active list.
  CGDirectDisplayID online[32];
  uint32_t count = 0;
  CGDisplayConfigRef config = NULL;
  if (CGGetOnlineDisplayList(32, online, &count) != kCGErrorSuccess || CGBeginDisplayConfiguration(&config) != kCGErrorSuccess || !config) {
    vdlog("Could not list or configure the other displays\n");
    return NO;
  }
  uint32_t changed = 0;
  for (uint32_t i = 0; i < count; i++) {
    if (vd_mirror_must_change(online[i], virtualID, CGDisplayMirrorsDisplay(online[i]), mirrored)) {
      // shortcut: displays the user mirrored with each other come back separate with virtual_display_persist,
      // remember each one's master if someone needs it.
      CGConfigureDisplayMirrorOfDisplay(config, online[i], mirrored ? virtualID : kCGNullDirectDisplay);
      changed++;
    }
  }
  if (changed == 0) {
    CGCancelDisplayConfiguration(config);
    return NO;
  }
  const CGError err = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
  vdlog("%s %u other display(s): %d\n", mirrored ? "Mirrored onto" : "Stopped mirroring onto", changed, err);
  return err == kCGErrorSuccess;
}

/**
 * @brief Mirror the virtual display on the others while streaming.
 *
 * An app reopens its window on the display it was last on, and a monitor that is off but still cabled counts.
 *
 * @param virtualID The virtual display, already main.
 * @param virtualWidth Its width in pixels.
 */
static void mirrorOtherDisplays(CGDirectDisplayID virtualID, int virtualWidth) {
  if (!mirrorOthers || !setOthersMirrored(virtualID, YES)) {
    return;
  }
  usleep(500000);  // 500ms
  if (!CGDisplayIsActive(virtualID) || CGDisplayMirrorsDisplay(virtualID) != kCGNullDirectDisplay) {
    vdlog("Display %u is no longer the one drawn, undoing the mirroring\n", virtualID);
    mirrorOthers = NO;
    setOthersMirrored(virtualID, NO);
    usleep(500000);  // 500ms
    makeVirtualDisplayMain(virtualID, virtualWidth);
  }
  // Mirroring can switch the mode to one the other display supports; a running game keeps its own.
  if (modeChangerPid == 0 || kill(modeChangerPid, 0) != 0) {
    restoreWantedMode("displays mirrored");
  }
}

/**
 * @brief CoreGraphics reconfiguration callback: mirror a display that was just connected, and look at the
 * virtual display's mode once a switch is done.
 * @param display Display that changed.
 * @param flags What changed.
 * @param userInfo Unused.
 */
static void onDisplayReconfigured(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
  (void)userInfo;
  if (flags & kCGDisplayBeginConfigurationFlag) {
    return;
  }
  if (display != watchedID && (flags & kCGDisplayAddFlag)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      mirrorOtherDisplays(watchedID, (int)CGDisplayBounds(watchedID).size.width);
    });
  }
  if (display != watchedID || !(flags & kCGDisplaySetModeFlag)) {
    return;
  }
  vdlog("Mode switch on display %u (flags=0x%x)\n", display, flags);
  // Later, on the main loop: no reconfiguration from inside this callback, and the frontmost app settles first.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    evaluateMode();
  });
}

/**
 * @brief Keep the session's mode on the virtual display while games switch it, see vd_mode_action().
 * @param displayID The virtual display, already in the session's mode.
 */
static void watchModeChanges(CGDirectDisplayID displayID) {
  watchedID = displayID;
  wantedMode = CGDisplayCopyDisplayMode(displayID);
  if (wantedMode) {
    vdlog("Watching display %u, session mode %zux%zu (%zux%zu pixels)\n", displayID, CGDisplayModeGetWidth(wantedMode),
          CGDisplayModeGetHeight(wantedMode), CGDisplayModeGetPixelWidth(wantedMode), CGDisplayModeGetPixelHeight(wantedMode));
  }
  CGDisplayRegisterReconfigurationCallback(onDisplayReconfigured, NULL);
  [NSWorkspace.sharedWorkspace.notificationCenter
    addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                object:nil
                 queue:nil
            usingBlock:^(NSNotification *note) {
              NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
              // kill(): also covers a launcher-started game whose recorded process is already gone
              if (modeChangerPid == 0 || (app.processIdentifier != modeChangerPid && kill(modeChangerPid, 0) == 0)) {
                return;
              }
              restoreWantedMode(app.bundleIdentifier.UTF8String ?: "app quit");
            }];
  [NSWorkspace.sharedWorkspace.notificationCenter
    addObserverForName:NSWorkspaceDidActivateApplicationNotification
                object:nil
                 queue:nil
            usingBlock:^(NSNotification *note) {
              NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
              // A game started from Steam or the EA app can switch the mode before it comes to the front.
              // Only an app launched just now: a Cmd-Tab to the Finder must not take over the change.
              if (modeChangerPid == 0 || app.processIdentifier == modeChangerPid || !launchedRecently(app)) {
                return;
              }
              modeChangerPid = app.processIdentifier;
              vdlog("Mode change now attributed to %s (pid=%d), activated just after it\n",
                      app.bundleIdentifier.UTF8String ?: "?", app.processIdentifier);
            }];
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    if (argc != 4 && argc != 5) {
      fprintf(stdout, "0\n");
      fflush(stdout);
      return 1;
    }

    openLogFile();
    vdlog("Starting: %s %s %s %s\n", argv[1], argv[2], argv[3], argc == 5 ? argv[4] : "");

    int width = atoi(argv[1]);
    int height = atoi(argv[2]);
    int fps = atoi(argv[3]);
    const BOOL keepHiDPI = argc == 5 && strcmp(argv[4], "hidpi") == 0;

    if (width <= 0 || height <= 0 || fps <= 0) {
      fprintf(stdout, "0\n");
      fflush(stdout);
      return 1;
    }

    // Runtime availability check
    if (!NSClassFromString(@"CGVirtualDisplay")) {
      vdlog("CGVirtualDisplay API not available\n");
      fprintf(stdout, "0\n");
      fflush(stdout);
      return 1;
    }

    // Initialize NSApplication
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

    // Set up signal handlers
    signal(SIGTERM, handle_signal);
    signal(SIGINT, handle_signal);
    signal(SIGHUP, handle_signal);
    signal(SIGUSR1, handle_main_signal);
    signal(SIGUSR2, handle_main_signal);

    CGDirectDisplayID originalMainID = CGMainDisplayID();

    // Create display directly on main thread
    CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
    desc.name = @"Lumax Virtual Display";
    desc.vendorID = 0xF0F0;
    desc.productID = 0x5678;
    // Random: a fixed serial can collide with a display WindowServer has not finished tearing down.
    desc.serialNum = arc4random();
    const BOOL isFourThree = (abs(width * 3 - height * 4) <= 4);
    desc.maxPixelsWide = isFourThree ? MAX((unsigned int)width, 3200u) : (unsigned int)width;
    desc.maxPixelsHigh = isFourThree ? MAX((unsigned int)height, 2400u) : (unsigned int)height;
    // Fixed 27" monitor physical size — do NOT scale linearly with resolution.
    // WindowServer rejects displays with unreasonably large physical dimensions.
    desc.sizeInMillimeters = CGSizeMake(597, 336);
    desc.whitePoint = CGPointMake(0.3127, 0.3290);
    BOOL supportsTransferFunction = [CGVirtualDisplayMode instancesRespondToSelector:
      @selector(initWithWidth:height:refreshRate:transferFunction:)];
    if (supportsTransferFunction) {
      // BT.2020 primaries for HDR/EDR-capable virtual display
      desc.redPrimary = CGPointMake(0.708, 0.292);
      desc.greenPrimary = CGPointMake(0.170, 0.797);
      desc.bluePrimary = CGPointMake(0.131, 0.046);
    } else {
      desc.redPrimary = CGPointMake(0.64, 0.33);
      desc.greenPrimary = CGPointMake(0.30, 0.60);
      desc.bluePrimary = CGPointMake(0.15, 0.06);
    }
    [desc setDispatchQueue:dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0)];
    desc.terminationHandler = ^(id s, id d) {
      vdlog("Virtual display terminated by system\n");
      shouldExit = 1;  // exit, so Lumen forgets this display instead of reusing a dead one
    };

    NSArray<CGVirtualDisplayMode *> *modes = buildDisplayModes(width, height, (double)fps, supportsTransferFunction);
    if (!modes) {
      vdlog("Failed to create CGVirtualDisplayMode\n");
      fprintf(stdout, "0\n");
      fflush(stdout);
      return 1;
    }

    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = 1;
    settings.modes = modes;

    CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
    if (!display) {
      vdlog("initWithDescriptor returned nil (trying background thread)\n");

      // Fallback: try on background thread
      __block CGVirtualDisplay *bgDisplay = nil;
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      dispatch_async(dispatch_get_global_queue(0, 0), ^{
        bgDisplay = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
        if (bgDisplay) [bgDisplay applySettings:settings];
        dispatch_semaphore_signal(sem);
      });
      dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC));
      display = bgDisplay;
    } else {
      [display applySettings:settings];
    }

    if (!display || display.displayID == 0) {
      vdlog("Failed to create virtual display\n");
      fprintf(stdout, "0\n");
      fflush(stdout);
      return 1;
    }

    keepAlive = display;
    keepDesc = desc;
    uint32_t resultID = display.displayID;

    vdlog("Display %u created, activating...\n", resultID);

    // Step 1: Activate display via SkyLight SLSConfigureDisplayEnabled and make it main (0, 0)
    {
      CGDisplayConfigRef cgConfig = NULL;
      CGError err = SLSBeginDisplayConfiguration(&cgConfig);
      vdlog("SLSBeginDisplayConfiguration: %d\n", err);
      if (err == kCGErrorSuccess && cgConfig) {
        err = SLSConfigureDisplayEnabled(cgConfig, resultID, true);
        vdlog("SLSConfigureDisplayEnabled(%u, true): %d\n", resultID, err);
        CGDirectDisplayID prevMain = CGMainDisplayID();
        SLSConfigureDisplayOrigin(cgConfig, resultID, 0, 0);
        if (prevMain != 0 && prevMain != resultID) {
          // Native mode (step 3) makes the display `width` points wide; only HiDPI keeps the current bounds
          SLSConfigureDisplayOrigin(cgConfig, prevMain, keepHiDPI ? displayWidthInPoints(resultID, width) : width, 0);
        }
        CGError completeErr = SLSCompleteDisplayConfiguration(cgConfig, kCGConfigureForSession, 0);
        vdlog("SLSCompleteDisplayConfiguration: %d\n", completeErr);
      }
    }

    // Wait for WindowServer to process the display
    usleep(500000); // 500ms

    // Step 2: Force extend mode (un-mirror) if needed
    if (CGDisplayIsInMirrorSet(resultID) || CGDisplayMirrorsDisplay(resultID) != 0) {
      vdlog("Mirror detected, forcing extend mode\n");
      forceExtendMode(resultID, width);
    }

    // Step 3: Pick the mode whose backing store is exactly the client resolution.
    // Native 1x (logical=full, pixel=full) avoids compositor overhead that causes latency and FPS drops.
    // With HiDPI requested, retina 2x (logical=half, pixel=full) so the desktop is not tiny on
    // high-resolution clients: macOS' own default is not that mode for every aspect ratio (4:3 iPads).
    {
      const int wantW = keepHiDPI ? width / 2 : width;
      const int wantH = keepHiDPI ? height / 2 : height;
      NSDictionary *opts = @{(NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
      CFArrayRef allModes = CGDisplayCopyAllDisplayModes(resultID, (CFDictionaryRef)opts);
      if (allModes) {
        CGDisplayModeRef nativeMode = NULL;
        CFIndex modeCount = CFArrayGetCount(allModes);
        for (CFIndex i = 0; i < modeCount; i++) {
          CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
          size_t lw = CGDisplayModeGetWidth(m);
          size_t lh = CGDisplayModeGetHeight(m);
          size_t pw = CGDisplayModeGetPixelWidth(m);
          size_t ph = CGDisplayModeGetPixelHeight(m);
          if ((int)lw == wantW && (int)lh == wantH && (int)pw == width && (int)ph == height) {
            nativeMode = m;
            break;
          }
        }
        if (nativeMode) {
          CGError modeErr = setSessionMode(resultID, nativeMode);
          vdlog("Switched to %dx%d at %dx scale: %d\n", wantW, wantH, keepHiDPI ? 2 : 1, modeErr);
        } else {
          vdlog("%dx%d mode backed by %dx%d not found, keeping the default mode\n", wantW, wantH, width, height);
        }
        CFRelease(allModes);
      }
    }

    // Wait for mode switch to take effect
    usleep(500000); // 500ms

    // Ensure virtual display is at (0, 0) so it becomes CGMainDisplayID()
    makeVirtualDisplayMain(resultID, width);
    usleep(300000); // 300ms
    watchModeChanges(resultID);

    // Step 3: If still not visible, try again after a longer wait
    uint32_t count = 0;
    BOOL found = checkDisplayInList(resultID, &count);
    if (!found) {
      vdlog("Display %u not found after first attempt, retrying...\n", resultID);
      sleep(1);
      // Check mirror state again
      vdlog("Mirror state (retry): inMirrorSet=%d, mirrorsDisplay=%u\n",
              CGDisplayIsInMirrorSet(resultID), CGDisplayMirrorsDisplay(resultID));
      forceExtendMode(resultID, width);
      usleep(500000);
      found = checkDisplayInList(resultID, &count);
    }

    vdlog("Display %u (%dx%d@%dHz) - %s in active list (%u total)\n",
            resultID, width, height, fps, found ? "FOUND" : "NOT found", count);

    if (found) {
      mirrorOthers = YES;
      mirrorOtherDisplays(resultID, width);
    }

    // Log all active displays for debugging
    {
      CGDirectDisplayID activeDisplays[32];
      uint32_t dCount = 0;
      CGGetActiveDisplayList(32, activeDisplays, &dCount);
      for (uint32_t i = 0; i < dCount; i++) {
        vdlog("  active[%u] = %u (online=%d, active=%d, mirror=%u)\n",
                i, activeDisplays[i],
                CGDisplayIsOnline(activeDisplays[i]),
                CGDisplayIsActive(activeDisplays[i]),
                CGDisplayMirrorsDisplay(activeDisplays[i]));
      }
      // Also check our display specifically
      vdlog("  ours[%u]: online=%d, active=%d, inMirror=%d, mirrors=%u\n",
              resultID,
              CGDisplayIsOnline(resultID),
              CGDisplayIsActive(resultID),
              CGDisplayIsInMirrorSet(resultID),
              CGDisplayMirrorsDisplay(resultID));
    }

    fprintf(stdout, "%u\n", resultID);
    fflush(stdout);

    // Keep alive via CFRunLoop and handle main-display switch signals
    CFAbsoluteTime lastCheck = CFAbsoluteTimeGetCurrent();
    while (!shouldExit) {
      @autoreleasepool {  // this loop never returns: drain what each round autoreleases
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);  // signal flags are polled, the parent waits 250ms
        // Also without a reconfiguration callback, which this process may not always get.
        if (CFAbsoluteTimeGetCurrent() - lastCheck >= 1.0) {
          lastCheck = CFAbsoluteTimeGetCurrent();
          evaluateMode();
        }
        // Reparented to launchd: the host crashed or was killed, so release the display instead of
        // leaving it as the main display and getting a second one at the next start.
        if (getppid() == 1) {
          vdlog("Parent process is gone, exiting\n");
          break;
        }
        sig_atomic_t action = pendingMainAction;
        if (action != 0) {
          pendingMainAction = 0;
          if (action == 1) {
            // A reused display may still be in a closed game's mode; a game still running keeps its own.
            if (modeChangerPid == 0 || kill(modeChangerPid, 0) != 0) {
              restoreWantedMode("display reused");
            }
            makeVirtualDisplayMain(resultID, width);
            mirrorOthers = YES;
            mirrorOtherDisplays(resultID, width);
          } else if (action == 2) {
            mirrorOthers = NO;
            if (setOthersMirrored(resultID, NO)) {
              usleep(300000);  // 300ms: the original display gets its own bounds back
            }
            restoreOriginalMain(resultID, originalMainID);
          }
        }
      }
    }

    vdlog("Shutting down, releasing display %u\n", resultID);
    keepAlive = nil;
    keepDesc = nil;
  }
  return 0;
}

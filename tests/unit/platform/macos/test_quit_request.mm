/**
 * @file tests/unit/platform/macos/test_quit_request.mm
 * @brief Test how Lumax answers a quit request sent by macOS.
 */
#if defined(__APPLE__) && defined(SUNSHINE_TRAY) && SUNSHINE_TRAY >= 1
  // standard includes
  #include <csignal>

  // platform includes
  #import <AppKit/AppKit.h>

  // lib includes
  #include <tray.h>

  // local includes
  #include "../../../tests_common.h"
  #include "src/system_tray.h"
  #include "src/utility.h"

namespace {
  volatile std::sig_atomic_t shutdown_requested = 0;  ///< Set once the shutdown signal arrives.
}  // namespace

/**
 * @brief The shutdown starts after AppKit is done with the request, never from inside it.
 *
 * Started from inside, it made AppKit call exit() while threads were running, which aborted the process.
 */
TEST(MacosQuitRequest, ShutdownWaitsUntilAppKitIsDone) {
  shutdown_requested = 0;
  const auto previous = std::signal(SIGINT, [](int) {
    shutdown_requested = 1;
  });
  ASSERT_EQ(system_tray::init_tray(), 0);
  auto restore = util::fail_guard([previous] {
    system_tray::end_tray();
    tray_loop(0);
    system_tray::reset_tray_data_for_testing();
    std::signal(SIGINT, previous);
  });

  EXPECT_EQ([[NSApp delegate] applicationShouldTerminate:NSApp], NSTerminateCancel);
  EXPECT_FALSE(shutdown_requested);

  for (int i = 0; i < 100 && !shutdown_requested; ++i) {
    tray_loop(0);
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  EXPECT_TRUE(shutdown_requested);
}
#endif

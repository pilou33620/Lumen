/**
 * @file tests/unit/platform/macos/test_vd_mode_policy.cpp
 * @brief Tests for how vd_helper reacts to a mode change on the virtual display.
 */
#include "../../../tests_common.h"
#include "src/platform/macos/vd_mode_policy.h"

namespace {
  constexpr int kGame = 200;  ///< The game that switched the mode.
  constexpr int kFinder = 100;  ///< An app that has been running for a long time.
  constexpr int kLauncher = 300;  ///< Steam or the EA app.
}  // namespace

/**
 * @brief The session's mode needs nothing, whoever is in front.
 */
TEST(MacosVdModePolicy, WantedModeIsKept) {
  EXPECT_EQ(VD_MODE_KEEP, vd_mode_action(true, false, 0, false, kFinder, false));
  EXPECT_EQ(VD_MODE_KEEP, vd_mode_action(true, true, kGame, true, kFinder, false));
}

/**
 * @brief A mode picked in System Settings or Control Center becomes the session's mode.
 */
TEST(MacosVdModePolicy, UserChoiceIsAdopted) {
  EXPECT_EQ(VD_MODE_ADOPT, vd_mode_action(false, true, 0, false, kFinder, false));
  EXPECT_EQ(VD_MODE_ADOPT, vd_mode_action(false, true, kGame, true, kFinder, false));
}

/**
 * @brief A game going fullscreen is left alone and remembered.
 */
TEST(MacosVdModePolicy, GameSwitchIsCredited) {
  EXPECT_EQ(VD_MODE_CREDIT_FRONT, vd_mode_action(false, false, 0, false, kGame, true));
  EXPECT_EQ(VD_MODE_KEEP, vd_mode_action(false, false, kGame, true, kGame, true));
}

/**
 * @brief A game started from a launcher takes over from the launcher once it is in front.
 */
TEST(MacosVdModePolicy, LaunchedGameTakesOverFromLauncher) {
  EXPECT_EQ(VD_MODE_CREDIT_FRONT, vd_mode_action(false, false, 0, false, kLauncher, false));
  EXPECT_EQ(VD_MODE_KEEP, vd_mode_action(false, false, kLauncher, true, kLauncher, false));
  EXPECT_EQ(VD_MODE_CREDIT_FRONT, vd_mode_action(false, false, kLauncher, true, kGame, true));
}

/**
 * @brief A default mode left after the game quit is replaced by the session's mode (the original bug).
 */
TEST(MacosVdModePolicy, ModeLeftByQuitGameIsRestored) {
  EXPECT_EQ(VD_MODE_RESTORE, vd_mode_action(false, false, kGame, false, kFinder, false));
  EXPECT_EQ(VD_MODE_RESTORE, vd_mode_action(false, false, kGame, false, kLauncher, false));
}

/**
 * @brief Wine resetting the displays as its game goes to the background leaves the desktop in the session's mode.
 */
TEST(MacosVdModePolicy, ModeLeftBehindByBackgroundGameIsRestored) {
  EXPECT_EQ(VD_MODE_RESTORE, vd_mode_action(false, false, kGame, true, kFinder, false));
}

/**
 * @brief While streaming, only displays that do not mirror the virtual one yet are reconfigured.
 */
TEST(MacosVdModePolicy, OtherDisplaysMirrorTheVirtualOne) {
  constexpr uint32_t virtual_id = 9;
  EXPECT_TRUE(vd_mirror_must_change(1, virtual_id, 0, true));
  EXPECT_TRUE(vd_mirror_must_change(1, virtual_id, 2, true));  // mirrored another monitor
  EXPECT_FALSE(vd_mirror_must_change(1, virtual_id, virtual_id, true));
  EXPECT_FALSE(vd_mirror_must_change(virtual_id, virtual_id, 0, true));
}

/**
 * @brief After streaming, only displays that mirror the virtual one are released.
 */
TEST(MacosVdModePolicy, MirroringIsUndone) {
  constexpr uint32_t virtual_id = 9;
  EXPECT_TRUE(vd_mirror_must_change(1, virtual_id, virtual_id, false));
  EXPECT_FALSE(vd_mirror_must_change(1, virtual_id, 0, false));
  EXPECT_FALSE(vd_mirror_must_change(1, virtual_id, 2, false));
  EXPECT_FALSE(vd_mirror_must_change(virtual_id, virtual_id, 0, false));
}

/**
 * @file src/platform/macos/vd_mode_policy.h
 * @brief What vd_helper does when the virtual display's mode changes, and which displays it mirrors.
 */
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

  /**
   * @brief Reaction to a mode change on the virtual display.
   */
  typedef enum {
    VD_MODE_KEEP,  ///< Leave the mode as it is.
    VD_MODE_ADOPT,  ///< The user picked this mode: it becomes the session's mode.
    VD_MODE_CREDIT_FRONT,  ///< A game switched the mode: remember the frontmost app as the one that did.
    VD_MODE_RESTORE,  ///< Put the session's mode back.
  } vd_mode_action_t;

  /**
   * @brief Decide what to do once the virtual display's mode has changed.
   *
   * A game may leave the display in a default mode instead of the session's one, either when it quits
   * or when Wine resets the displays as the game goes to the background.
   *
   * @param mode_is_wanted The display is in the session's mode.
   * @param front_is_display_settings The frontmost app is System Settings or Control Center.
   * @param changer_pid App credited with the last mode change, 0 for none.
   * @param changer_alive That app is still running.
   * @param front_pid The frontmost app.
   * @param front_launched_recently The frontmost app was launched in the last five minutes.
   * @return The action to take.
   */
  static inline vd_mode_action_t vd_mode_action(bool mode_is_wanted, bool front_is_display_settings, int changer_pid, bool changer_alive, int front_pid, bool front_launched_recently) {
    if (mode_is_wanted) {
      return VD_MODE_KEEP;
    }
    if (front_is_display_settings) {
      return VD_MODE_ADOPT;
    }
    if (changer_pid == 0) {
      return VD_MODE_CREDIT_FRONT;  // a game switched it, the usual start of a fullscreen game
    }
    if (!changer_alive) {
      return VD_MODE_RESTORE;  // reset to a default after the game quit
    }
    if (front_pid == changer_pid) {
      return VD_MODE_KEEP;  // the game switching its own mode, or resetting it while it quits
    }
    if (front_launched_recently) {
      return VD_MODE_CREDIT_FRONT;  // the game came up after a launcher that was in front during the switch
    }
    return VD_MODE_RESTORE;  // the game is in the background (Cmd-Tab) and left the desktop in a default mode
  }

  /**
   * @brief Whether a display's mirroring must change for the wanted state.
   * @param display_id The display.
   * @param virtual_id The virtual display, which never mirrors anything.
   * @param mirrored_id The display that display_id mirrors, 0 for none.
   * @param want_mirrored Displays must mirror the virtual display, or stop doing so.
   * @return true when display_id has to be reconfigured.
   */
  static inline bool vd_mirror_must_change(uint32_t display_id, uint32_t virtual_id, uint32_t mirrored_id, bool want_mirrored) {
    return display_id != virtual_id && (mirrored_id == virtual_id) != want_mirrored;
  }

#ifdef __cplusplus
}
#endif

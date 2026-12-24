/**
 * @file src_assets/macos/installer/install_lumax.mm
 * @brief Native macOS DMG installer application for Lumax.
 */

// system includes
#import <Cocoa/Cocoa.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <unistd.h>

namespace {
  constexpr NSString *const kAppName = @"Lumax";
  constexpr NSString *const kAppBundleName = @"Lumax.app";
  constexpr NSString *const kAppBundleId = @PROJECT_FQDN;
  constexpr NSString *const kPayloadSubdir = @".Lumax";
  constexpr NSString *const kApplicationsDir = @"/Applications";
  constexpr NSString *const kLockHelperLabel = @PROJECT_FQDN ".lockscreen";
  constexpr NSString *const kLockHelperPlist = @"/Library/LaunchDaemons/" PROJECT_FQDN ".lockscreen.plist";
  constexpr NSString *const kLockHelperBinary = @"/Library/PrivilegedHelperTools/" PROJECT_FQDN ".lockscreen";

  /**
   * @brief Display a modal alert on the active application and return the clicked button response.
   *
   * @param style Alert severity style.
   * @param title Main message text.
   * @param info Informative body text.
   * @param primary Primary (default) button title.
   * @param secondary Optional secondary button title, or nil for a single-button alert.
   * @return NSModalResponse from runModal.
   */
  NSModalResponse show_alert(
    const NSAlertStyle style,
    NSString *const title,
    NSString *const info,
    NSString *const primary,
    NSString *const secondary
  ) {
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = style;
    alert.messageText = title;
    alert.informativeText = info;
    [alert addButtonWithTitle:primary];
    if (secondary != nil) {
      [alert addButtonWithTitle:secondary];
    }
    return [alert runModal];
  }

  /**
   * @brief Run a process synchronously and return its exit status.
   *
   * @param launch_path Executable path.
   * @param arguments Command arguments.
   * @return Exit status, or -1 if the task failed to launch.
   */
  int run_task(NSString *const launch_path, NSArray<NSString *> *const arguments) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:launch_path];
    task.arguments = arguments;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
      return -1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
  }

  /**
   * @brief Quote a string for safe single-quoted POSIX shell usage.
   *
   * @param value Raw string.
   * @return Shell-escaped single-quoted string.
   */
  NSString *shell_quote(NSString *const value) {
    NSString *escaped = [value stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
    return [NSString stringWithFormat:@"'%@'", escaped];
  }

  /**
   * @brief Find any currently running instances of Lumax.
   *
   * @param target_path Installed application path in /Applications.
   * @return Array of matching running applications.
   */
  NSArray<NSRunningApplication *> *find_running_lumax(NSString *const target_path) {
    NSMutableArray<NSRunningApplication *> *matches = [NSMutableArray array];
    NSArray<NSRunningApplication *> *by_id =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:kAppBundleId];
    [matches addObjectsFromArray:by_id];

    NSURL *const target_url = [[NSURL fileURLWithPath:target_path] URLByStandardizingPath];
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
      NSURL *const app_url = [app.bundleURL URLByStandardizingPath];
      if (app_url != nil && [app_url isEqual:target_url] && ![matches containsObject:app]) {
        [matches addObject:app];
      }
    }
    return matches;
  }

  /**
   * @brief User-selected installation options gathered from the initial dialog.
   */
  struct InstallOptions {
    bool proceed = false;
    bool replace_existing = true;
    bool quit_running = true;
    bool launch_after = true;
    bool delete_dmg = false;
    bool reset_permissions = false;
  };

  /**
   * @brief Display a single initial dialog with checkboxes for all applicable install confirmations.
   *
   * @param has_existing Whether Lumax.app already exists in /Applications.
   * @param is_running Whether any Lumax instance is currently running.
   * @param dmg_name Filename of the backing .dmg image, or nil if not detected.
   * @return Populated InstallOptions with proceed=true if Install was clicked.
   */
  InstallOptions show_install_options_dialog(
    const bool has_existing,
    const bool is_running,
    NSString *const dmg_name
  ) {
    InstallOptions opts;
    [NSApp activateIgnoringOtherApps:YES];

    NSAlert *const alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = has_existing ? [NSString stringWithFormat:@"Mettre à jour %@", kAppName] : [NSString stringWithFormat:@"Installer %@", kAppName];
    alert.informativeText = has_existing
      ? [NSString stringWithFormat:@"%@ est déjà dans Applications. Choisissez les actions à effectuer :", kAppBundleName]
      : [NSString stringWithFormat:@"%@ va être installé dans Applications. Choisissez les actions à effectuer :", kAppBundleName];
    [alert addButtonWithTitle:@"Installer"];
    [alert addButtonWithTitle:@"Annuler"];

    NSStackView *const stack = [[NSStackView alloc] init];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6.0;

    NSButton *replace_cb = nil;
    if (has_existing) {
      replace_cb = [NSButton checkboxWithTitle:[NSString stringWithFormat:@"Remplacer %@ dans Applications", kAppBundleName]
                                        target:nil
                                        action:nil];
      replace_cb.state = NSControlStateValueOn;
      [stack addArrangedSubview:replace_cb];
    }

    // An ad-hoc signed build is a new identity to macOS, so permissions granted to the previous
    // build show as on but no longer apply; resetting them lets the app ask again cleanly.
    NSButton *reset_cb = nil;
    if (has_existing) {
      reset_cb = [NSButton checkboxWithTitle:@"Réinitialiser toutes les autorisations macOS de Lumax"
                                      target:nil
                                      action:nil];
      reset_cb.state = NSControlStateValueOn;
      [stack addArrangedSubview:reset_cb];
    }

    NSButton *quit_cb = nil;
    if (is_running) {
      quit_cb = [NSButton checkboxWithTitle:[NSString stringWithFormat:@"Quitter %@ en cours d'exécution", kAppName]
                                     target:nil
                                     action:nil];
      quit_cb.state = NSControlStateValueOn;
      [stack addArrangedSubview:quit_cb];
    }

    NSButton *const launch_cb = [NSButton checkboxWithTitle:[NSString stringWithFormat:@"Ouvrir %@ après l'installation", kAppName]
                                                     target:nil
                                                     action:nil];
    launch_cb.state = NSControlStateValueOn;
    [stack addArrangedSubview:launch_cb];

    NSButton *delete_cb = nil;
    if (dmg_name != nil) {
      delete_cb = [NSButton checkboxWithTitle:[NSString stringWithFormat:@"Supprimer l'image disque (%@) après l'éjection", dmg_name]
                                       target:nil
                                       action:nil];
      delete_cb.state = NSControlStateValueOff;
      [stack addArrangedSubview:delete_cb];
    }

    const NSSize fitting = stack.fittingSize;
    stack.frame = NSMakeRect(0, 0, MAX(fitting.width, 340.0), fitting.height);
    alert.accessoryView = stack;

    if ([alert runModal] != NSAlertFirstButtonReturn) {
      return opts;
    }

    opts.proceed = true;
    opts.replace_existing = replace_cb ? (replace_cb.state == NSControlStateValueOn) : true;
    opts.quit_running = quit_cb ? (quit_cb.state == NSControlStateValueOn) : false;
    opts.launch_after = (launch_cb.state == NSControlStateValueOn);
    opts.delete_dmg = delete_cb ? (delete_cb.state == NSControlStateValueOn) : false;
    opts.reset_permissions = reset_cb ? (reset_cb.state == NSControlStateValueOn) : false;
    return opts;
  }

  /**
   * @brief Terminate running Lumax instances and wait for exit.
   *
   * @param running Non-empty list of running Lumax instances.
   * @return true if all instances exited; false if termination failed.
   */
  bool terminate_running_lumax(NSArray<NSRunningApplication *> *const running) {

    for (NSRunningApplication *app in running) {
      [app terminate];
    }

    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while ([deadline timeIntervalSinceNow] > 0) {
      bool any_alive = false;
      for (NSRunningApplication *app in running) {
        if (!app.terminated) {
          any_alive = true;
          break;
        }
      }
      if (!any_alive) {
        return true;
      }
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }

    for (NSRunningApplication *app in running) {
      if (!app.terminated) {
        [app forceTerminate];
      }
    }

    NSDate *const force_deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while ([force_deadline timeIntervalSinceNow] > 0) {
      bool any_alive = false;
      for (NSRunningApplication *app in running) {
        if (!app.terminated) {
          any_alive = true;
          break;
        }
      }
      if (!any_alive) {
        return true;
      }
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }

    show_alert(
      NSAlertStyleCritical,
      [NSString stringWithFormat:@"Impossible de quitter %@", kAppName],
      [NSString stringWithFormat:@"Quittez %@ manuellement puis relancez l'installeur.", kAppName],
      @"OK",
      nil
    );
    return false;
  }

  /**
   * @brief Copy the application bundle into /Applications and set up or remove the lock screen
   * helper LaunchDaemon, elevating with a single admin prompt if needed.
   *
   * @param source_path Path to the bundled Lumax.app on the disk image.
   * @param target_path Destination path in /Applications.
   * @param install_helper Whether to install the lock screen helper LaunchDaemon (otherwise it is removed).
   * @return true if the app was installed (a helper failure only warns); false if cancelled or failed.
   */
  bool copy_bundle_to_applications(NSString *const source_path, NSString *const target_path, const bool install_helper) {
    NSFileManager *const fm = [NSFileManager defaultManager];
    const bool dest_writable =
      [fm isWritableFileAtPath:kApplicationsDir] &&
      (![fm fileExistsAtPath:target_path] || [fm isDeletableFileAtPath:target_path]);
    // launchctl in the system domain and /Library/LaunchDaemons need root.
    const bool helper_work = install_helper || [fm fileExistsAtPath:kLockHelperPlist];

    if (dest_writable && !helper_work) {
      if ([fm fileExistsAtPath:target_path]) {
        NSError *remove_err = nil;
        if (![fm removeItemAtPath:target_path error:&remove_err]) {
          show_alert(
            NSAlertStyleCritical,
            @"Échec de l'installation",
            [NSString stringWithFormat:@"Impossible de supprimer %@ existant : %@", kAppBundleName, remove_err.localizedDescription],
            @"OK",
            nil
          );
          return false;
        }
      }
      if (run_task(@"/usr/bin/ditto", @[source_path, target_path]) == 0) {
        run_task(@"/usr/bin/xattr", @[@"-dr", @"com.apple.quarantine", target_path]);
        return true;
      }
    }

    // Otherwise one AppleScript administrator prompt does everything. The helper is stopped before
    // its binary is replaced; its own failure prints a marker instead of failing the app install.
    // The old binary is removed, not overwritten: Apple Silicon kills a signed binary rewritten in place.
    // The root daemon runs a root-owned copy, taken from the read-only DMG: the copy in
    // /Applications can be replaced by the user, which would hand them root. Copies from a downloaded
    // DMG are quarantined, and launchd refuses to load those.
    NSString *const plist = shell_quote(kLockHelperPlist);
    NSString *const binary = shell_quote(kLockHelperBinary);
    NSString *const helper_cmd = install_helper
      ? [NSString stringWithFormat:@"{ /bin/mkdir -p /Library/PrivilegedHelperTools && /bin/rm -f %@ && /bin/cp %@ %@ && /usr/sbin/chown root:wheel %@ && /bin/chmod 755 %@ && "
                                    "/bin/cp %@ %@ && /usr/sbin/chown root:wheel %@ && /bin/chmod 644 %@ && { /usr/bin/xattr -d com.apple.quarantine %@ %@ || true; } && /bin/launchctl bootstrap system %@; } >/dev/null 2>&1 || echo helper_failed",
                                   binary,
                                   shell_quote([source_path stringByAppendingString:@"/Contents/MacOS/lumen_lock_helper"]),
                                   binary,
                                   binary,
                                   binary,
                                   shell_quote([source_path stringByAppendingFormat:@"/Contents/Resources/%@", kLockHelperPlist.lastPathComponent]),
                                   plist,
                                   plist,
                                   plist,
                                   binary,
                                   plist,
                                   plist]
      : [NSString stringWithFormat:@"/bin/rm -f %@ %@ || echo helper_failed", plist, binary];
    NSString *const shell_cmd = [NSString
      stringWithFormat:@"/bin/launchctl bootout system/%@ >/dev/null 2>&1; "
                       "(/bin/rm -rf %@ && /usr/bin/ditto %@ %@ && (/usr/bin/xattr -dr com.apple.quarantine %@ || true)) || exit 1; %@",
                       shell_quote(kLockHelperLabel),
                       shell_quote(target_path),
                       shell_quote(source_path),
                       shell_quote(target_path),
                       shell_quote(target_path),
                       helper_cmd];
    NSString *const escaped_cmd = [[shell_cmd stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
      stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSString *const script_src = [NSString stringWithFormat:@"do shell script \"%@\" with administrator privileges", escaped_cmd];

    NSAppleScript *const script = [[NSAppleScript alloc] initWithSource:script_src];
    NSDictionary<NSString *, id> *err_info = nil;
    NSAppleEventDescriptor *const result = [script executeAndReturnError:&err_info];
    if (result == nil) {
      NSNumber *const err_num = err_info[NSAppleScriptErrorNumber];
      if (err_num != nil && err_num.integerValue == -128) {
        // User cancelled the authentication dialog.
        return false;
      }
      NSString *const msg = err_info[NSAppleScriptErrorMessage] ?: @"L'installation administrateur a échoué.";
      show_alert(NSAlertStyleCritical, @"Échec de l'installation", msg, @"OK", nil);
      return false;
    }
    if ([result.stringValue containsString:@"helper_failed"]) {
      show_alert(
        NSAlertStyleWarning,
        @"Assistant d'écran verrouillé",
        [NSString stringWithFormat:@"%@ est installé, mais l'assistant d'écran verrouillé n'a pas pu être %@.", kAppName, install_helper ? @"installé" : @"supprimé"],
        @"OK",
        nil
      );
    }
    return true;
  }

  /**
   * @brief Launch the newly installed Lumax.app.
   *
   * @param target_path Installed application path in /Applications.
   */
  void launch_installed_app(NSString *const target_path) {
    NSURL *const app_url = [NSURL fileURLWithPath:target_path];
    NSWorkspaceOpenConfiguration *const config = [NSWorkspaceOpenConfiguration configuration];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSWorkspace sharedWorkspace]
      openApplicationAtURL:app_url
             configuration:config
         completionHandler:^(NSRunningApplication * _Nullable app, NSError * _Nullable error) {
           (void) app;
           (void) error;
           dispatch_semaphore_signal(sem);
         }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
  }

  /**
   * @brief Resolve the backing .dmg file path for a mounted volume via `hdiutil info -plist`.
   *
   * @param mount_path Mounted volume path under /Volumes.
   * @return Path to the .dmg file if found and existing, or nil.
   */
  NSString *find_dmg_image_path(NSString *const mount_path) {
    if (![mount_path hasPrefix:@"/Volumes/"]) {
      return nil;
    }
    NSTask *const task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/hdiutil"];
    task.arguments = @[@"info", @"-plist"];
    NSPipe *const out_pipe = [NSPipe pipe];
    task.standardOutput = out_pipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) {
      return nil;
    }
    NSData *const plist_data = [[out_pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0 || plist_data.length == 0) {
      return nil;
    }

    id parsed = [NSPropertyListSerialization propertyListWithData:plist_data
                                                          options:NSPropertyListImmutable
                                                           format:nil
                                                            error:nil];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
      return nil;
    }
    NSArray *const images = parsed[@"images"];
    if (![images isKindOfClass:[NSArray class]]) {
      return nil;
    }

    NSString *const normalized_mount = [mount_path stringByStandardizingPath];
    for (id item in images) {
      if (![item isKindOfClass:[NSDictionary class]]) {
        continue;
      }
      NSArray *const entities = item[@"system-entities"];
      if (![entities isKindOfClass:[NSArray class]]) {
        continue;
      }
      for (id entity in entities) {
        if (![entity isKindOfClass:[NSDictionary class]]) {
          continue;
        }
        NSString *const mp = entity[@"mount-point"];
        if ([mp isKindOfClass:[NSString class]] && [[mp stringByStandardizingPath] isEqualToString:normalized_mount]) {
          NSString *const img_path = item[@"image-path"];
          if ([img_path isKindOfClass:[NSString class]] &&
              [[img_path lowercaseString] hasSuffix:@".dmg"] &&
              [[NSFileManager defaultManager] fileExistsAtPath:img_path]) {
            return img_path;
          }
        }
      }
    }
    return nil;
  }

  /**
   * @brief Delete the backing .dmg file before ejecting (unlinks cleanly on APFS/HFS+ while mounted).
   *
   * @param dmg_path Path to the .dmg file on disk.
   */
  void delete_dmg_file(NSString *const dmg_path) {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSError *err = nil;
    if ([fm removeItemAtPath:dmg_path error:&err]) {
      return;
    }
    show_alert(
      NSAlertStyleWarning,
      @"Impossible de supprimer l'image disque",
      [NSString stringWithFormat:@"%@ n'a pas pu être supprimé : %@", [dmg_path lastPathComponent], err.localizedDescription],
      @"OK",
      nil
    );
  }

  /**
   * @brief Launch a detached background task to eject the DMG volume after this process exits.
   *
   * @param mount_path Path to the mounted DMG volume under /Volumes.
   */
  void schedule_volume_eject(NSString *const mount_path) {
    if (![mount_path hasPrefix:@"/Volumes/"]) {
      return;
    }
    NSString *const eject_script =
      @"sleep 1; "
      "for i in 1 2 3 4 5 6 7 8 9 10; do "
      "  /usr/sbin/diskutil eject \"$1\" >/dev/null 2>&1 && exit 0; "
      "  /usr/bin/hdiutil detach \"$1\" -quiet >/dev/null 2>&1 && exit 0; "
      "  sleep 1; "
      "done; "
      "/usr/bin/hdiutil detach \"$1\" -force -quiet >/dev/null 2>&1";
    NSTask *const task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    task.arguments = @[
      @"-c",
      eject_script,
      @"sh",
      mount_path
    ];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    [task launchAndReturnError:nil];
  }

  /**
   * @brief Path of this bundle before App Translocation moved it, or the path unchanged.
   * @param path Bundle path as seen by the running process.
   */
  NSString *original_bundle_path(NSString *path) {
    // The SecTranslocate API is private but stable; look it up so a missing symbol only skips this step.
    using original_path_fn = CFURLRef (*)(CFURLRef, CFErrorRef *);
    void *const security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    const auto original_path = security ? reinterpret_cast<original_path_fn>(dlsym(security, "SecTranslocateCreateOriginalPathForURL")) : nullptr;
    if (!original_path) {
      return path;
    }
    const CFURLRef url = original_path((__bridge CFURLRef)[NSURL fileURLWithPath:path], nullptr);
    NSString *const original = url ? ((__bridge_transfer NSURL *) url).path : nil;
    return original.length ? original : path;
  }
}  // namespace

/**
 * @brief Entry point for the Install Lumax macOS installer application.
 *
 * @param argc Argument count.
 * @param argv Argument vector.
 * @return Process exit code.
 */
int main(int argc, const char *argv[]) {
  (void) argc;
  (void) argv;
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

    // A quarantined DMG makes macOS run this installer from a randomized translocation folder,
    // so the payload is not next to it: ask Security.framework where it really lives.
    NSString *const bundle_path = original_bundle_path([[NSBundle mainBundle] bundlePath]);
    NSString *mount_root = [bundle_path stringByDeletingLastPathComponent];
    NSString *source_path = [[mount_root stringByAppendingPathComponent:kPayloadSubdir]
      stringByAppendingPathComponent:kAppBundleName];

    // Last resort: one mounted volume carrying the payload. With several, any of them could be
    // a look-alike image, so refuse rather than guess which one to install.
    if (![[NSFileManager defaultManager] fileExistsAtPath:source_path]) {
      NSMutableArray<NSString *> *candidates = [NSMutableArray array];
      for (NSURL *volume in [[NSFileManager defaultManager] mountedVolumeURLsIncludingResourceValuesForKeys:nil options:NSVolumeEnumerationSkipHiddenVolumes]) {
        NSString *const candidate = [[volume.path stringByAppendingPathComponent:kPayloadSubdir] stringByAppendingPathComponent:kAppBundleName];
        if ([volume.path hasPrefix:@"/Volumes/"] && [[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
          [candidates addObject:volume.path];
        }
      }
      if (candidates.count == 1) {
        mount_root = candidates.firstObject;
        source_path = [[mount_root stringByAppendingPathComponent:kPayloadSubdir] stringByAppendingPathComponent:kAppBundleName];
      }
    }
    NSString *const target_path = [kApplicationsDir stringByAppendingPathComponent:kAppBundleName];

    if (![[NSFileManager defaultManager] fileExistsAtPath:source_path]) {
      show_alert(
        NSAlertStyleCritical,
        [NSString stringWithFormat:@"%@ introuvable", kAppBundleName],
        [NSString stringWithFormat:@"Lancez cet installeur directement depuis l'image disque %@.", kAppName],
        @"OK",
        nil
      );
      return 1;
    }

    const bool has_existing = [[NSFileManager defaultManager] fileExistsAtPath:target_path];
    NSArray<NSRunningApplication *> *const running = find_running_lumax(target_path);
    NSString *const dmg_path = find_dmg_image_path(mount_root);

    // 1. Show a single dialog with checkboxes for all applicable confirmations.
    const InstallOptions opts = show_install_options_dialog(
      has_existing,
      running.count > 0,
      dmg_path ? [dmg_path lastPathComponent] : nil
    );
    if (!opts.proceed || (has_existing && !opts.replace_existing)) {
      return 0;
    }

    // 2. Ask whether to install the root lock screen helper.
    const bool install_helper = show_alert(
                                  NSAlertStyleInformational,
                                  @"Installer l'assistant d'écran verrouillé ?",
                                  @"Cet assistant tourne en root et sert uniquement à afficher l'écran verrouillé du Mac dans Moonlight : il ne fait que capturer l'écran. "
                                  "macOS peut demander l'autorisation Enregistrement de l'écran pour lumen_lock_helper.",
                                  @"Installer",
                                  @"Ne pas installer"
                                ) == NSAlertFirstButtonReturn;

    // 3. Quit running Lumax if requested.
    if (running.count > 0 && opts.quit_running && !terminate_running_lumax(running)) {
      return 0;
    }

    // 4. Copy Lumax.app into /Applications and set up or remove the lock screen helper.
    if (!copy_bundle_to_applications(source_path, target_path, install_helper)) {
      return 1;
    }

    // 5. Reset the permissions macOS kept for the previous build, so the new one is asked afresh.
    if (opts.reset_permissions) {
      NSString *const bundle_id = [NSBundle bundleWithPath:target_path].bundleIdentifier;
      if (bundle_id.length > 0) {
        run_task(@"/usr/bin/tccutil", @[@"reset", @"All", bundle_id]);
      }
    }

    // 6. Launch Lumax if requested.
    if (opts.launch_after) {
      launch_installed_app(target_path);
    }

    // 7. Delete the .dmg file if requested.
    if (dmg_path != nil && opts.delete_dmg) {
      delete_dmg_file(dmg_path);
    }

    // 8. Detach/eject the mounted DMG once this process exits.
    schedule_volume_eject(mount_root);
  }
  return 0;
}

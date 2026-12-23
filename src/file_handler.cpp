/**
 * @file file_handler.cpp
 * @brief Definitions for file handling functions.
 */

// standard includes
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <mutex>

// platform includes
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// local includes
#include "file_handler.h"
#include "logging.h"

namespace file_handler {
  /**
   * @brief Create a file only its owner can read, or check that an existing one can be written.
   * @param path The path of the file.
   * @return `true` when the file is there and writable.
   */
  static bool create_private_file(const std::filesystem::path &path) {
    const int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR);
    return fd >= 0 && close(fd) == 0;
  }

  std::string get_parent_directory(const std::string &path) {
    // remove any trailing path separators
    std::string trimmed_path = path;
    while (!trimmed_path.empty() && trimmed_path.back() == '/') {
      trimmed_path.pop_back();
    }

    std::filesystem::path p(trimmed_path);
    return p.parent_path().string();
  }

  bool make_directory(const std::string &path) {
    // first, check if the directory already exists
    if (std::filesystem::exists(path)) {
      return true;
    }

    return std::filesystem::create_directories(path);
  }

  std::string read_file(const char *path) {
    if (!std::filesystem::exists(path)) {
      BOOST_LOG(debug) << "Missing file: " << path;
      return {};
    }

    std::ifstream in(path);
    return std::string {(std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>()};
  }

  int write_file(const char *path, const std::string_view &contents, bool owner_only) {
    static std::mutex write_mutex;  // the temporary name is shared
    const std::scoped_lock lock {write_mutex};

    // A file saved with sudo must stay readable by the account the app runs as.
    owner_only = owner_only && std::getenv("SUDO_UID") == nullptr;

    std::error_code ec;
    std::filesystem::path target {path};
    std::filesystem::path tmp;

    // Replace an existing file in one step, so a full disk or a kill mid-write cannot lose it.
    // Another account's file is written in place, because replacing it would change its owner.
    struct stat existing {};

    if (stat(path, &existing) == 0 && S_ISREG(existing.st_mode) && existing.st_uid == geteuid() && access(path, W_OK) == 0) {
      target = std::filesystem::canonical(target, ec);  // a symlinked config stays a symlink
      tmp = target;
      tmp += ".tmp";
      if (!create_private_file(tmp)) {
        tmp.clear();  // folder not writable: write in place
      }
    } else if (owner_only) {
      create_private_file(target);
    }

    const auto &output = tmp.empty() ? target : tmp;
    std::ofstream out(output);
    if (!out.is_open()) {
      return -1;
    }

    // Set the mode before the contents, so they are never readable by others.
    if (owner_only) {
      std::filesystem::permissions(output, std::filesystem::perms::owner_read | std::filesystem::perms::owner_write, ec);
    } else if (!tmp.empty()) {
      std::filesystem::permissions(tmp, static_cast<std::filesystem::perms>(existing.st_mode & 07777), ec);
    }

    out << contents;
    out.close();

    bool saved = !out.fail();
    if (!tmp.empty()) {
      if (saved) {
        std::filesystem::rename(tmp, target, ec);
        saved = !ec;
      }
      if (!saved) {
        std::filesystem::remove(tmp, ec);
      }
    }
    return saved ? 0 : -1;
  }
}  // namespace file_handler

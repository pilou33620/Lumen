/**
 * @file tests/unit/test_httpcommon.cpp
 * @brief Test src/httpcommon.*.
 */
// test includes
#include "../tests_common.h"

// standard includes
#include <filesystem>
#include <fstream>

// lib includes
#include <curl/curl.h>

// local includes
#include <src/file_handler.h>
#include <src/httpcommon.h>

TEST(SaveUserCredsTest, CredentialsAreOnlyReadableByTheirOwner) {
  const auto file = std::filesystem::path {SUNSHINE_TEST_BIN_DIR} / "save_user_creds_test.json";
  constexpr auto owner_only = std::filesystem::perms::owner_read | std::filesystem::perms::owner_write;
  std::filesystem::remove(file);

  // New file.
  ASSERT_EQ(http::save_user_creds(file.string(), "user", "password"), 0);
  EXPECT_EQ(std::filesystem::status(file).permissions(), owner_only);

  // File left readable by everyone by an older version.
  std::ofstream(file, std::ios::trunc) << R"({"other": "kept"})";
  std::filesystem::permissions(file, owner_only | std::filesystem::perms::group_read | std::filesystem::perms::others_read);
  ASSERT_EQ(http::save_user_creds(file.string(), "user", "password"), 0);
  EXPECT_EQ(std::filesystem::status(file).permissions(), owner_only);
  EXPECT_TRUE(file_handler::read_file(file.c_str()).contains("kept"));
  EXPECT_FALSE(std::filesystem::exists(file.string() + ".tmp"));

  std::filesystem::remove(file);
}

TEST(SaveUserCredsTest, WriteFailureIsReported) {
  EXPECT_NE(http::save_user_creds("missing-folder/creds.json", "user", "password"), 0);
}

struct UrlEscapeTest: BaseTest, testing::WithParamInterface<std::tuple<std::string, std::string>> {};

TEST_P(UrlEscapeTest, Run) {
  const auto &[input, expected] = GetParam();
  ASSERT_EQ(http::url_escape(input), expected);
}

INSTANTIATE_TEST_SUITE_P(
  UrlEscapeTests,
  UrlEscapeTest,
  testing::Values(
    std::make_tuple("igdb_0123456789", "igdb_0123456789"),
    std::make_tuple("../../../", "..%2F..%2F..%2F"),
    std::make_tuple("..*\\", "..%2A%5C")
  )
);

struct UrlGetHostTest: BaseTest, testing::WithParamInterface<std::tuple<std::string, std::string>> {};

TEST_P(UrlGetHostTest, Run) {
  const auto &[input, expected] = GetParam();
  ASSERT_EQ(http::url_get_host(input), expected);
}

INSTANTIATE_TEST_SUITE_P(
  UrlGetHostTests,
  UrlGetHostTest,
  testing::Values(
    std::make_tuple("https://images.igdb.com/example.txt", "images.igdb.com"),
    std::make_tuple("http://localhost:8080", "localhost"),
    std::make_tuple("nonsense!!}{::", "")
  )
);

struct DownloadFileTest: BaseTest, testing::WithParamInterface<std::tuple<std::string, std::string>> {};

TEST_P(DownloadFileTest, Run) {
  const auto &[url, filename] = GetParam();
  const std::string test_dir = platf::appdata().string() + "/tests/";
  std::string path = test_dir + filename;
  ASSERT_TRUE(http::download_file(url, path, CURL_SSLVERSION_TLSv1_0));
}

#ifdef SUNSHINE_BUILD_FLATPAK
// requires running `npm run serve` prior to running the tests
constexpr const char *URL_1 = "http://0.0.0.0:3000/hello.txt";
constexpr const char *URL_2 = "http://0.0.0.0:3000/hello-redirect.txt";
#else
constexpr const char *URL_1 = "https://httpbin.org/base64/aGVsbG8h";
constexpr const char *URL_2 = "https://httpbin.org/redirect-to?url=/base64/aGVsbG8h";
#endif

INSTANTIATE_TEST_SUITE_P(
  DownloadFileTests,
  DownloadFileTest,
  testing::Values(
    std::make_tuple(URL_1, "hello.txt"),
    std::make_tuple(URL_2, "hello-redirect.txt")
  )
);

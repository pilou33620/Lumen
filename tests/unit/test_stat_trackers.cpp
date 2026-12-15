/**
 * @file tests/unit/test_stat_trackers.cpp
 * @brief Tests for streaming statistic tracking.
 */

// test includes
#include "../tests_common.h"

// standard includes
#include <chrono>
#include <optional>
#include <string>
#include <thread>
#include <vector>

// local includes
#include <src/stat_trackers.h>

TEST(StatTrackersFormatTests, OneDigitAfterDecimal) {
  auto fmt = stat_trackers::one_digit_after_decimal();
  const std::string result = (fmt % 12.34).str();
  EXPECT_EQ(result, "12.3");
}

TEST(StatTrackersFormatTests, OneDigitAfterDecimalRoundsUp) {
  auto fmt = stat_trackers::one_digit_after_decimal();
  const std::string result = (fmt % 3.95).str();
  EXPECT_EQ(result, "4.0");
}

TEST(StatTrackersFormatTests, OneDigitAfterDecimalZero) {
  auto fmt = stat_trackers::one_digit_after_decimal();
  const std::string result = (fmt % 0.0).str();
  EXPECT_EQ(result, "0.0");
}

TEST(StatTrackersFormatTests, TwoDigitsAfterDecimal) {
  auto fmt = stat_trackers::two_digits_after_decimal();
  const std::string result = (fmt % 12.34).str();
  EXPECT_EQ(result, "12.34");
}

TEST(StatTrackersFormatTests, TwoDigitsAfterDecimalRoundsUp) {
  auto fmt = stat_trackers::two_digits_after_decimal();
  const std::string result = (fmt % 3.999).str();
  EXPECT_EQ(result, "4.00");
}

TEST(StatTrackersFormatTests, TwoDigitsAfterDecimalZero) {
  auto fmt = stat_trackers::two_digits_after_decimal();
  const std::string result = (fmt % 0.0).str();
  EXPECT_EQ(result, "0.00");
}

TEST(StatTrackersFormatTests, TwoDigitsAfterDecimalNegative) {
  auto fmt = stat_trackers::two_digits_after_decimal();
  const std::string result = (fmt % -1.5).str();
  EXPECT_EQ(result, "-1.50");
}

TEST(StatTrackersMinMaxAvgTests, CallbackNotCalledBeforeInterval) {
  stat_trackers::min_max_avg_tracker<int> tracker;

  bool callback_called = false;
  const auto callback = [&callback_called](int, int, double) {
    callback_called = true;
  };

  tracker.collect_and_callback_on_interval(10, callback, std::chrono::seconds(60));
  EXPECT_FALSE(callback_called);

  tracker.collect_and_callback_on_interval(20, callback, std::chrono::seconds(60));
  EXPECT_FALSE(callback_called);
}

TEST(StatTrackersMinMaxAvgTests, CallbackCalledAfterInterval) {
  stat_trackers::min_max_avg_tracker<int> tracker;

  int result_min = 0;
  int result_max = 0;
  double result_avg = 0;
  bool callback_called = false;

  const auto callback = [&result_min, &result_max, &result_avg, &callback_called](int stat_min, int stat_max, double stat_avg) {
    result_min = stat_min;
    result_max = stat_max;
    result_avg = stat_avg;
    callback_called = true;
  };

  constexpr auto interval = std::chrono::seconds(0);

  tracker.collect_and_callback_on_interval(10, callback, interval);
  EXPECT_FALSE(callback_called);

  std::this_thread::sleep_for(std::chrono::milliseconds(5));

  tracker.collect_and_callback_on_interval(20, callback, interval);
  EXPECT_TRUE(callback_called);

  // The callback reports the completed batch, excluding the triggering sample.
  EXPECT_EQ(result_min, 10);
  EXPECT_EQ(result_max, 10);
  EXPECT_DOUBLE_EQ(result_avg, 10.0);
}

TEST(StatTrackersMinMaxAvgTests, ResetClearsState) {
  stat_trackers::min_max_avg_tracker<int> tracker;

  bool callback_called = false;
  const auto callback = [&callback_called](int, int, double) {
    callback_called = true;
  };

  tracker.collect_and_callback_on_interval(100, callback, std::chrono::seconds(60));
  tracker.reset();

  tracker.collect_and_callback_on_interval(50, callback, std::chrono::seconds(0));
  EXPECT_FALSE(callback_called);
}

TEST(StatTrackersMinMaxAvgTests, MultipleValuesInBatch) {
  stat_trackers::min_max_avg_tracker<int> tracker;

  int result_min = 0;
  int result_max = 0;
  double result_avg = 0;
  bool callback_called = false;

  const auto callback = [&result_min, &result_max, &result_avg, &callback_called](int stat_min, int stat_max, double stat_avg) {
    result_min = stat_min;
    result_max = stat_max;
    result_avg = stat_avg;
    callback_called = true;
  };

  constexpr auto interval = std::chrono::seconds(0);

  tracker.collect_and_callback_on_interval(3, callback, std::chrono::seconds(60));
  tracker.collect_and_callback_on_interval(7, callback, std::chrono::seconds(60));
  tracker.collect_and_callback_on_interval(5, callback, std::chrono::seconds(60));

  EXPECT_FALSE(callback_called);

  std::this_thread::sleep_for(std::chrono::milliseconds(5));
  tracker.collect_and_callback_on_interval(100, callback, interval);

  EXPECT_TRUE(callback_called);
  EXPECT_EQ(result_min, 3);
  EXPECT_EQ(result_max, 7);
  EXPECT_DOUBLE_EQ(result_avg, 5.0);
}

TEST(StatTrackersMinMaxAvgTests, TracksNegativeDoubleValues) {
  stat_trackers::min_max_avg_tracker<double> tracker;

  double result_min = 0;
  double result_max = 0;
  double result_avg = 0;
  bool callback_called = false;

  const auto callback = [&result_min, &result_max, &result_avg, &callback_called](double stat_min, double stat_max, double stat_avg) {
    result_min = stat_min;
    result_max = stat_max;
    result_avg = stat_avg;
    callback_called = true;
  };

  tracker.collect_and_callback_on_interval(-3.5, callback, std::chrono::seconds(60));
  tracker.collect_and_callback_on_interval(-2.5, callback, std::chrono::seconds(60));
  tracker.collect_and_callback_on_interval(-1.5, callback, std::chrono::seconds(60));

  EXPECT_FALSE(callback_called);

  std::this_thread::sleep_for(std::chrono::milliseconds(5));
  tracker.collect_and_callback_on_interval(0.0, callback, std::chrono::seconds(0));

  EXPECT_TRUE(callback_called);
  EXPECT_DOUBLE_EQ(result_min, -3.5);
  EXPECT_DOUBLE_EQ(result_max, -1.5);
  EXPECT_DOUBLE_EQ(result_avg, -2.5);
}

TEST(StatTrackersPercentileTests, EmptyIsZero) {
  EXPECT_DOUBLE_EQ(stat_trackers::percentile({}, 50), 0.0);
}

TEST(StatTrackersPercentileTests, NearestRank) {
  const std::vector<double> sorted {1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
  EXPECT_DOUBLE_EQ(stat_trackers::percentile(sorted, 0), 1.0);
  EXPECT_DOUBLE_EQ(stat_trackers::percentile(sorted, 50), 5.0);
  EXPECT_DOUBLE_EQ(stat_trackers::percentile(sorted, 95), 10.0);
  EXPECT_DOUBLE_EQ(stat_trackers::percentile(sorted, 100), 10.0);
}

TEST(StatTrackersIntervalTests, SummarizeEmpty) {
  const auto summary = stat_trackers::summarize_intervals({}, 12.5);
  EXPECT_EQ(summary.count, 0u);
  EXPECT_EQ(summary.late, 0u);
  EXPECT_DOUBLE_EQ(summary.max, 0.0);
}

TEST(StatTrackersIntervalTests, SummarizeOneLongFrame) {
  // 99 frames on time at 120 Hz and one hitch: the average hides it, p99 and max show it.
  std::vector<double> samples(99, 8.33);
  samples.insert(samples.begin() + 40, 25.0);
  const auto summary = stat_trackers::summarize_intervals(samples, 12.5);
  EXPECT_EQ(summary.count, 100u);
  EXPECT_EQ(summary.late, 1u);
  EXPECT_DOUBLE_EQ(summary.p50, 8.33);
  EXPECT_DOUBLE_EQ(summary.p95, 8.33);
  EXPECT_DOUBLE_EQ(summary.p99, 8.33);
  EXPECT_DOUBLE_EQ(summary.max, 25.0);
}

TEST(StatTrackersIntervalTests, LateIsStrictlyAboveThreshold) {
  const auto summary = stat_trackers::summarize_intervals({12.5, 12.6}, 12.5);
  EXPECT_EQ(summary.late, 1u);
}

TEST(StatTrackersIntervalTests, TrackerReportsFinishedPeriod) {
  stat_trackers::interval_jitter_tracker tracker;
  std::optional<stat_trackers::interval_summary_t> reported;
  const auto callback = [&reported](const stat_trackers::interval_summary_t &summary) {
    reported = summary;
  };

  tracker.collect_and_callback_on_interval(8.0, 12.5, callback, std::chrono::seconds(0));
  tracker.collect_and_callback_on_interval(20.0, 12.5, callback, std::chrono::seconds(60));
  EXPECT_FALSE(reported);

  std::this_thread::sleep_for(std::chrono::milliseconds(5));
  tracker.collect_and_callback_on_interval(9.0, 12.5, callback, std::chrono::seconds(0));
  ASSERT_TRUE(reported);
  // The triggering sample starts the next period.
  EXPECT_EQ(reported->count, 2u);
  EXPECT_EQ(reported->late, 1u);
  EXPECT_DOUBLE_EQ(reported->max, 20.0);

  reported.reset();
  std::this_thread::sleep_for(std::chrono::milliseconds(5));
  tracker.collect_and_callback_on_interval(9.0, 12.5, callback, std::chrono::seconds(0));
  ASSERT_TRUE(reported);
  EXPECT_EQ(reported->count, 1u);
}

TEST(StatTrackersIntervalTests, ResetDropsSamples) {
  stat_trackers::interval_jitter_tracker tracker;
  bool called = false;
  const auto callback = [&called](const stat_trackers::interval_summary_t &) {
    called = true;
  };

  tracker.collect_and_callback_on_interval(8.0, 12.5, callback, std::chrono::seconds(0));
  tracker.reset();
  std::this_thread::sleep_for(std::chrono::milliseconds(5));
  tracker.collect_and_callback_on_interval(8.0, 12.5, callback, std::chrono::seconds(0));
  EXPECT_FALSE(called);
}

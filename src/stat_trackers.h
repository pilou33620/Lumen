/**
 * @file src/stat_trackers.h
 * @brief Declarations for streaming statistic tracking.
 */
#pragma once

// standard includes
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <functional>
#include <limits>
#include <utility>
#include <vector>

// lib includes
#include <boost/format.hpp>

namespace stat_trackers {

  /**
   * @brief Create a formatter for values with one digit after the decimal point.
   *
   * @return Boost format configured for one fractional digit.
   */
  boost::format one_digit_after_decimal();

  /**
   * @brief Create a formatter for values with two digits after the decimal point.
   *
   * @return Boost format configured for two fractional digits.
   */
  boost::format two_digits_after_decimal();

  /**
   * @brief Accumulates minimum, maximum, and average values between periodic callbacks.
   */
  template<typename T>
  class min_max_avg_tracker {
  public:
    /**
     * @brief Callback invoked with the minimum, maximum, and average for one interval.
     */
    using callback_function = std::function<void(T stat_min, T stat_max, double stat_avg)>;

    /**
     * @brief Add one statistic sample and invoke the callback when the interval elapses.
     *
     * @param stat Statistic value used to update the tracker.
     * @param callback Callback invoked with the calculated statistic.
     * @param interval_in_seconds Minimum time between callback invocations.
     */
    void collect_and_callback_on_interval(T stat, const callback_function &callback, std::chrono::seconds interval_in_seconds) {
      if (data.calls == 0) {
        data.last_callback_time = std::chrono::steady_clock::now();
      } else if (std::chrono::steady_clock::now() > data.last_callback_time + interval_in_seconds) {
        callback(data.stat_min, data.stat_max, data.stat_total / data.calls);
        data = {};
      }
      data.stat_min = std::min(data.stat_min, stat);
      data.stat_max = std::max(data.stat_max, stat);
      data.stat_total += stat;
      data.calls += 1;
    }

    /**
     * @brief Reset the object to its initial empty state.
     */
    void reset() {
      data = {};
    }

  private:
    struct {
      std::chrono::steady_clock::time_point last_callback_time = std::chrono::steady_clock::now();
      T stat_min = std::numeric_limits<T>::max();
      T stat_max = std::numeric_limits<T>::lowest();
      double stat_total = 0;
      uint32_t calls = 0;
    } data;
  };

  /**
   * @brief Nearest-rank percentile of samples sorted in ascending order.
   *
   * @param sorted Samples sorted in ascending order.
   * @param percent Percentile to read, from 0 to 100.
   * @return The sample at that rank, or 0 when there are no samples.
   */
  double percentile(const std::vector<double> &sorted, double percent);

  /**
   * @brief Spread of frame intervals over one reporting period.
   */
  struct interval_summary_t {
    double p50;  ///< Median interval in milliseconds.
    double p95;  ///< 95th percentile interval in milliseconds.
    double p99;  ///< 99th percentile interval in milliseconds.
    double max;  ///< Longest interval in milliseconds.
    std::size_t late;  ///< Intervals longer than the late threshold.
    std::size_t count;  ///< Intervals in the period.
  };

  /**
   * @brief Summarize interval samples into percentiles and a late count.
   *
   * @param samples Intervals in milliseconds, in any order.
   * @param late_ms Intervals strictly above this are counted as late.
   * @return The summary, all zero when there are no samples.
   */
  interval_summary_t summarize_intervals(std::vector<double> samples, double late_ms);

  /**
   * @brief Collects frame-to-frame intervals and reports their percentiles once per period.
   *
   * Average and maximum hide what a player feels: one long frame among a hundred short ones.
   * Percentiles show it, which is why this keeps every sample of the period instead of a running sum.
   */
  class interval_jitter_tracker {
  public:
    /**
     * @brief Callback invoked with the summary of one finished period.
     */
    using callback_function = std::function<void(const interval_summary_t &summary)>;

    /**
     * @brief Add one interval and invoke the callback with the previous period when it has elapsed.
     *
     * @param interval_ms Interval between two frames in milliseconds.
     * @param late_ms Intervals strictly above this are counted as late.
     * @param callback Callback invoked with the summary of the finished period.
     * @param interval_in_seconds Minimum time between callback invocations.
     */
    void collect_and_callback_on_interval(double interval_ms, double late_ms, const callback_function &callback, std::chrono::seconds interval_in_seconds) {
      const auto now = std::chrono::steady_clock::now();
      if (samples.empty()) {
        last_callback_time = now;
      } else if (now > last_callback_time + interval_in_seconds) {
        callback(summarize_intervals(std::move(samples), late_ms));
        samples.clear();
        last_callback_time = now;
      }
      samples.push_back(interval_ms);
    }

    /**
     * @brief Reset the object to its initial empty state.
     */
    void reset() {
      samples.clear();
    }

  private:
    std::vector<double> samples;
    std::chrono::steady_clock::time_point last_callback_time = std::chrono::steady_clock::now();
  };

}  // namespace stat_trackers

/**
 * @file src/stat_trackers.cpp
 * @brief Definitions for streaming statistic tracking.
 */
// local includes
#include "stat_trackers.h"

// standard includes
#include <algorithm>
#include <cmath>

namespace stat_trackers {

  /**
   * @brief Create a Boost formatter with one fractional digit.
   */
  boost::format one_digit_after_decimal() {
    return boost::format("%1$.1f");
  }

  /**
   * @brief Create a Boost formatter with two fractional digits.
   */
  boost::format two_digits_after_decimal() {
    return boost::format("%1$.2f");
  }

  /**
   * @brief Read the nearest-rank percentile of sorted samples.
   */
  double percentile(const std::vector<double> &sorted, double percent) {
    if (sorted.empty()) {
      return 0;
    }
    const auto rank = static_cast<std::size_t>(std::ceil(percent / 100.0 * sorted.size()));
    return sorted[std::clamp<std::size_t>(rank, 1, sorted.size()) - 1];
  }

  /**
   * @brief Sort the samples and read their percentiles and late count.
   */
  interval_summary_t summarize_intervals(std::vector<double> samples, double late_ms) {
    std::ranges::sort(samples);
    return {
      percentile(samples, 50),
      percentile(samples, 95),
      percentile(samples, 99),
      samples.empty() ? 0 : samples.back(),
      static_cast<std::size_t>(std::ranges::count_if(samples, [late_ms](double v) {
        return v > late_ms;
      })),
      samples.size(),
    };
  }

}  // namespace stat_trackers

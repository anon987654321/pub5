# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/operator/check_regression"

class TestCheckRegression < Minitest::Test
  Result = Struct.new(:stage, :state, :body, keyword_init: true)

  def failed(stage, *lines) = Result.new(stage:, state: "failed", body: lines)
  def green(stage) = Result.new(stage:, state: "ok", body: [])

  def baseline(*results) = Operator::CheckRegression.snapshot(results)
  def regressions(base, *now) = Operator::CheckRegression.new(base).regressions(now)

  def test_a_standing_failure_that_is_unchanged_is_not_a_regression
    line = "measure0: spine.core_files 9 / 7 OVER +2 (MASTER/data/spine.yml)"
    base = baseline(failed("ratchets", line))

    assert_empty regressions(base, failed("ratchets", line))
  end

  def test_a_standing_failure_that_shrinks_is_not_a_regression
    base = baseline(failed("ratchets", "measure0: spine.core_files 9 / 7 OVER +2"))

    assert_empty regressions(base, failed("ratchets", "measure0: spine.core_files 8 / 7 OVER +1"))
  end

  def test_a_standing_over_count_that_grows_is_a_regression
    base = baseline(failed("ratchets", "measure0: spine.core_files 9 / 7 OVER +2"))
    found = regressions(base, failed("ratchets", "measure0: spine.core_files 10 / 7 OVER +3"))

    assert_equal 1, found.size
    assert_match(/grew/, found.first)
  end

  def test_a_new_failing_line_is_a_regression
    base = baseline(failed("ratchets", "measure0: spine.core_files 9 / 7 OVER +2"))
    found = regressions(base, failed("ratchets", "measure0: spine.core_files 9 / 7 OVER +2", "measure0: namespace 3 / 2 OVER +1"))

    assert_equal 1, found.size
    assert_match(/new/, found.first)
  end

  def test_a_stage_that_was_green_and_now_fails_is_a_regression
    base = baseline(green("lexical"), failed("ratchets", "x OVER +1"))
    found = regressions(base, failed("lexical", "law0: violation in a.rb"), failed("ratchets", "x OVER +1"))

    assert_equal ["lexical was green and now fails"], found
  end

  def test_ansi_colour_does_not_make_a_line_look_new
    base = baseline(failed("ratchets", "measure0: a 9 / 7 OVER +2"))

    assert_empty regressions(base, failed("ratchets", "\e[31mmeasure0: a 9 / 7 OVER +2\e[0m"))
  end

  def row(name, current, ceiling, direction: "down", blocking: true)
    delta = current - ceiling
    state = delta.positive? ? "OVER +#{delta}" : "SLACK #{delta}"
    "ratchet0: #{name}; current=#{current}; ceiling=#{ceiling}; state=#{state}; direction=#{direction}; blocking=#{blocking}; policy=required"
  end

  def test_current_ratchets_compare_deviation_in_both_directions
    base = baseline(failed("ratchets", row("coverage", 90, 95, direction: "up"), row("count", 10, 8)))
    assert_empty regressions(base, failed("ratchets", row("coverage", 92, 95, direction: "up"), row("count", 9, 8)))
    assert_equal 2, regressions(base, failed("ratchets", row("coverage", 89, 95, direction: "up"), row("count", 11, 8))).size
  end

  def test_current_ratchets_ignore_advisory_movement_but_not_new_required_failures
    base = baseline(failed("ratchets", row("name2", 9, 7), row("growth", 11, 10, blocking: false)))
    assert_empty regressions(base, failed("ratchets", row("name2", 9, 7), row("growth", 999, 10, blocking: false)))
    assert_equal 1, regressions(base, failed("ratchets", row("name3", 9, 7))).size
    assert_equal 1, regressions(base, failed("ratchets", row("name2", 9, 8))).size
  end

  def test_partial_baseline_preserves_only_measured_numeric_failures
    measured = row("required", 9, 7)
    missing = "ratchet0: audit; current=?; ceiling=-; state=unreadable; direction=down; blocking=true; note=INCONCLUSIVE"
    base = baseline(Result.new(stage: "ratchets", state: "skipped", body: [measured, missing]))
    assert_equal [measured], base.fetch("ratchets")
    assert_empty regressions(base, failed("ratchets", row("required", 8, 7)))
    assert_equal 1, regressions(base, failed("ratchets", missing)).size
    assert_equal 1, regressions(base, failed("ratchets", row("audit", 2, 1))).size
  end

  def test_unreadable_or_empty_failure_is_never_a_standing_numeric_failure
    unreadable = "ratchet0: audit; current=?; ceiling=7; state=unreadable; direction=down; blocking=true"
    assert_equal 1, regressions(baseline(failed("ratchets", unreadable)), failed("ratchets", unreadable)).size
    assert_equal 1, regressions(baseline(failed("suites")), failed("suites")).size
  end

  def test_aggregate_ratchet_summary_does_not_create_a_second_failure
    before = row("law_audit.blind", 9, 7)
    base = baseline(failed("ratchets", before, "measure: 1 blocking, 2 advisory deviations; 12 at recorded value; blocking: law_audit.blind"))
    assert_equal [before], base.fetch("ratchets")
    assert_empty regressions(base, failed("ratchets", row("law_audit.blind", 8, 7),
                                          "measure: 1 blocking, 4 advisory deviations; 10 at recorded value; blocking: law_audit.blind"))
  end

  def test_fixed_ratchet_slack_and_large_integer_changes_remain_comparable
    base = baseline(failed("ratchets", row("fixed", 7, 9, direction: "fixed"),
                           row("large", 9007199254740993, 9007199254740992)))
    assert_equal 2, regressions(base, failed("ratchets", row("fixed", 6, 9, direction: "fixed"),
                                            row("large", 9007199254740994, 9007199254740992))).size
  end

  def test_malformed_cached_baseline_cannot_excuse_failure
    assert_equal 1, regressions({ "ratchets" => {} }, failed("ratchets", row("required", 8, 7))).size
  end

  def test_numeric_identifiers_in_generic_failures_are_not_collapsed
    base = baseline(failed("suites", "test_12 failed"))
    assert_equal 1, regressions(base, failed("suites", "test_13 failed")).size
  end

  DRIFT = "layout_snapshot: brgen/core/mobile drifted from MASTER/checks/data/layout_snapshots/brgen-core-mobile.json - " \
          "hierarchy %d, density %d, reflow %d, style %d - hierarchy: h1/body ratio %s"

  def drift(h, d, r, s, ratio = "1.29 -> 2.00") = format(DRIFT, h, d, r, s, ratio)

  def test_a_surface_that_drifts_further_is_a_regression
    base = baseline(failed("layout_snapshot", drift(5, 9, 15, 43)))
    found = regressions(base, failed("layout_snapshot", drift(6, 9, 15, 43)))

    assert_equal 1, found.size
    assert_match(/grew/, found.first)
  end

  def test_a_surface_that_drifts_less_or_the_same_is_not
    base = baseline(failed("layout_snapshot", drift(5, 9, 15, 43)))

    assert_empty regressions(base, failed("layout_snapshot", drift(5, 9, 15, 43)))
    assert_empty regressions(base, failed("layout_snapshot", drift(4, 9, 14, 40)))
  end

  def test_a_drift_is_matched_by_its_surface_not_by_its_detail_text
    base = baseline(failed("layout_snapshot", drift(5, 9, 15, 43, "1.29 -> 2.00")))

    assert_empty regressions(base, failed("layout_snapshot", drift(5, 9, 15, 43, "1.31 -> 1.98; primary action moved")))
  end
end

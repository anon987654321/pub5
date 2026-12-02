# frozen_string_literal: true

require_relative "test_helper"
require "operator/stall_watch"
require "tmpdir"

class TestStallWatch < Minitest::Test
  STALLED = "fix0: STALLED pass 1 phase scan + stream fixes for %dm, 0 files attempted\n"

  def test_the_longest_reported_stall_counts
    log = (STALLED % 3) + (STALLED % 12) + (STALLED % 11)
    assert_equal 720, Operator::StallWatch.stalled_seconds(log)
  end

  def test_a_healthy_log_never_aborts
    refute Operator::StallWatch.abort?("fix0: pass 1/8 files 40/1651 fixes 3 ok\n")
  end

  def test_newer_pulse_supersedes_a_stale_stall
    old = STALLED % 14
    healthy = "fix0: pass 2/8 files 40/1651 fixes 3 ok\n"
    machine = "fix0 phase=stream fixed=0 failed=0 rejected=0 lane=none elapsed=900\n"

    refute Operator::StallWatch.abort?(old + healthy, env: {})
    assert Operator::StallWatch.abort?(healthy + old + machine, env: {})
    refute Operator::StallWatch.abort?(old + (STALLED % 3), env: {})
  end

  def test_advisory_stalls_do_not_terminate_the_process_group
    ["council (1 of 5 personas answered)", "opportunity", "wish"].each do |phase|
      line = "fix0: STALLED pass 1 phase #{phase} for 14m, 0 files attempted\n"
      refute Operator::StallWatch.abort?(line, env: {}), phase
    end
  end

  def test_abort_waits_for_the_limit
    refute Operator::StallWatch.abort?(STALLED % 9, env: {})
    assert Operator::StallWatch.abort?(STALLED % 10, env: {})
  end

  def test_the_limit_is_configurable_and_a_bad_value_falls_back
    assert Operator::StallWatch.abort?(STALLED % 2, env: { "MASTER_FIX_ABORT_S" => "60" })
    assert_equal 600, Operator::StallWatch.limit({ "MASTER_FIX_ABORT_S" => "soon" })
    assert_equal 600, Operator::StallWatch.limit({ "MASTER_FIX_ABORT_S" => "0" })
    assert_equal 600, Operator::StallWatch.limit({ "MASTER_FIX_ABORT_S" => "-1" })
  end

  def test_external_heartbeat_requires_fresh_owned_receipts
    Dir.mktmpdir do |dir|
      now = 0.0
      wall = 1000.0
      path = File.join(dir, "pulse.json")
      observer = Operator::StallWatch::Heartbeat.new(
        pid: 42, target: "RAILS", root: dir, started_at: wall,
        clock: -> { now }, wall: -> { wall + now }, limit: 10
      )
      pulse = { pid: 42, host: Socket.gethostname, target: "RAILS", started_at: wall, updated_at: wall }

      assert_nil observer.failure
      now = 5.0
      File.write(path, JSON.generate(pulse.merge(pid: 43, updated_at: wall + now)))
      observer.observe(path)
      now = 10.0
      assert_match(/transition_missing/, observer.failure)

      File.write(path, JSON.generate(pulse.merge(updated_at: wall + now)))
      observer.observe(path)
      assert_nil observer.failure
      now = 15.0
      observer.observe(path)
      now = 20.0
      assert_equal "heartbeat stopped advancing", observer.failure

      File.write(path, JSON.generate(pulse.merge(target: "MASTER", updated_at: wall + now)))
      observer.observe(path)
      assert_equal "heartbeat stopped advancing", observer.failure
      File.write(path, JSON.generate(pulse.merge(updated_at: wall + now)))
      observer.observe(path)
      assert_nil observer.failure
    end
  end

  def test_delayed_receipts_do_not_renew_the_full_liveness_window
    Dir.mktmpdir do |dir|
      now = 0.0
      wall = 1000.0
      path = File.join(dir, "pulse.json")
      observer = Operator::StallWatch::Heartbeat.new(
        pid: 42, target: "RAILS", root: dir, started_at: wall,
        clock: -> { now }, wall: -> { wall + now }, limit: 10
      )
      pulse = { pid: 42, host: Socket.gethostname, target: "RAILS", started_at: wall }

      now = 12.0
      File.write(path, JSON.generate(pulse.merge(updated_at: wall + 1)))
      observer.observe(path)
      assert_match(/transition_missing/, observer.failure)

      File.write(path, JSON.generate(pulse.merge(updated_at: wall + 5)))
      observer.observe(path)
      assert_nil observer.failure
      now = 15.0
      assert_equal "heartbeat stopped advancing", observer.failure

      File.write(path, JSON.generate(pulse.merge(started_at: wall + 14, updated_at: wall + 15)))
      observer.observe(path)
      assert_equal "heartbeat stopped advancing", observer.failure
    end
  end

  def test_delayed_phase_receipt_preserves_the_actual_phase_deadline
    Dir.mktmpdir do |dir|
      now = 8.0
      wall = 1000.0
      path = File.join(dir, "pulse.json")
      observer = Operator::StallWatch::Heartbeat.new(
        pid: 42, target: "RAILS", root: dir, started_at: wall,
        clock: -> { now }, wall: -> { wall + now }, limit: 10, phase_limit: 9
      )
      pulse = { pid: 42, host: Socket.gethostname, target: "RAILS", started_at: wall,
                updated_at: wall + 4, phase: "plan", phase_elapsed_s: 4 }
      File.write(path, JSON.generate(pulse))
      observer.observe(path)
      assert_nil observer.failure
      now = 9.0
      assert_match(/phase deadline exceeded: plan/, observer.failure)
    end
  end

  def test_advancing_heartbeat_does_not_extend_phase_deadline
    Dir.mktmpdir do |dir|
      now = 0.0
      wall = 1000.0
      path = File.join(dir, "pulse.json")
      observer = Operator::StallWatch::Heartbeat.new(
        pid: 42, target: "RAILS", root: dir, started_at: wall,
        clock: -> { now }, wall: -> { wall + now }, limit: 10, phase_limit: 20
      )
      pulse = { pid: 42, host: Socket.gethostname, target: "RAILS", started_at: wall,
                phase: "regression baseline", run_id: nil }

      [0, 5, 10, 15].each do |seconds|
        now = seconds.to_f
        File.write(path, JSON.generate(pulse.merge(updated_at: wall + now, phase_elapsed_s: now)))
        observer.observe(path)
        assert_nil observer.failure
      end

      now = 20.0
      File.write(path, JSON.generate(pulse.merge(updated_at: wall + now, phase_elapsed_s: 0)))
      observer.observe(path)
      assert_match(/phase deadline exceeded: regression baseline/, observer.failure)

      now = 21.0
      File.write(path, JSON.generate(pulse.merge(updated_at: wall + now, phase: "corpus collection", phase_elapsed_s: 0)))
      observer.observe(path)
      assert_nil observer.failure
    end
  end

  def test_phase_deadline_configuration_is_positive
    assert_equal 5400, Operator::StallWatch.phase_limit({})
    assert_equal 30, Operator::StallWatch.phase_limit("MASTER_FIX_PHASE_MAX_S" => "30")
    assert_equal 5400, Operator::StallWatch.phase_limit("MASTER_FIX_PHASE_MAX_S" => "0")
    assert_equal 5400, Operator::StallWatch.phase_limit("MASTER_FIX_PHASE_MAX_S" => "bad")
  end

  def test_read_only_without_a_budget_does_not_require_heartbeat
    now = 0.0
    observer = Operator::StallWatch::Heartbeat.new(
      pid: 42, target: "MASTER", root: Dir.pwd, started_at: 1000.0,
      clock: -> { now }, limit: 10, required: false
    )
    now = 60.0
    assert_nil observer.failure
  end

  def test_tail_reads_only_the_end_of_a_long_log
    Dir.mktmpdir do |dir|
      path = File.join(dir, "fix.log")
      File.write(path, ("old line\n" * 5000) + (STALLED % 14))
      text = Operator::StallWatch.tail(path, bytes: 200)
      assert_operator text.bytesize, :<=, 200
      assert Operator::StallWatch.abort?(text, env: {})
    end
    assert_equal "", Operator::StallWatch.tail("/nonexistent/fix.log")
  end

  # A RAILS run spent fifty-six minutes before its first repair and said nothing about it; the
  # next run opens with how long the last one took to get there.
  LOG = <<~LOG
    fix0: pass 0/60 source0 files 0/10 (0%) fixes 0 ok 0 failed elapsed = 240s (4m00s) eta unknown
    fix0: pass 0/60 source0 files 0/10 (0%) fixes 0 ok 0 failed elapsed = 600s (10m00s) eta unknown
    fix0: pass 0/60 reach0 files 0/10 (0%) fixes 0 ok 0 failed elapsed = 2000s (33m20s) eta unknown
    fix0: pass 1/60 fix0 phase fast fixes files 0/10 (0%) fixes 0 ok 0 failed elapsed = 3390s (56m30s) eta unknown
  LOG

  def test_the_plan_names_each_stage_once_and_when_repairs_began
    Dir.mktmpdir do |dir|
      log = File.join(dir, "fix-RAILS.log")
      File.write(log, LOG)

      line = Operator::RunPlan.line("RAILS", log)

      assert_includes line, "last RAILS run: source 4m, reach 33m; repairs began at 56m"
    end
  end

  def test_without_an_earlier_run_the_plan_says_so
    assert_match(/no earlier STUDIO run/, Operator::RunPlan.line("STUDIO", "/nonexistent/fix-STUDIO.log"))
  end
end

# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "json"
require_relative "../lib/fix/run_budget"

class TestFixRunBudget < Minitest::Test
  Budget = Master::Fix::RunBudget

  def setup
    @now = 0.0
    @lines = []
    @said = []
    @root = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@root, ".master"))
  end

  def teardown = FileUtils.remove_entry(@root)

  def budget(env = {}, max_passes: 10, beat_seconds: Budget::HEARTBEAT_SECONDS)
    Budget.new(root: @root, max_passes:, env:, clock: -> { @now }, wall: -> { Time.at(1000) },
               out: ->(line) { @lines << line }, say: ->(text) { @said << text }, beat_seconds:, poll_seconds: 0).start!
  end

  def cost(amount, tokens, ts: 1001)
    File.open(File.join(@root, ".master", "costs.jsonl"), "a") { |f| f.puts(JSON.generate(ts:, amount:, tokens:)) }
  end

  def test_boundary_line_carries_spend_tokens_stages_and_eta
    run = budget
    cost(0.5, 1200)
    cost(9.0, 99, ts: 10) # before this run
    run.note_output("scan0", "scanning")
    @now = 60.0
    run.note_output("fix0", "pass 1")
    @now = 120.0
    run.boundary(1)
    @now = 240.0
    run.boundary(3)

    assert_includes @lines.first, "spent $0.50 / $#{Budget::DEFAULT_MAX_COST}, 1200 tokens"
    assert_match(/scan0 60s/, @lines.first)
    assert_match(/ETA unknown/, @lines.first)
    assert_match(/ETA ~\d+m/, @lines[1])
  end

  def test_zero_repair_passes_use_a_read_only_heartbeat_label
    pulse = Master::Fix::RunPulse.new(max_passes: 0, clock: -> { @now }, load: -> { 0.0 })

    line = pulse.line(elapsed: 12.0, tokens: 0, eta: "ETA unknown")

    assert_match(/\Afix0: read-only\b/, line)
    refute_match(/pass 0\/0/, line)
  end

  def test_normal_heartbeat_keeps_progress_and_hides_machine_counters
    pulse = Master::Fix::RunPulse.new(max_passes: 8, clock: -> { @now }, load: -> { 0.5 })
    pulse.observe("fix_loop:pass_start", pass: 1, file_count: 10)

    line = Master::Trace::Dmesg.stub(:verbose?, false) do
      pulse.line(elapsed: 12, tokens: 1234, eta: "ETA ~2m")
    end
    assert_match(/pass 1\/8/, line)
    assert_includes line, "elapsed"
    refute_match(/tokens =|load 0\.5|tuples fused/, line)

    detailed = Master::Trace::Dmesg.stub(:verbose?, true) do
      pulse.line(elapsed: 12, tokens: 1234, eta: "ETA ~2m")
    end
    assert_includes detailed, "tokens = 1234"
    assert_includes detailed, "load 0.5"
  end

  def test_cost_limit_stops_with_a_named_reason
    run = budget({"MASTER_FIX_MAX_COST" => "1.0"})
    cost(1.5, 10)

    reason = run.boundary(2)

    assert_match(/MASTER_FIX_MAX_COST/, reason)
    assert_equal reason, @lines.last
  end

  def test_minutes_limit_stops
    run = budget({"MASTER_FIX_MAX_MINUTES" => "5"})
    @now = 400.0

    assert_match(/MASTER_FIX_MAX_MINUTES/, run.boundary(2))
  end

  def test_startup_disk_abort_is_exposed_as_a_stopping_reason
    resource = Object.new
    resource.define_singleton_method(:measure) { { values: { disk_free_gb: 0.1 } } }
    resource.define_singleton_method(:disk_critical?) { |_measurement| true }

    run = Budget.new(
      root: @root,
      max_passes: 3,
      clock: -> { @now },
      wall: -> { Time.at(1000) },
      out: ->(line) { @lines << line },
      say: ->(line) { @said << line },
      poll_seconds: 0,
      resource_budget: resource,
      killer: ->(_reason) {},
    ).start!

    assert_match(/disk pressure at 0.1 GB free/, run.stopping)
    assert @said.any? { |line| line.include?("ABORT") }
  end

  # An abort ends the process with TERM before the pipeline can clean up, so it puts the autofix's
  # uncommitted bytes back itself; another writer's later save to a written file stays.
  def test_an_abort_puts_back_the_autofix_writes_before_it_kills
    Master::Fix::AutofixGuard.reset!
    ours, theirs = autofixed_pair
    killed = []

    killable(killed).abort_run!("protected path changed: test/x.rb", force: true)

    assert_equal ["A = 1\n", "B = 9\n"], [File.read(ours), File.read(theirs)]
    assert_equal 1, killed.size
  ensure
    Master::Fix::AutofixGuard.reset!
  end

  def test_forced_abort_terminates_even_if_reporting_and_rollback_raise
    killed = []
    run = killable(killed)
    steps = []
    run.instance_variable_set(:@say, ->(_text) { raise IOError, "report failed" })
    run.define_singleton_method(:roll_back_open_pass) do
      steps << :rollback
      raise IOError, "rollback failed"
    end
    run.define_singleton_method(:discard_unproven_writes) { steps << :discard }

    assert_raises(IOError) { run.abort_run!("watchdog failed", force: true) }
    assert_equal [:rollback, :discard], steps
    assert_equal ["watchdog failed"], killed
    assert_equal :infrastructure, run.stop_category
  end

  # The MASTER abort of 2026-10-23 left the model's half-applied edit to bin/loops in the tree. The
  # open pass goes back with the abort; a file another writer saved since is theirs and stays.
  def test_an_abort_rolls_back_the_open_pass_and_leaves_another_writers_file
    ours, theirs = pass_with_a_model_edit_and_a_foreign_save

    capture_io { killable([]).abort_run!("stalled, pass 1", force: true) }

    assert_equal ["X = 1\n", "X = 2\n"], [File.read(ours), File.read(theirs)]
  ensure
    Budget.hold_pass(nil)
  end

  # An open pass that wrote a.rb itself; b.rb was then saved by another writer.
  def pass_with_a_model_edit_and_a_foreign_save
    system("git", "-C", @root, "init", "-q")
    ours, theirs = %w[a.rb b.rb].map { |name| File.join(@root, name).tap { |path| File.write(path, "X = 1\n") } }
    committer = Master::Fix::FixLoop::Committer.new(git: Struct.new(:changed_paths).new([]), root: @root)
    committer.baseline!
    committer.begin_transaction!(Master::Fix::Transaction.new(root: @root, paths: %w[a.rb b.rb]))

    File.write(ours, "X = 1\n\ndef half_applied\n")
    committer.attest_written!(ours)
    File.write(theirs, "X = 2\n")
    [ours, theirs]
  end

  def killable(killed)
    Budget.new(root: @root, max_passes: 3, clock: -> { @now }, wall: -> { Time.at(1000) },
               out: ->(line) { @lines << line }, say: ->(line) { @said << line }, poll_seconds: 0,
               killer: ->(reason) { killed << reason })
  end

  # Two committed files the autofix rewrote; the second was then saved by someone else.
  def autofixed_pair
    system("git", "-C", @root, "init", "-q")
    paths = %w[a.rb b.rb].map { |name| File.join(@root, name) }
    paths.zip(["A = 1\n", "B = 1\n"]) { |path, body| File.write(path, body) }
    system("git", "-C", @root, "add", "a.rb", "b.rb")
    system("git", "-C", @root, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")

    paths.zip(["A = 1\n\n", "B = 1\n\n"]) do |path, body|
      before = File.read(path)
      File.write(path, body)
      Master::Fix::AutofixGuard.note_written(path, before:)
    end
    File.write(paths.last, "B = 9\n")
    paths
  end

  def test_stop_category_distinguishes_resource_failure_from_a_stall
    run = budget
    run.instance_variable_set(:@exit_reason, "disk pressure at 0.1 GB free")
    assert_equal :infrastructure, run.stop_category

    run.instance_variable_set(:@exit_reason, "disk space measurement unavailable; stopping before filesystem exhaustion")
    assert_equal :infrastructure, run.stop_category

    run.instance_variable_set(:@exit_reason, "stalled pass 2 phase scan")
    assert_equal :timeout, run.stop_category
  end

  def test_shared_run_does_not_enter_command_body_after_startup_abort
    reason = "disk pressure at 0.1 GB free; stopping before filesystem exhaustion"
    aborted = Object.new
    aborted.define_singleton_method(:stopping) { reason }
    aborted.define_singleton_method(:stop_category) { :infrastructure }
    aborted.define_singleton_method(:finish!) { |_why| true }
    body_ran = false

    starter = lambda do |**_kwargs|
      Budget.instance_variable_set(:@current, aborted)
      aborted
    end
    result = Budget.stub(:begin_run, starter) do
      Budget.with_shared_run(root: @root, max_passes: 3) do
        body_ran = true
        Master::Result.ok(:should_not_run)
      end
    end

    refute body_ran
    assert result.err?
    assert_equal :infrastructure, result.category
    assert_includes result.message, "disk pressure"
    assert_nil Budget.current
  ensure
    Thread.current[:master_fix_shared_depth] = 0
    Thread.current[:master_fix_shared_run] = nil
    Budget.finish_run
    Master::Fix::RunLedger.reset!
  end

  def test_watchdog_survives_transient_beat_failures
    run = killable([])
    attempts = 0
    run.define_singleton_method(:beat) do
      attempts += 1
      raise "transient beat failure" if attempts <= 2

      instance_variable_set(:@exit_reason, "test complete")
    end

    capture_io { run.send(:watch) }

    assert_equal 3, attempts
    assert_equal "test complete", run.instance_variable_get(:@exit_reason)
  end

  def test_watchdog_stops_after_five_consecutive_failures
    killed = []
    run = killable(killed)
    attempts = 0
    run.define_singleton_method(:beat) do
      attempts += 1
      raise "persistent beat failure"
    end

    capture_io { run.send(:watch) }

    assert_equal Master::Fix::RunBudget::WATCHDOG_MAX_CONSECUTIVE_FAILURES, attempts
    assert_match(/watchdog failed 5 consecutive beats/, run.instance_variable_get(:@exit_reason))
    assert_equal [run.instance_variable_get(:@exit_reason)], killed
  end

  def test_defaults_do_not_stop_and_zero_means_unlimited
    run = budget({"MASTER_FIX_MAX_COST" => "0"})
    cost(500, 1)

    assert_nil run.boundary(1)
    assert_match(/no limit/, @lines.first)
  end

  def test_nearing_a_limit_warns_once
    run = budget({"MASTER_FIX_MAX_COST" => "10"})
    cost(9, 1)
    run.boundary(1)
    run.boundary(2)

    assert_equal 1, @lines.count { |l| l.include?("past #{(Budget::WARN_SHARE * 100).round}%") }
  end

  def pulse_bus
    bus = Master::Trace::EventBus.new(event_log: Struct.new(:x) { def append(*) = nil }.new(0))
    [bus, ->(event, **payload) { bus.publish(event, payload) }]
  end

  def test_heartbeat_never_leaves_a_gap_over_sixty_seconds
    run = budget
    run.note_output("scan0", "reading the corpus")
    beats = []
    (1..300).each do |second|
      @now = second.to_f
      beats << second if run.beat
    end

    assert_equal [60, 120, 180, 240, 300], beats
    assert_operator (beats + [360]).each_cons(2).map { |a, b| b - a }.max, :<=, 60
    assert_equal 5, @said.size
  end

  def test_heartbeat_carries_phase_files_fixes_lane_tokens_elapsed_and_load
    run = budget(max_passes: 8)
    bus, say = pulse_bus
    run.announce(target: "MASTER", bus:)
    @said.clear
    cost(0.5, 342_191)
    run.note_output("scan0", "scanning")
    run.boundary(2)
    say.call("fix_loop:pass_start", pass: 2, target: "MASTER", file_count: 2638)
    say.call("scan:progress", done: 812, total: 2638, path: "lib/fix/run_pulse.rb", violations: 1)
    say.call("repair_loop:fix_applied", law: "X", file: "a.rb")
    say.call("repair_loop:fix_rejected", law: "X", file: "b.rb", reason: "lint")
    say.call("llm:send", model: "grok-cli:opus")
    say.call("llm:provider_outcome", model: "grok-cli:opus", status: "success")
    @now = 2412.0
    line = Master::Trace::Dmesg.stub(:verbose?, true) { run.beat }

    # forty minutes after its only finished file, the run is reported stalled and asked to stop
    window = [Master::Fix::RunPulse::FINISH_WINDOW_SECONDS, Master::Fix::RunLedger.file_budget_s + 60].max / 60
    stalled = "STALLED pass 2 phase scan for 40m, 0 files finished in #{window}m"
    stopping = "fix0: STOPPING stalled, pass 2 phase scan for 40m, 0 files finished in #{window}m; " \
               "ending the repair to prove what it did"

    assert_equal [line, "fix0: #{stalled}", stopping], @said
    assert line.start_with?("fix0: pass 2/8 run >=16% scan0 phase scan files 812/2638 (31%) " \
                            "run_pulse.rb fixes 1 ok 1 failed "), line
    assert_includes line, "lane grok-cli:opus last call 2412s ago"
    assert_includes line, "tokens = 342191 (342K) elapsed = 2412s (40m12s)"
    assert_match(/ eta (~\d+m|unknown) load \d+\.\d\z/, line)
    assert_operator line.length, :<, 215 # long lane ids, a six-digit token count and a named phase are the worst case
  end

  def test_a_blocked_model_call_names_its_lane_and_the_wait
    run = budget(beat_seconds: 28)
    bus, say = pulse_bus
    run.announce(target: "MASTER", bus:)
    @said.clear
    @now = 10.0
    say.call("llm:send", model: "agy:gemini-3")
    @now = 38.0
    assert_includes run.beat, "waiting on agy:gemini-3 for 28s"
    @now = 66.0
    assert_includes run.beat, "waiting on agy:gemini-3 for 56s"
    say.call("llm:provider_outcome", model: "agy:gemini-3", status: "success")
    @now = 94.0
    refute_match(/waiting on/, run.beat)
  end

  def test_call_finished_clears_a_model_fault_from_the_in_flight_line
    run = budget(beat_seconds: 18)
    _bus, say = pulse_bus
    run.announce(target: "MASTER", bus: _bus)
    @now = 10.0
    say.call("llm:send", model: "web-chat:chatgpt")
    @now = 28.0
    assert_includes run.beat, "waiting on web-chat:chatgpt for 18s"

    say.call("llm:call_finished", model: "web-chat:chatgpt")
    @now = 56.0
    refute_match(/waiting on web-chat:chatgpt/, run.beat)
    run.finish!("completed")
    assert_match(/failed=0 rejected=0 attempts=0/, @said.find { |line| line.start_with?("fix0: run ended") })
  end

  def test_master_dispatcher_crash_counts_as_a_failed_attempt
    run = budget
    _bus, say = pulse_bus
    run.announce(target: "MASTER", bus: _bus)
    @now = 10.0
    say.call("llm:send", model: "grok-cli:opus")
    @now = 12.0
    say.call("llm:call_finished", model: "grok-cli:opus", status: :crash,
                                               error_digest: "a" * 64, error_bytes: 12)

    @now = 60.0
    refute_match(/waiting on grok-cli/, run.beat)
    run.finish!("completed")
    assert_match(/failed=1 rejected=0 attempts=1/, @said.find { |line| line.start_with?("fix0: run ended") })
  end

  def test_new_scan_progress_prevents_stall_but_repeated_progress_does_not
    now = 0.0
    pulse = Master::Fix::RunPulse.new(max_passes: 2, clock: -> { now }, load: -> { 0.0 })
    pulse.observe("fix_loop:pass_start", pass: 1, file_count: 20)
    window = [Master::Fix::RunPulse::FINISH_WINDOW_SECONDS, Master::Fix::RunLedger.file_budget_s + 60].max
    now = Master::Fix::FixTime.stall_s + window + 1
    pulse.observe("scan:progress", done: 1, total: 20, path: "a.rb")
    assert_nil pulse.stall
    now += window + 1
    pulse.observe("scan:progress", done: 1, total: 20, path: "a.rb")
    assert pulse.stall.fetch(:abort)
  end

  def test_successful_provider_outcomes_accept_string_and_symbol_status
    pulse = Master::Fix::RunPulse.new(max_passes: 1, clock: -> { @now }, load: -> { 0.0 })
    [:success, "success"].each do |status|
      pulse.observe("llm:send", model: "local:test")
      pulse.observe("llm:provider_outcome", model: "local:test", status:)
    end
    assert_equal 0, pulse.counts.fetch(:failed)
    assert_equal 0, pulse.counts.fetch(:attempts)
  end

  def test_pass_summary_block_counts_before_after_fixes_skips_and_commits
    run = budget
    bus, say = pulse_bus
    run.announce(target: "MASTER", bus:)
    @said.clear
    cost(0.1, 5000)
    say.call("fix_loop:pass_start", pass: 1, target: "MASTER", file_count: 3)
    say.call("repair_loop:pass", law: "A", violations: 7, fixed: 4, status: :continue)
    say.call("fix_loop:rule_result", pass: 1, rule: "B", violations: 3, fixed: 1)
    say.call("repair_loop:fix_applied", law: "A", file: "a.rb")
    say.call("fix_loop:skip_breakdown", pass: 1, declined: 2, fixed: 5)
    run.pass_end(1)

    assert_equal "fix0: pass 1 done, violations = 10 before 5 after", @said[0]
    assert_equal "fix0: pass 1 fixes = 1 ok 0 failed 2 skipped (declined 2)", @said[1]
    assert_match(/\Afix0: pass 1 commits = \d+ tokens = 5000 \(5K\)\z/, @said[2])
  end

  # Every gate is named at the pass boundary, a zero included, and the next pass counts afresh.
  def test_the_pass_summary_counts_refusals_by_gate
    run = budget
    Master::Fix::Refusals.begin_run!
    capture_io { Master::Fix::Refusals.record(gate: :scope, file: "a.rb", reason: "changes lines 90-91") }
    run.pass_end(1)
    run.pass_end(2)

    summaries = @said.grep(/\Afix0: refusals this pass: /)
    assert_includes summaries.first, " scope=1 "
    assert_includes summaries.first, " verifier=0 "
    assert_includes summaries.last, " scope=0 "
  end

  def test_banner_is_compact_by_default
    lines = Master::Trace::Dmesg.stub(:verbose?, false) do
      Master::Fix::RunPulse::Banner.lines(
        root: "/r/MASTER", target: "RAILS", max_passes: 8, limits: "budget $50.0 / 480m",
        probes: { choice: ["grok-cli:opus", "availability"] }
      )
    end

    assert_equal 2, lines.size
    assert_match(/\Afix0 at mainbus0: target RAILS, passes 8, budget \$50\.0 \/ 480m\z/, lines[0])
    assert_match(/\Amodel0 at fix0: grok-cli:opus/, lines[1])
    refute(lines.any? { |line| line.match?(/real mem|ncpu|lane\d|triangle0/) })
  end

  def test_verbose_banner_keeps_the_full_dmesg_inventory
    lines = Master::Trace::Dmesg.stub(:verbose?, true) do
      Master::Fix::RunPulse::Banner.lines(
        root: "/r/MASTER", target: "RAILS", max_passes: 8, limits: "budget $50.0 / 480m", now: Time.at(0).utc,
        probes: { sha: "abc1234", mem: 17_179_869_184,
                  states: ["grok-cli: live", "agy: quota spent, back in 140h44m (2026-10-17 04:12)"],
                  ports: { "amber" => false, "bsdports" => true },
                  choice: ["grok-cli:opus", "availability"] }
      )
    end

    assert_match(/\AMASTER \S+ \(FIX\) #abc1234: /, lines[0])
    assert_match(/\A    \S+@\S+:\/r\/MASTER\z/, lines[1])
    assert_equal "real mem = 17179869184 (16384MB)", lines[2]
    assert_includes lines, "lane0 at fix0: grok-cli"
    assert_includes lines, "agy at fix0: not configured, quota spent, back in 140h44m (2026-10-17 04:12)"
    assert_includes lines, "amber0 at triangle0: not configured, port 61352 not answering"
    refute(lines.any? { |line| line.start_with?("bsdports0") })
  end

  def test_a_concurrent_fiber_cannot_take_over_a_live_run
    active = Object.new
    Budget.instance_variable_set(:@current, active)
    Budget.instance_variable_set(:@run_owner, Fiber.current)
    outcome = Queue.new

    worker = Thread.new do
      begin
        Budget.with_shared_run(root: @root, max_passes: 1) { outcome << :ran }
      rescue StandardError => error
        outcome << error
      end
    end

    result = outcome.pop
    worker.join

    assert_instance_of RuntimeError, result
    assert_match(/already active in another fiber/, result.message)
    assert_same active, Budget.current, "the existing run must remain owned by its caller"
  ensure
    worker&.kill
    Budget.instance_variable_set(:@current, nil)
    Budget.instance_variable_set(:@run_owner, nil)
    Budget.instance_variable_set(:@starting, false)
  end

  def test_nested_fix_scopes_share_one_command_budget
    first_run = nil

    result = Budget.with_shared_run(root: @root, max_passes: 3) do
      first_run = Budget.current
      refute_nil first_run
      Master::Fix::RunLedger.reject("budget_scope_test", file: "sentinel.rb")

      nested_result = Budget.with_shared_run(root: @root, max_passes: 1) do
        assert_same first_run, Budget.current

        # FixLoop also calls begin_run. Inside the command scope that must not
        # reset the watchdog, ledger, or start time.
        Budget.begin_run(root: @root, max_passes: 99)
        assert_same first_run, Budget.current
        assert_equal({ "budget_scope_test" => 1 }, Master::Fix::RunLedger.reasons,
                     "nested begin_run must not reset command-level rejection accounting")

        # A nested caller cannot stop the budget owned by the command.
        Budget.finish_run(reason: "nested pass ended")
        assert_same first_run, Budget.current
        :nested_complete
      end

      assert_equal :nested_complete, nested_result
      assert_same first_run, Budget.current
      :command_complete
    end

    assert_equal :command_complete, result
    assert_nil Budget.current
    assert_equal 0, Thread.current[:master_fix_shared_depth].to_i
  ensure
    Budget.finish_run
    Master::Fix::RunLedger.reset!
  end

  # One slow model call ended MASTER and OPENBSD runs: the stall watchdog fires after five minutes
  # with no file finished, and a call could outlast that. Inside a run every call ends sooner.
  def test_a_run_caps_every_model_call_under_the_stall_window
    clock = Master::Review::PassClock
    window = Master::Fix::RunPulse::FINISH_WINDOW_SECONDS

    capture_io do
      Budget.with_shared_run(root: @root, max_passes: 1) do
        assert_operator clock.call_deadline(300), :<, window
        assert_equal 30, clock.call_deadline(30), "a tighter deadline of the caller's own stands"
      end
    end

    assert_equal 300, clock.call_deadline(300), "outside a run the dispatcher's own deadline stands"
  ensure
    Budget.finish_run
    Master::Fix::RunLedger.reset!
  end

  def test_shared_finish_guard_clears_even_if_finalization_raises
    original_finish = Budget.method(:finish_run)
    calls = 0
    failing_finish = lambda do |reason: "completed"|
      calls += 1
      raise "simulated finish failure" if calls == 1

      original_finish.call(reason:)
    end

    error = assert_raises(RuntimeError) do
      Budget.stub(:finish_run, failing_finish) do
        Budget.with_shared_run(root: @root, max_passes: 3) { :command_complete }
      end
    end

    assert_equal "simulated finish failure", error.message
    refute Thread.current[:master_fix_shared_run]
    assert_equal 0, Thread.current[:master_fix_shared_depth].to_i
  ensure
    Budget.finish_run
    Master::Fix::RunLedger.reset!
    Thread.current[:master_fix_shared_run] = nil
    Thread.current[:master_fix_shared_depth] = 0
  end

  def test_shared_budget_is_finalized_when_a_nested_pass_raises
    started = nil

    error = assert_raises(RuntimeError) do
      Budget.with_shared_run(root: @root, max_passes: 3) do
        started = Budget.current
        Budget.with_shared_run(root: @root, max_passes: 1) do
          raise "simulated pass failure"
        end
      end
    end

    assert_equal "simulated pass failure", error.message
    refute_nil started
    assert_nil Budget.current
    assert_equal 0, Thread.current[:master_fix_shared_depth].to_i
  ensure
    Budget.finish_run
  end

  def test_finish_run_clears_current_budget_if_final_reporting_raises
    run = budget
    Budget.instance_variable_set(:@current, run)
    run.instance_variable_set(:@say, ->(_text) { raise "simulated report failure" })

    error = assert_raises(RuntimeError) { Budget.finish_run }

    assert_equal "simulated report failure", error.message
    assert_nil Budget.current, "a stopped watchdog must not leave a dead run registered"
  ensure
    Budget.instance_variable_set(:@current, nil)
    Master::Fix::RunLedger.reset!
  end

  def test_pass_boundary_returns_a_timeout_result
    Master::Trace::Dmesg.with_verbosity("quiet") do
      Budget.begin_run(root: @root, max_passes: 3)
      assert_nil Budget.pass_boundary(1)
    end
  ensure
    Budget.finish_run
  end

  Rule = Struct.new(:id, :severity)

  # Every attempt writes a ledger row of 400 tokens at $0.00, as a subscription lane does.
  class BillingLoop < Master::Fix::RepairLoop
    attr_reader :asked

    def initialize(ledger:, **)
      super(**)
      @ledger = ledger
    end

    def fix_violation(_violation)
      @asked = @asked.to_i + 1
      File.open(@ledger, "a") { |f| f.puts(JSON.generate(ts: 1001, amount: 0.0, tokens: 400)) }
      :applied
    end
  end

  def test_default_law_budget_can_use_idle_run_capacity
    run = budget
    run.note_law_cost("HARD", 4.0, 1_100_000)
    refute run.law_limit_exceeded?("HARD")
    run.note_law_cost("HARD", 0.0, 9_000_000)
    assert run.law_limit_exceeded?("HARD")
  end

  def test_a_law_over_its_share_is_skipped_once_and_counted
    run = budget({}, max_passes: 3)
    run.instance_variable_set(:@fix_budget, { "law_share" => 0.1, "run_tokens" => 2000, "law_shares" => { "BIG" => 0.5 } })
    Budget.instance_variable_set(:@current, run)
    ledger = File.join(@root, ".master", "costs.jsonl")
    make = ->(id) { BillingLoop.new(ledger:, law: Rule.new(id, :warning), agent: Object.new, scanner: Object.new, root: Master::ROOT) }
    file = File.join(@root, "a.rb")
    File.write(file, "x\n")
    violation = ->(n) { { file:, law: "TINY", message: "m#{n}", severity: :warning } }

    tiny = make.call("TINY")
    capture_io { 3.times { |n| tiny.send(:fix_batch, [violation.call(n)]) } }
    assert_equal 1, tiny.asked, "400 tokens against a 200-token share: one attempt, then skipped"
    assert_equal [{ skip_law_budget: 1 }], [tiny.instance_variable_get(:@batch_breakdown)]
    assert_equal 1, @lines.grep(/TINY law budget spent: \$0\.00 and 400 tokens past 10%/).size

    big = make.call("BIG")
    capture_io { 3.times { |n| big.send(:fix_batch, [violation.call(n)]) } }
    assert_equal 3, big.asked, "the override gives BIG half the run's 2000 tokens"

    run.pass_end(1)
    assert_includes @said, "fix0: pass 1 2 laws over budget"
  ensure
    Budget.instance_variable_set(:@current, nil)
  end

  def test_concurrent_workers_report_one_overrun_for_the_same_law
    run = budget({ "MASTER_FIX_MAX_COST" => "10" })
    run.note_law_cost("TINY", 11)
    start = Queue.new
    workers = ["TINY", :TINY, "TINY", :TINY].map do |law|
      Thread.new do
        start.pop
        run.law_limit_exceeded?(law)
      end
    end
    workers.each { start << true }

    assert workers.map(&:value).all?
    assert_equal 1, @lines.grep(/\ATINY law budget spent:/).size
    run.pass_end(1)
    assert_includes @said, "fix0: pass 1 1 laws over budget"
  end

  def test_dollars_trip_the_share_too
    run = budget({ "MASTER_FIX_MAX_COST" => "10" })
    run.instance_variable_set(:@fix_budget, { "law_share" => 1.0, "law_shares" => { "PRICEY" => 0.1 } })
    run.note_law_cost("PRICEY", 0.5)
    refute run.law_limit_exceeded?("PRICEY")
    run.note_law_cost("PRICEY", 0.6)
    assert run.law_limit_exceeded?("PRICEY")
    refute run.law_limit_exceeded?("OTHER")
  end

  def test_with_no_run_nothing_is_ever_over
    refute Budget.law_limit_exceeded?("ANY")
    assert_equal [0.0, 0], Budget.run_spend
  end

  def test_spend_reads_only_what_was_appended
    run = budget
    cost(1.0, 10)
    assert_equal [1.0, 10], run.spend
    cost(2.0, 5)
    assert_equal [3.0, 15], run.spend
  end

  # The heartbeat says how far the whole run is and, in the first pass, when
  # this pass should end, rather than "ETA unknown" until a pass finishes.
  def test_the_pulse_reports_run_progress_and_a_first_pass_eta
    now = 0.0
    pulse = Master::Fix::RunPulse.new(max_passes: 4, clock: -> { now }, load: -> { 0.0 })
    pulse.observe("fix_loop:pass_start", { pass: 1, file_count: 40 })
    now = 100.0
    pulse.observe("scan:progress", { done: 10, total: 40, path: "lib/a.rb" })

    line = Master::Trace::Dmesg.stub(:verbose?, true) do
      pulse.line(elapsed: 100.0, tokens: 0, eta: "ETA unknown")
    end
    assert_includes line, "run >=6%", "a quarter of pass 1 of 4"
    assert_includes line, "eta pass ~5m00s", "30 files left at 10 per 100 s"
    refute_includes line, "ETA unknown"

    assert_includes pulse.line(elapsed: 100.0, tokens: 0, eta: "ETA ~12m"), "ETA ~12m", "a finished pass's ETA stands"
  end

  # A test that opens a /fix run and never finishes it must not leave the run's
  # watchdog beating: minutes later its stall rule sent TERM to the test worker,
  # which ended the suite with no Minitest summary. test_helper stops it when the
  # test ends. The leaking method is run as a test of its own (Minitest::Test#run
  # by name), so the guard runs exactly as it does for every test in the suite.
  def opens_a_run_and_walks_away
    Dir.mktmpdir { |root| Master::Fix::RunBudget.begin_run(root:, max_passes: 1) }
  end

  def test_a_run_a_test_left_open_is_stopped_when_that_test_ends
    leaking = self.class.new(:opens_a_run_and_walks_away)
    # Its own start marker would read to the suite runner as a test that never reported.
    markers = ENV.delete("MASTER_TEST_START_MARKERS")
    result = leaking.run
    ENV["MASTER_TEST_START_MARKERS"] = markers if markers

    assert result.passed?, result.failures.map(&:message).join("\n")
    assert_nil Master::Fix::RunBudget.current, "the leaked run is still current after its test ended"
    assert_empty Master::Fix::RunBudget.watching, "a watchdog is still beating after its test ended"
  ensure
    leaked = Master::Fix::RunBudget.current
    leaked&.stop!
    Master::Fix::RunBudget.instance_variable_set(:@current, nil) if leaked
  end

  # begin_run replaced a run that finish_run had not ended (stubbed here, as
  # test_fix_convergence stubs it) without stopping it, so its watchdog kept
  # beating with no reference left to it, and its stall rule later sent TERM to
  # the process. The run it replaces is stopped first.
  # A test that set @current to nil dropped a beating run where nothing could
  # find it. The run stays in RunBudget.watching until stop!, so test_helper
  # stops it when the test ends.
  def opens_a_run_and_drops_it
    Dir.mktmpdir { |root| Master::Fix::RunBudget.begin_run(root:, max_passes: 1) }
    Master::Fix::RunBudget.instance_variable_set(:@current, nil)
  end

  def test_a_run_dropped_from_current_is_still_stopped_when_its_test_ends
    dropping = self.class.new(:opens_a_run_and_drops_it)
    # Its own start marker would read to the suite runner as a test that never reported.
    markers = ENV.delete("MASTER_TEST_START_MARKERS")
    result = dropping.run
    ENV["MASTER_TEST_START_MARKERS"] = markers if markers

    assert result.passed?, result.failures.map(&:message).join("\n")
    assert_empty Master::Fix::RunBudget.watching, "the dropped run's watchdog is still beating"
  ensure
    Master::Fix::RunBudget.watching.each(&:stop!)
  end

  def test_a_new_run_stops_the_watchdog_of_the_run_it_replaces
    first = nil

    Budget.stub(:finish_run, ->(**) {}) do
      first = Budget.begin_run(root: @root, max_passes: 1)
      Budget.begin_run(root: @root, max_passes: 1)
    end

    watchdog = first.instance_variable_get(:@watchdog)
    refute watchdog&.alive?, "the replaced run's watchdog is still beating"
  ensure
    Budget.current&.stop!
    Budget.instance_variable_set(:@current, nil)
  end
  # The disk floor tripped while the suite ran on a nearly full disk, and a
  # budget built without a killer sent TERM to its own test worker. Under
  # test_helper the default killer raises instead, so the test that reached it
  # fails by name.
  def test_a_budget_without_a_killer_raises_instead_of_ending_the_test_worker
    run = Budget.new(root: @root, max_passes: 1, say: ->(text) { @said << text }, poll_seconds: 0)

    error = assert_raises(RuntimeError) { run.abort_run!("disk_free_gb=1.0 <= 2", force: true) }

    assert_match(/RunBudget would TERM the test worker: disk_free_gb/, error.message)
  end
end

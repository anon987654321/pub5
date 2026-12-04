# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "digest"
require "json"
require_relative "../lib/operator/check_chain"
# JournaledLoop subclasses FixLoop and opens run_journaled, which lives in
# fix_loop/lifecycle.rb. Reaching it through the adapter alone does not load
# that file, so the suite's own load order decided whether the method existed.
require_relative "../lib/fix/kernel/convergence_adapter"
require_relative "../lib/fix/fix_loop/lifecycle"

# /fix is the whole improvement operation: it observes, lets the council argue,
# repairs, and observes again, and it ends in a state that says what actually
# happened. /scan has no separate operation; its compatibility spelling rewrites to /fix.
class TestFixConvergence < Minitest::Test
  StubRule = Struct.new(:id, :severity)

  class FakeBus
    attr_reader :events

    def initialize = @events = []
    def subscribe(*) = nil
    def publish(event, payload = {}) = @events << { event:, payload: }
    def names = @events.map { |row| row[:event] }
  end

  class ConstantScanner
    def initialize(violations) = @violations = violations
    def scan(_path, depth: :deep, laws: nil) = Master::Result.ok(@violations.map { |v| v.merge(severity: :warning) })
  end

  class OpenCircuitAgent
    Breaker = Struct.new(:ignored) do
      def open_models = ["stub-model"]
      def open?(model_id) = model_id.to_s == "stub-model"
    end

    def circuit_breaker = Breaker.new(nil)
    def model = "stub-model"
  end

  class RecordingAgent
    def initialize(reply) = @reply = reply
    def ask(_prompt) = @reply
  end

  class StubGit
    def changed_paths = []
    def commit(_message, paths:) = nil
  end

  def setup
    @previous_deep_trace = ENV["MASTER_FIX_DEEP_TRACE"]
    ENV["MASTER_FIX_DEEP_TRACE"] = "0"
    @root = Dir.mktmpdir("fix_convergence")
    File.write(File.join(@root, "dummy.yml"), "---\n")
    # Sacred paths fail closed without a soul.yml, so every fixture file would
    # read as immutable and the corpus would collect nothing.
    Dir.mkdir(File.join(@root, "data"))
    File.write(File.join(@root, "data", "soul.yml"), "absolute: {}\n")
    # The collector fails closed without a Git inventory, so the fixture is a checkout.
    system("git", "-C", @root, "init", "-q", "--initial-branch=main", out: File::NULL, err: File::NULL) || raise("git init failed")
    # Ignored as the real checkout ignores them, in .git/info/exclude so no file joins the
    # corpus: the run writes .master/ and runtime/ as it goes, and unignored they changed the
    # exclusion digest after pass 1 and reset the clean streak.
    File.write(File.join(@root, ".git", "info", "exclude"), ".master/\nruntime/\n")
    @bus = FakeBus.new
    # The real baseline runs every check stage; this file asserts what /fix does
    # with a baseline, not how one is measured (test_check_chain.rb owns that).
    @real_baseline = Operator::CheckChain.method(:baseline)
    Operator::CheckChain.define_singleton_method(:baseline) { |**| {} }
  end

  def teardown
    Operator::CheckChain.define_singleton_method(:baseline, @real_baseline)
    @previous_deep_trace.nil? ? ENV.delete("MASTER_FIX_DEEP_TRACE") : ENV["MASTER_FIX_DEEP_TRACE"] = @previous_deep_trace
    FileUtils.remove_entry(@root) if @root && Dir.exist?(@root)
  end

  # Non-matrix tests inject the proof status they need; the focused terminal test
  # selects :not_measured to exercise the production fail-closed contract.
# DONE needs a persisted, read-back, plan-bound four-stream receipt (completion.rb).
# A case about convergence itself supplies one that matches whatever plan the run
# pinned; the cases about withholding DONE build their loop without it.
ProvenPlan = Struct.new(:digest, :manifest) do
  def to_h = manifest
end
PLAN_KEYS = %w[identity_digest scope_digest source_digest law_digest law_source_digest authority_digest
               toolchain_digest exclusion_digest adapter_digest].freeze

def prove(loop)
  unless loop.instance_variable_get(:@fix_plan)
    loop.instance_variable_set(:@fix_plan, ProvenPlan.new("a" * 64, PLAN_KEYS.to_h { |key| [key, "b" * 64] }))
  end
  runner = loop.instance_variable_get(:@pass_runner)
  runner.define_singleton_method(:assessment_quality_contract) { { compliance_status: "PASS" } }
  loop.define_singleton_method(:persist_assessment_receipt) do |**|
    plan = @fix_plan
    { "status" => "persisted", "readback_verified" => true, "matrix_status" => "complete",
      "verification" => "verified", "plan_digest" => plan.digest }.merge(plan.to_h.slice(*PLAN_KEYS))
  end
  loop
end

  def build_loop(violations, ground_truth: nil, council: nil, assessment_matrix_status: :complete)
    loop = Master::Fix::FixLoop.new(
      laws: [StubRule.new("TEST_RULE", :warning)],
      agent: OpenCircuitAgent.new,
      scanner: ConstantScanner.new(violations),
      root: @root, bus: @bus, git: StubGit.new, ground_truth:
    )
    runner = loop.instance_variable_get(:@pass_runner)
    runner.define_singleton_method(:assessment_matrix_status) { assessment_matrix_status }
    runner.instance_variable_set(:@council, council) if council
    runner.instance_variable_set(:@resource_budget, calm_budget)
    loop
  end

  # ResourceBudget counts every process on the host, and a macOS desktop idles
  # above its process_count limit, so an unstubbed budget sheds model work and
  # these runs plateau on the machine rather than on the loop.
  def calm_budget
    budget = Master::Fix::ResourceBudget.new(root: @root)
    def budget.measure = { state: :ok, reasons: [] }
    budget
  end

  # /scan is a retired public command. The router may still recognize the old
  # spelling only long enough to rewrite it to /fix, so no separate scan
  # dispatcher, help topic, or pipeline stage can survive.

  def test_polish_lens_enters_the_existing_improvement_lane_only_when_enabled
    folder = File.join(@root, "MASTER", "lib")
    FileUtils.mkdir_p(folder)
    marker = File.join(folder, ".keep")
    File.write(marker, "")
    File.write(File.join(folder, "real.rb"), "# frozen_string_literal: true\n")

    loop = build_loop([])
    runner = loop.instance_variable_get(:@pass_runner)
    previous = ENV["MASTER_BACKLOG_AUTORUN"]
    ENV.delete("MASTER_BACKLOG_AUTORUN")

    assert_empty runner.send(:mechanical_polish_findings, files: [marker])

    ENV["MASTER_BACKLOG_AUTORUN"] = "1"
    findings = runner.send(:mechanical_polish_findings, files: [marker])

    assert_equal 1, findings.size
    finding = findings.first
    assert_equal Master::Fix::Improve::LAW_ID, finding[:law]
    assert_equal "MASTER/lib/.keep", finding[:file]
    assert_includes finding[:message], "Law=DENSITY"
    assert_equal "delete MASTER/lib/.keep", finding[:fix]
  ensure
    previous.nil? ? ENV.delete("MASTER_BACKLOG_AUTORUN") : ENV["MASTER_BACKLOG_AUTORUN"] = previous
  end

  def test_kernel_owns_the_fix_loop_journal_and_run_receipts
    loop = build_loop([])
    kernel = loop.kernel

    assert_instance_of Master::Fix::Kernel, kernel
    assert_same Master::Fix::Kernel::ConvergenceAdapter, Master::Fix::FixLoop
    assert_same Master::Fix::Kernel::ConvergenceAdapter::Lifecycle, Master::Fix::FixLoop::Lifecycle
    assert_same kernel.lifecycle_journal, loop.instance_variable_get(:@run_journal)
    assert_same kernel, loop.instance_variable_get(:@pass_runner).instance_variable_get(:@kernel)

    # Stub only the pass implementation; exercise the public entry point and
    # Kernel's real lock/receipt/journal boundary.
    loop.define_singleton_method(:run_unlocked) do |_target, **_options|
      @last_terminal_state = :done
      Master::Result.ok("DONE: controlled adapter receipt")
    end
    result = loop.run(@root, max_passes: 1, budget_seconds: 30, incremental: false, requested: true)

    assert result.ok?, -> { result.message.to_s }
    assert_same kernel, loop.kernel, "a run must not replace its lifecycle owner"
    assert_same kernel.lifecycle_journal, loop.instance_variable_get(:@run_journal)
    events = kernel.verify_log!
    started = events.find { |row| row["kind"] == "coordinator_started" }
    terminal = events.find do |row|
      row["kind"] == "coordinator_terminal" && row["run_id"] == started.fetch("run_id")
    end
    assert_equal "done", terminal.dig("payload", "state")
    assert_equal "ok", terminal.dig("payload", "result")

    receipt = loop.terminal_receipt
    assert_equal started.fetch("run_id"), receipt.run_id
    assert_equal "done", receipt.terminal_state
    assert_same receipt, receipt.verify!(log_path: kernel.log_path)
    summary = loop.terminal_receipt_summary
    assert_includes summary, "fix-receipt0: done"
    assert_includes summary, "run=#{started.fetch("run_id")}"
    refute_includes summary, "controlled adapter receipt"

    loop.clear_terminal_receipt_identity
    assert_nil loop.terminal_receipt
    assert_includes loop.terminal_receipt_summary, "INCONCLUSIVE (verified terminal receipt unavailable)"
  end

  def test_convergence_accepts_non_finite_baseline_without_coercion_crash
    discipline = Master::Fix::ConvergenceDiscipline.new(root: @root, bus: @bus)
    discipline.begin_run([File.join(@root, "dummy.yml")])

    assert_equal Master::Fix::ConvergenceDiscipline::UNMEASURED_SCORE, discipline.best_state[:score]
    assert_equal 0.0, discipline.quality_delta
    refute discipline.improving?
  end

  # /fix STUDIO refused every file because dilla.rb was past the line limit. The oversized file is a
  # gap that keeps DONE out of reach; the rest of the corpus is still repaired.
  def test_an_uninspectable_file_blocks_done_but_not_the_repair_of_the_rest
    File.write(File.join(@root, "oversized.rb"), "x" * (Master::Fix::Scan::FileProcessor::MAX_FILE_BYTES + 1))
    loop = prove(build_loop([]))
    repaired = []

    loop.define_singleton_method(:run_journaled) do |journal, files:, **rest|
      repaired.concat(files)
      finish_run(Master::Result.ok("DONE: clean"), rest[:target], journal["id"], **rest.slice(:mission, :requested))
    end

    result = run_unrequested(loop)

    assert_equal %w[data/soul.yml dummy.yml].map { |path| File.join(@root, path) }, repaired.sort
    assert_equal :blocked, loop.last_terminal_state, "a corpus with a blocking skip must not be reported as clean"
    assert_match(/\ABLOCKED: finished with gaps, uninspectable inputs remain: too_large=1/, result.value!)
  end

  def run_unrequested(loop)
    result = nil
    Master::Io::LaneSelection.stub(:announce, nil) do
      loop.stub(:outcome_guidance, { incremental: false, prediction: nil }) do
        capture_io { result = loop.run(@root, max_passes: 1, budget_seconds: 60, incremental: false) }
      end
    end
    result
  end

  def test_fix_extends_pass_budget_while_measured_state_improves
    loop = Master::Fix::FixLoop.allocate
    calls = []
    checks = 0
    discipline = Object.new
    discipline.define_singleton_method(:improving?) do
      checks += 1
      checks == 1
    end
    loop.instance_variable_set(:@convergence_discipline, discipline)
    loop.instance_variable_set(:@wishlist, Object.new)
    loop.instance_variable_set(:@root, @root)
    loop.define_singleton_method(:run_one_pass) do |i, **|
      calls << i
      nil
    end

    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }

    result = loop.send(
      :run_passes,
      files: [],
      target: "/tmp/fix-target",
      max_passes: 2,
      deadline:,
      budget_seconds: 60,
      start_pass: 1,
      run_id: "test-run",
    )

    assert_equal ["PLATEAU: pass limit (5) reached"], [result.value!]
    assert_equal [0, 1, 2, 3, 4], calls
  end

  def test_deadline_expiry_does_not_journal_a_pass_that_never_started
    events = []
    journal = Object.new
    journal.define_singleton_method(:pass_start) { |*args, **kwargs| events << [args, kwargs] }

    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@run_journal, journal)
    loop.define_singleton_method(:cancellation_requested?) { false }
    deadline = Object.new
    deadline.define_singleton_method(:expired?) { true }

    result = loop.send(
      :run_one_pass, 0, files: [], target: @root, deadline:, budget_seconds: 60,
      state: {}, run_id: "expired-run", wishlist_proposals: [],
    )

    assert result.err?
    assert_equal :timeout, result.category
    assert_empty events
  end

  def test_spent_pass_budget_does_not_journal_a_pass_that_never_started
    events = []
    journal = Object.new
    journal.define_singleton_method(:pass_start) { |*args, **kwargs| events << [args, kwargs] }

    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@run_journal, journal)
    loop.define_singleton_method(:cancellation_requested?) { false }
    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }
    exhausted = Master::Result.err("pass budget exhausted", category: :timeout)

    Master::Fix::RunBudget.stub(:pass_boundary, ->(_pass) { exhausted }) do
      result = loop.send(
        :run_one_pass, 0, files: [], target: @root, deadline:, budget_seconds: 60,
        state: {}, run_id: "budget-run", wishlist_proposals: [],
      )
      assert_same exhausted, result
    end

    assert_empty events
  end

  def test_human_decision_is_a_terminal_pass_outcome
    loop = Master::Fix::FixLoop.allocate
    journal_events = []
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:pass_start) { |run_id, pass, transaction_id:| journal_events << [:start, run_id, pass, transaction_id] }
    journal.define_singleton_method(:pass_finish) do |run_id, pass, status:, message:|
      journal_events << [:finish, run_id, pass, status, message]
    end
    loop.instance_variable_set(:@run_journal, journal)

    pass_result = Master::Fix::FixLoop::PassRunner::PassResult.new(
      status: :human_decision, consecutive_clean: 0, message: "operator review required",
    )
    runner = Object.new
    runner.define_singleton_method(:run_pass) { |**| pass_result }
    runner.define_singleton_method(:pass_progress?) { false }
    loop.instance_variable_set(:@pass_runner, runner)
    loop.define_singleton_method(:structural_repair?) { |*, **| false }

    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }
    deadline.define_singleton_method(:at) { Time.now + 60 }

    result = loop.send(
      :run_passes,
      files: [],
      target: @root,
      max_passes: 10,
      deadline:,
      budget_seconds: 60,
      run_id: "human-decision-run",
    )

    assert_match(/\AHUMAN_DECISION: /, result.value!)
    assert_equal 1, journal_events.count { |event| event.first == :start }
    assert_equal [:finish, "human-decision-run", 1, :human_decision, "operator review required"],
                 journal_events.last
  end

  def test_incremental_done_requires_a_full_target_proof
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@root, @root)
    full_files = [File.join(@root, "dummy.yml")]
    second = File.join(@root, "second.rb")
    File.write(second, "puts :second\\n")
    full_files << second

    collector = Object.new
    collector.define_singleton_method(:collect) { |_target| full_files.dup }
    collector.define_singleton_method(:candidate_count) { full_files.size }
    collector.define_singleton_method(:skipped) { 0 }
    collector.define_singleton_method(:blocking_skips) { {} }
    loop.instance_variable_set(:@file_collector, collector)

    observed = []
    discipline = Object.new
    discipline.define_singleton_method(:begin_run) { |files, **_options| observed << files.dup }
    loop.instance_variable_set(:@convergence_discipline, discipline)

    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:history) do |limit:|
      [{ "id" => "run", "passes" => [{ "pass" => 1, "state" => "committed" }] }]
    end
    journal.define_singleton_method(:next_pass) { |_record| 2 }
    loop.instance_variable_set(:@run_journal, journal)

    reachability = Object.new
    reachability.define_singleton_method(:verify!) { |_target, files:| observed << files.dup }
    loop.instance_variable_set(:@reachability, reachability)
    loop.instance_variable_set(:@bus, @bus)

    calls = []
    loop.define_singleton_method(:terminal_state_for) do |result|
      result.value!.start_with?("DONE:") ? :done : :plateau
    end
    loop.define_singleton_method(:run_passes) do |**args|
      calls << args
      Master::Result.ok("DONE: full-scope proof passed")
    end

    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }
    partial = [File.join(@root, "dummy.yml")]
    result = loop.send(
      :verify_incremental_scope,
      Master::Result.ok("DONE: changed files clean"),
      incremental: true,
      journal: { "id" => "run" },
      target: @root,
      files: partial,
      max_passes: 10,
      deadline:,
      budget_seconds: 60,
      run_id: "run",
    )

    assert_equal "DONE: full-scope proof passed", result.value!
    assert_equal full_files.sort, partial.sort
    assert_equal full_files.sort, calls.fetch(0).fetch(:files).sort
    assert_equal 2, calls.fetch(0).fetch(:start_pass)
    assert_equal 10, calls.fetch(0).fetch(:max_passes)
    assert_equal full_files.sort, observed.fetch(0).sort

    journal.define_singleton_method(:history) { |limit:| [] }
    calls.clear
    error = assert_raises(RuntimeError) do
      loop.send(
        :verify_incremental_scope,
        Master::Result.ok("DONE: changed files clean"),
        incremental: true, journal: { "id" => "run" }, target: @root,
        files: partial, max_passes: 10, deadline:, budget_seconds: 60, run_id: "run"
      )
    end
    assert_match(/transition_missing/, error.message)
    assert_empty calls
  end

  def test_convergence_scores_rendered_and_opportunity_findings_in_same_pass
    seen = []
    discipline = Object.new
    discipline.define_singleton_method(:observe) do |pass:, findings:, files:, progressed:|
      seen << findings
    end
    discipline.observe(
      pass: 1,
      findings: [{ rule: "RENDERED_VISUAL_REFINEMENT" }, { rule: "OPPORTUNITY" }],
      files: [],
      progressed: false,
    )

    assert_equal 2, seen.first.size
  end

  def test_convergence_discipline_reports_measured_improvement
    discipline = Master::Fix::ConvergenceDiscipline.new(root: Dir.mktmpdir("discipline"))
    discipline.begin_run([])
    first = { law: "TEST_RULE", file: "a.rb", line: 1, message: "one", severity: :warning }
    second = { law: "TEST_RULE", file: "b.rb", line: 1, message: "two", severity: :warning }
    discipline.observe(pass: 1, findings: [first, second], files: [], progressed: true)
    discipline.observe(pass: 2, findings: [first], files: [], progressed: false)

    assert discipline.improving?
    assert_equal 0.5, discipline.quality_delta
  end

  def test_progress_without_measured_risk_reduction_is_not_improvement
    discipline = Master::Fix::ConvergenceDiscipline.new(root: @root, bus: @bus)
    discipline.begin_run([File.join(@root, "dummy.yml")])
    finding = {
      law: "TEST_RULE", file: "dummy.yml", line: 1, message: "same finding", severity: :warning
    }

    discipline.observe(pass: 1, findings: [finding], files: [File.join(@root, "dummy.yml")], progressed: true)
    refute discipline.improving?, "a single observation has no measured comparison"

    discipline.observe(pass: 2, findings: [finding], files: [File.join(@root, "dummy.yml")], progressed: true)
    refute discipline.improving?, "unchanged risk is not improvement, even when bytes changed"
  end

  def test_convergence_checkpoint_round_trip_preserves_measured_history
    path = File.join(@root, "dummy.yml")
    discipline = Master::Fix::ConvergenceDiscipline.new(root: @root, bus: @bus)
    discipline.begin_run([path])
    pair = [
      { law: "TEST_RULE", file: "dummy.yml", line: 1, message: "one", severity: :warning },
      { law: "TEST_RULE", file: "dummy.yml", line: 2, message: "two", severity: :warning },
    ]
    discipline.observe(pass: 1, findings: pair, files: [path], progressed: true)
    discipline.observe(pass: 2, findings: pair.first(1), files: [path], progressed: false)
    saved = JSON.parse(JSON.generate(discipline.checkpoint_state))

    resumed = Master::Fix::ConvergenceDiscipline.new(root: @root, bus: @bus)
    resumed.begin_run([path])
    assert resumed.restore_checkpoint(saved)
    assert resumed.improving?
    assert_equal 2, resumed.receipt[:observations]
    assert_equal 0.5, resumed.quality_delta
    assert_equal discipline.checkpoint_state["authority_baseline"], resumed.checkpoint_state["authority_baseline"]
  end

  def test_pass_state_restore_preserves_cycle_detection
    loop = Master::Fix::FixLoop.allocate
    checkpoint = {
      "version" => 1,
      "history" => [3, 2, 1],
      "seen_snapshots" => ["a" * 64, "b" * 64],
      "recurring_violations" => { "same-finding" => 2 },
      "consecutive_clean" => 1,
    }

    state = loop.send(:restore_pass_state, checkpoint)
    assert_equal [3, 2, 1], state[:history]
    assert_equal 2, state[:seen_snapshots].size
    assert_equal 2, state[:recurring_violations]["same-finding"]
    assert_equal 1, state[:consecutive_clean]
  end

  def test_invalid_convergence_checkpoint_is_rejected
    discipline = Master::Fix::ConvergenceDiscipline.new(root: @root, bus: @bus)
    discipline.begin_run([File.join(@root, "dummy.yml")])
    refute discipline.restore_checkpoint({ "version" => 1, "baseline_present" => true,
                                           "authority_baseline" => {}, "critical_baseline" => [],
                                           "history" => [], "observation_count" => 0 })
  end

  def test_run_journal_persists_convergence_checkpoints
    journal = Master::Fix::RunJournal.new(root: @root, bus: @bus)
    run = journal.start_or_resume(target: @root, files: [File.join(@root, "dummy.yml")],
                                  max_passes: 2, budget_seconds: 60)
    journal.save_convergence_state(
      run["id"],
      { "version" => 1, "observations" => 4 },
      pass_state: {
        "version" => 1,
        "history" => [2, 1],
        "seen_snapshots" => ["a" * 64],
        "recurring_violations" => { "finding-a" => 2 },
        "consecutive_clean" => 1,
      },
    )

    saved = journal.history.find { |entry| entry["id"] == run["id"] }
    assert_equal({ "version" => 1, "observations" => 4 }, saved["convergence_state"])
    assert_equal [2, 1], saved.dig("pass_state", "history")
    assert_equal ["a" * 64], saved.dig("pass_state", "seen_snapshots")
  end

  def test_unmeasured_proof_baseline_is_inconclusive_not_green
    pass = Master::CLI::Pipeline::Pass.allocate
    baseline = Master::CLI::Pipeline::Proof::Reading.parse(false, ["proof suite MASTER: FAIL", "LoadError"])

    refute baseline.measured?
    assert_match(/INCONCLUSIVE/, pass.send(:baseline_line, baseline))
  end

  def quiet_runner
    runner = Master::Fix::FixLoop::PassRunner.allocate
    runner.instance_variable_set(:@root, "/tmp")
    runner.instance_variable_set(:@skip_guard, Master::Fix::ScanSkipGuard.new)
    runner.instance_variable_set(:@bus, Object.new.tap do |bus|
      bus.define_singleton_method(:publish) { |_event, _payload = {}| nil }
    end)
    runner
  end

  def test_an_unreadable_file_is_recorded_and_the_pass_carries_on
    runner = quiet_runner
    error = Master::Result.err("file too long: sample.rb", category: :validation)

    assert_equal [], runner.send(:skip_unreadable, "/tmp/sample.rb", error)
    assert runner.gaps?
    assert_equal ["sample.rb"], runner.gaps.fetch(:uninspected).keys
  end

  def test_a_scan_that_raises_costs_that_file_and_not_the_pass
    runner = quiet_runner
    path = File.join(@root, "walk.js")
    File.write(path, "x\n")
    runner.instance_variable_set(:@preflight, Struct.new(:none) { def findings(_paths) = [] }.new)
    runner.instance_variable_set(
      :@scan_phase,
      Struct.new(:none) { def call(_path) = Master::Result.err("scan failed: boom", category: :infrastructure) }.new,
    )
    runner.instance_variable_set(:@root, @root)

    assert_equal [], runner.violations_for(path)
    assert_match(/boom/, runner.gaps.fetch(:uninspected).fetch("walk.js"))
  end

  def test_a_failing_stage_is_recorded_and_the_next_stage_still_runs
    runner = quiet_runner
    ran = []

    first = runner.send(:guarded, :council, 1, :fallback) { raise ArgumentError, "no quorum" }
    second = runner.send(:guarded, :model_fixes, 1) { ran << :model_fixes }

    assert_equal :fallback, first
    assert_equal [:model_fixes], second
    assert_equal [:council], runner.gaps.fetch(:stage_failures).keys
    assert_match(/ArgumentError: no quorum/, runner.gaps.fetch(:stage_failures).fetch(:council).first)
  end

  def test_one_failing_model_stage_does_not_stop_the_wishlist_or_the_run_id_reaching_it
    runner = quiet_runner
    calls = []
    runner.instance_variable_set(:@resource_budget, Struct.new(:none) { def measure = {}; def critical?(_) = false }.new)
    runner.instance_variable_set(:@council, Struct.new(:none) { def run(**) = raise("no lane answered") }.new)
    runner.define_singleton_method(:unremembered) { |found| found }
    runner.define_singleton_method(:files_with_violations) { |_found, files| files }
    runner.define_singleton_method(:run_llm_stage) { |*, **| calls << :model }
    runner.define_singleton_method(:run_wishlist_stage) { |findings, **kw| calls << [:wishlist, findings.size, kw[:run_id]] }
    found = [{ law: "SOME_LAW" }, { law: Master::Fix::Wishlist::LAW_ID }]

    runner.send(:dispatch_llm_stages, found, ["a.rb"], 1, nil, nil, run_id: "run-7")

    assert_equal [[:wishlist, 1, "run-7"], :model], calls
    assert_equal [:council], runner.gaps.fetch(:stage_failures).keys
  end

  def test_a_run_that_would_be_done_but_had_gaps_ends_blocked_not_done
    loop = build_loop([], assessment_matrix_status: :not_measured)
    runner = loop.instance_variable_get(:@pass_runner)
    done = Master::Result.ok("DONE: all clean")

    matrix_blocked = loop.send(:blocked_by_gaps, done)
    assert_match(
      /\ABLOCKED: finished with gaps, law\/stream\/surface assessment matrix not measured; DONE withheld/,
      matrix_blocked.value!,
    )

    runner.send(:skip_unreadable, File.join(@root, "walk.js"), Master::Result.err("scan failed", category: :infrastructure))
    blocked = loop.send(:blocked_by_gaps, done)

    assert_match(/\ABLOCKED: finished with gaps, 1 file\(s\) not scanned \(walk\.js\)/, blocked.value!)
    assert_includes blocked.value!, "assessment matrix not measured"
    plateau = Master::Result.ok("PLATEAU: no further improvement")
    assert_same plateau, loop.send(:blocked_by_gaps, plateau), "only DONE is downgraded"
  end

def test_manual_fix_upgrades_semantic_scanning_to_full
  scanner = Object.new
  called = false
  scanner.define_singleton_method(:full_semantic!) { called = true; scanner }
  runner = build_loop([]).then { |l| l.instance_variable_get(:@pass_runner) }
  runner.instance_variable_set(:@scan_phase, Master::Fix::ScanPhase.new(scanner:, root: @root))

  runner.full_semantic!

  assert called
end

def test_builder_gives_the_pass_runner_its_scanner_and_violation_tally
  scanner = ConstantScanner.new([])
  loop = Master::Fix::FixLoop.new(
    laws: [StubRule.new("TEST_RULE", :warning)], agent: OpenCircuitAgent.new,
    scanner:, root: @root, bus: @bus, git: StubGit.new
  )
  runner = loop.instance_variable_get(:@pass_runner)

  assert_same scanner, runner.instance_variable_get(:@scanner)
  assert_equal 0, runner.instance_variable_get(:@violation_counts)["TEST_RULE"]
end

  def test_budget_closeout_records_blocked_when_done_is_downgraded_for_gaps
    loop = prove(build_loop([]))
    runner = loop.instance_variable_get(:@pass_runner)
    runner.send(
      :skip_unreadable,
      File.join(@root, "walk.js"),
      Master::Result.err("scan failed", category: :infrastructure),
    )

    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)
    reasons = []

    Master::Fix::RunBudget.stub(:finish_run, ->(reason: "completed") { reasons << reason }) do
      loop.send(:finish_run, Master::Result.ok("DONE: all clean"), @root, "run-budget-blocked", requested: true)
    end

    assert_equal 1, reasons.size
    assert_match(/\Ablocked: BLOCKED: finished with gaps/, reasons.first)
    refute_equal "completed", reasons.first
  end

  def test_scan_is_not_a_public_command
    assert_includes Master::CLI::TurnRouter::PIPELINE_SLASH, "scan"
    refute_includes Master::CLI::TurnRouter::PIPELINE_COMMANDS, "scan"
    refute Master::CLI::CommandRegistry::HELP_TOPICS.key?("scan")
    refute Master::CLI::CommandRegistry.respond_to?(:dispatch_scan)
    assert_equal "/fix --mode=repair --dry-run RAILS", Master::CLI::TurnRouter.rewrite_slash("/scan RAILS")
    assert_includes Master::CLI::Pipeline::Pass::STAGES, "fix"
    refute_includes Master::CLI::Pipeline::Pass::STAGES, "scan"
  end

  def test_scoped_fix_does_not_preflight_unrelated_trees
    assert_equal ["RAILS"], Master::CLI::CommandRegistry.execution_trace_scopes("RAILS")
    assert_equal ["RAILS"], Master::CLI::CommandRegistry.execution_trace_scopes("../RAILS")
    assert_equal ["OPENBSD"], Master::CLI::CommandRegistry.execution_trace_scopes("../OPENBSD")
    assert_equal %w[MASTER RAILS], Master::CLI::CommandRegistry.execution_trace_scopes("MASTER RAILS")
    assert_nil Master::CLI::CommandRegistry.execution_trace_scopes("")
  end

  def test_slash_command_target_is_refused_before_any_lane_or_trace_runs
    # /fix /play used to announce, pick a lane and model, then crash the
    # execution trace on "scope does not exist" and leave tree reasoning
    # inconclusive in the same run (2026-11-17).
    refusal = Master::CLI::CommandRegistry.command_target_refusal("/play")
    assert_match(%r{\A/play is a command of this CLI, not a /fix target}, refusal)
    assert_includes refusal, "one path inside a governed tree"

    assert_nil Master::CLI::CommandRegistry.command_target_refusal("RAILS")
    assert_nil Master::CLI::CommandRegistry.command_target_refusal("MASTER/lib/io")
    assert_nil Master::CLI::CommandRegistry.command_target_refusal("RAILS/brgen")
    # A multi-segment absolute path is a path spelling, never a command.
    assert_nil Master::CLI::CommandRegistry.command_target_refusal("/tmp/elsewhere")
    # Unknown slash words keep the execution trace's own scope refusal.
    assert_nil Master::CLI::CommandRegistry.command_target_refusal("/notacommand")
    # The argument words ride along in the refusal: "/fix /play shakira".
    assert_match(%r{\A/play is a command}, Master::CLI::CommandRegistry.command_target_refusal("/play shakira"))
  end

  def test_bare_fix_resolves_to_the_current_master_checkout
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::ROOT, resolver.resolve_target("")
    assert_equal Master::REPO_ROOT, resolver.resolve_target("everything")
    assert_equal Master::RAILS_ROOT, resolver.resolve_target("RAILS")
  end

  def test_recursive_tree_globs_resolve_to_the_tree_root
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::RAILS_ROOT, resolver.resolve_target("RAILS/**")
    assert_equal Master::RAILS_ROOT, resolver.resolve_target("RAILS/**/*")
  end

  def test_master_recursive_tree_globs_resolve_to_the_repo_master_root
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::ROOT, resolver.resolve_target("MASTER/**")
    assert_equal Master::ROOT, resolver.resolve_target("MASTER/**/*")
  end

  def test_fix_target_resolver_rejects_paths_outside_governed_trees
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::REPO_ROOT, resolver.resolve_target("../")
    assert_raises(ArgumentError) { resolver.resolve_target("../../") }
    # A bare relative name resolves under MASTER/, so the fixture is an absolute
    # path outside every tree that does not exist either.
    assert_raises(ArgumentError) { resolver.resolve_target("/nonexistent/outside_every_tree.md") }
  end

  def test_fix_target_resolver_rejects_existing_sibling_checkout_paths
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    Dir.mktmpdir("master-sibling-target") do |sibling|
      manifest = File.join(sibling, "Cargo.toml")
      File.write(manifest, "[workspace]\nmembers = []\n")

      assert_raises(ArgumentError) { resolver.resolve_target(sibling) }
      assert_raises(ArgumentError) { resolver.resolve_target(manifest) }
    end
  end

  def test_fix_target_resolver_keeps_existing_governed_files
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::ROOT, resolver.resolve_target("MASTER")
    assert_equal File.join(Master::RAILS_ROOT, "brgen"), resolver.resolve_target("RAILS/brgen")
  end

  def test_fix_target_resolver_accepts_master_relative_internal_paths
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal File.join(Master::ROOT, "lib", "io"), resolver.resolve_target("lib/io")
  end

  def test_openbsd_recursive_tree_globs_resolve_to_the_tree_root
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    openbsd = File.join(Master::REPO_ROOT, "OPENBSD")
    assert_equal openbsd, resolver.resolve_target("OPENBSD/**")
    assert_equal openbsd, resolver.resolve_target("OPENBSD/**/*")
  end

  # BIZ joined the governed trees (2026-11-07): the whole-checkout list is five
  # names, and every subset short of it is a queue the registry splits.
  def test_all_five_tree_names_resolve_to_the_pub5_root
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    assert_equal Master::REPO_ROOT, resolver.resolve_target("MASTER RAILS OPENBSD STUDIO BIZ")
    assert_equal Master::REPO_ROOT, resolver.resolve_target("openbsd, rails, master, studio, biz")
  end

  def test_a_partial_tree_list_is_a_queue_the_registry_splits
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    # resolve_target answers one path; a list of trees is a queue, and saying so
    # is honest. CommandRegistry#fix_targets is what splits it.
    ["MASTER RAILS", "OPENBSD STUDIO", "MASTER,RAILS"].each do |list|
      error = assert_raises(ArgumentError) { resolver.resolve_target(list) }
      assert_match(/list of trees/, error.message, list)
    end
  end

  def test_an_ungoverned_word_is_refused_by_name
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    error = assert_raises(ArgumentError) { resolver.resolve_target("OPENBSD STUDIO PUB4") }
    assert_match(/PUB4 is not a governed tree/, error.message)
    refute_match(/OPENBSD STUDIO PUB4/, error.message)
    assert_match(/MASTER, RAILS, OPENBSD, STUDIO, BIZ/, error.message)
  end

  def test_a_nonexistent_path_under_a_governed_prefix_is_not_a_target
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    # A governed prefix matched by text alone is not a directory anyone meant.
    assert_raises(ArgumentError) { resolver.resolve_target("MASTER/MASTER RAILS") }
  end

  def test_fix_targets_splits_every_governed_subset
    {
      "OPENBSD STUDIO" => %w[OPENBSD STUDIO],
      "MASTER RAILS" => %w[MASTER RAILS],
      "openbsd, studio" => %w[OPENBSD STUDIO],
      "MASTER RAILS OPENBSD STUDIO BIZ" => %w[MASTER RAILS OPENBSD STUDIO BIZ],
    }.each do |raw, expected|
      targets = Master::CLI::CommandRegistry.send(:fix_targets, raw, root: Master::REPO_ROOT)
      assert_equal expected.map { |tree| File.join(Master::REPO_ROOT, tree) }, targets, raw
    end
  end

  def test_fix_targets_keeps_an_ungoverned_list_as_one_path
    # Not a queue and not a valid path: fix_targets does not silently invent a
    # directory, it hands the single path on for resolve_target to refuse.
    targets = Master::CLI::CommandRegistry.send(:fix_targets, "OPENBSD PUB4", root: Master::REPO_ROOT)
    assert_equal ["OPENBSD PUB4"], targets
  end

  def test_check_chain_recognizes_all_five_tree_names
    assert_equal %w[MASTER RAILS OPENBSD STUDIO BIZ],
                 Operator::CheckChain.trees_for_target("MASTER RAILS OPENBSD STUDIO BIZ")
    assert_equal %w[MASTER RAILS OPENBSD STUDIO BIZ],
                 Operator::CheckChain.trees_for_target("openbsd,rails,master,studio,biz")
  end

  def test_check_chain_resolves_default_and_dot_to_master_only
    assert_equal ["MASTER"], Operator::CheckChain.trees_for_target("")
    assert_equal ["MASTER"], Operator::CheckChain.trees_for_target(".")
    assert_equal ["MASTER"], Operator::CheckChain.trees_for_target("master")
    assert_equal %w[MASTER RAILS OPENBSD STUDIO BIZ], Operator::CheckChain.trees_for_target("all")
    assert_equal %w[MASTER RAILS OPENBSD STUDIO BIZ], Operator::CheckChain.trees_for_target("everything")
  end

  def test_check_chain_resolves_master_relative_internal_paths
    assert_equal ["MASTER"], Operator::CheckChain.trees_for_target("lib/io")
  end

  def test_studio_recursive_tree_globs_resolve_to_the_tree_root
    resolver = Class.new do
      include Master::CLI::Pipeline::TargetResolver
      def initialize(root) = @root = root
    end.new(Master::ROOT)

    studio = File.join(Master::REPO_ROOT, "STUDIO")
    assert_equal studio, resolver.resolve_target("STUDIO/**")
    assert_equal studio, resolver.resolve_target("STUDIO/**/*")
  end

  def test_scan_request_resolves_all_four_trees_from_repo_root
    {
      "MASTER/lib" => File.join(Master::ROOT, "lib"),
      "RAILS/__shared" => File.join(Master::RAILS_ROOT, "__shared"),
      "OPENBSD/mirror/etc" => File.join(Master::REPO_ROOT, "OPENBSD", "mirror", "etc"),
      "STUDIO/lora" => File.join(Master::REPO_ROOT, "STUDIO", "lora"),
    }.each do |target, expected_root|
      request = Master::CLI::Scan::Request.new(scanner: nil, root: Master::ROOT, arg: target)
      assert_equal expected_root, request.send(:target_arg), target
    end
  end

  def test_check_verification_is_read_only
    seen = []
    result = Operator::CheckChain.stub(
      :report,
      ->(_selected, scan_only:, trees:, return_results:) { seen << { scan_only:, trees:, return_results: }; [0, []] },
    ) do
      Operator::CheckChain.verify_fix(target: "RAILS")
    end

    assert_equal [true], seen.map { |row| row[:scan_only] }
    assert_equal [true], seen.map { |row| row[:return_results] }
    assert_equal ["RAILS"], seen.map { |row| row[:trees] }.first
    assert_equal [0, []], result
  end

  def test_fix_preview_includes_structural_plan_and_order
    loop = build_loop([])
    sweep = Object.new
    sweep.define_singleton_method(:preview) do |target:, run_id:|
      [{ problem_id: "p1", candidate_operations: %w[split simplify], target:, run_id: }]
    end
    loop.instance_variable_set(:@sweeps, [sweep])

    result = loop.preview(@root)

    assert_equal [%w[split simplify]], result.value!.fetch(:structure).map { |row| row.fetch(:candidate_operations) }
    assert_equal Master.law("transformation_policy").fetch("order"), result.value!.fetch(:transformation_order)
  end

  # Every byte of the checkout, .git included (HEAD, refs, index). mtimes are
  # left out on purpose: a read may touch an atime, but no content may change.
  def checkout_digest(root)
    Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).sort.filter_map do |path|
      next if File.directory?(path)

      [path.delete_prefix(root), Digest::SHA256.file(path).hexdigest]
    end
  end

  def commit_fixture!
    system("git", "-C", @root, "add", "-A", out: File::NULL, err: File::NULL)
    system("git", "-C", @root, "-c", "user.name=t", "-c", "user.email=t@example.test",
           "commit", "-qm", "base", out: File::NULL, err: File::NULL)
  end

  def test_preview_leaves_the_checkout_byte_identical
    File.write(File.join(@root, "tracked.rb"), "puts 1\n")
    commit_fixture!
    File.write(File.join(@root, "untracked.rb"), "puts 2\n")
    loop = build_loop([{ rule: "TEST_RULE", file: File.join(@root, "tracked.rb"), line: 1, message: "x" }])
    before = checkout_digest(@root)

    assert loop.preview(@root).ok?
    assert_equal before, checkout_digest(@root), "preview changed the checkout"
  end

  def test_preview_defers_assembling_the_repair_preamble
    calls = 0
    build_preamble = -> { calls += 1; "  soul and repair protocol  " }

    Master::Fix::FixLoop.stub(:preamble_from_soul, build_preamble) do
      loop = build_loop([])
      assert loop.preview(@root).ok?
      runner = loop.instance_variable_get(:@pass_runner)
      runner.research_brief = "  research brief  "
      assert_equal 0, calls

      assert_equal "soul and repair protocol\n\nresearch brief", runner.repair_preamble
      runner.research_brief = nil
      assert_equal "  soul and repair protocol  ", runner.repair_preamble
      assert_equal 1, calls
    end
  end

  def test_dry_run_does_not_run_mutating_check_verification
    File.write(File.join(@root, "tracked.rb"), "puts 1\n")
    commit_fixture!
    File.write(File.join(@root, "untracked.rb"), "puts 2\n")
    before = checkout_digest(@root)

    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { flunk("dry-run attempted delivery") }
    fix_loop.define_singleton_method(:run) { |target, **| flunk("dry-run started the repair") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 1, laws: { "RULE" => 1 }, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    Operator::CheckChain.stub(:verify_fix, ->(**) { flunk("dry-run reached CheckChain.verify_fix") }) do
      Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
        result = Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: @root, bus: nil,
          ctx: { args: ". --dry-run --no-aesthetic" }
        )

        assert_includes result, "preview:"
      end
    end

    assert_equal before, checkout_digest(@root), "dispatcher dry-run changed checkout content, .git, index or untracked files"
  end

  def test_dispatch_announces_read_only_mode_before_preflight
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { flunk("dry-run attempted delivery") }
    fix_loop.define_singleton_method(:run) { |target, **| flunk("dry-run started repair") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 0, laws: {}, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])
    events = []

    Master::Trace::Dmesg.stub(
      :status,
      ->(unit, message, **_options) { events << [:status, unit, message] },
    ) do
      Master::CLI::CommandRegistry.stub(
        :observe,
        ->(*) { events << [:observe]; "clean" },
      ) do
        result = Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: @root, bus: nil,
          ctx: { args: ". --dry-run --no-aesthetic" }
        )

        assert_includes result, "preview:"
      end
    end

    expected = [:status, "fix0", "command_mode=repair execution=read-only target=MASTER boundary=no-write-or-publish"]
    assert_equal expected, events.first
    assert_operator events.index(expected), :<, events.index([:observe]),
                    "the operator must see the execution mode before preflight"
  end

  def test_dispatch_announces_mode_before_target_preflight
    events = []
    expected = [:status, "fix0", "command_mode=repair execution=read-only target=MASTER boundary=no-write-or-publish"]

    Master::Trace::Dmesg.stub(
      :status,
      ->(unit, message, **_options) { events << [:status, unit, message] },
    ) do
      Master::Fix::CritiquePin.stub(:focus, nil) do
        Master::CLI::CommandRegistry.stub(
          :fix_targets,
          lambda do |_target, root:|
            assert_equal expected, events.first,
                         "the operator must see mode and write boundary before target preflight"
            raise "preflight sentinel"
          end,
        ) do
          error = assert_raises(RuntimeError) do
            Master::CLI::CommandRegistry.dispatch_fix_parsed(
              scanner: nil, fix_loop: nil, deliberation: nil, root: @root, bus: nil, swarm: nil,
              raw: ". --dry-run", apply: false, critique: true, aesthetic: false, only: nil, target: "."
            )
          end
          assert_equal "preflight sentinel", error.message
        end
      end
    end

    assert_equal expected, events.first
  end

  def test_run_budget_distinguishes_repair_passes_from_read_only_audits
    [ [false, 0], [true, Master::Fix::FixLoop::ABSOLUTE_MAX_PASSES] ].each do |apply, expected_passes|
      observed_passes = nil
      run_budget = lambda do |**kwargs, &block|
        observed_passes = kwargs.fetch(:max_passes)
        block.call
      end
      preflight = ->(*_args, **_kwargs) { raise "preflight sentinel" }

      Master::Fix::RunBudget.stub(:with_shared_run, run_budget) do
        Master::CLI::CommandRegistry.stub(:fix_targets, preflight) do
          error = assert_raises(RuntimeError) do
            Master::CLI::CommandRegistry.dispatch_fix_parsed(
              scanner: nil, fix_loop: nil, deliberation: nil, root: @root, bus: nil, swarm: nil,
              raw: "", apply:, critique: false, aesthetic: false, only: nil, target: "."
            )
          end
          assert_equal "preflight sentinel", error.message
        end
      end

      assert_equal expected_passes, observed_passes
    end
  end

  def test_named_fix_routes_to_write_enabled_repair_and_delivery
    previous_trace = ENV["MASTER_FIX_DEEP_TRACE"]
    ENV["MASTER_FIX_DEEP_TRACE"] = "0"

    captured = {}
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { captured[:published] = true }
    repair = lambda do |_deps, **kwargs|
      captured[:apply] = kwargs.fetch(:apply)
      captured[:target] = kwargs.fetch(:target)
      "repair selected"
    end

    stubs = [
      [Operator::CheckChain, :baseline, {}],
      [Operator::CheckChain, :verify_fix, ->(**) { [0, []] }],
      [Operator::CheckChain, :persist_verified_baselines!, true],
      [Master::CLI::CommandRegistry, :run_pass, repair],
      [Master::Trace::Dmesg, :status, ->(*) {}],
      [Master::Fix::CodeWatch, :requested?, false],
    ]

    stubbed(stubs) do
      result = Master::CLI::CommandRegistry.dispatch_fix_parsed(
        scanner: nil, fix_loop:, deliberation: nil, root: @root, bus: nil, swarm: nil,
        raw: ".", apply: true, critique: nil, aesthetic: false, only: nil, target: "."
      )

      # The run ends with its record: the governed wishlist, after the repair.
      assert_equal true, result.start_with?("repair selected\nwishlist:")
      refute_includes result, "wishlist0: failed"
    end

    assert_equal true, captured[:apply], "named /fix must not be downgraded to preview"
    assert_equal ".", captured[:target]
    assert captured[:published], "a successful write-enabled pass must reach delivery"
  ensure
    previous_trace ? ENV["MASTER_FIX_DEEP_TRACE"] = previous_trace : ENV.delete("MASTER_FIX_DEEP_TRACE")
  end

  def test_fix_status_target_is_single_line_and_bounded
    label = Master::CLI::CommandRegistry.display_fix_target(
      "RAILS\nfix0: mode=write\t\e[31m",
    )

    refute_match(/[\x00-\x1f\x7f]/, label)
    assert_operator label.length, :<=, 80
    assert_includes label, "RAILS fix0: mode=write"
    assert_equal "MASTER", Master::CLI::CommandRegistry.display_fix_target("\n\t")
    assert_equal "all trees", Master::CLI::CommandRegistry.display_fix_target("EVERYTHING")
  end

  def test_fix_runtime_overrides_are_scoped_to_one_dispatch
    guard = Master::Fix::AutofixGuard
    ledger = Master::Fix::RunLedger
    previous_mode = guard.explicit_mode_override
    previous_limit = ledger.max_files_override
    captured = nil

    Master::CLI::CommandRegistry.stub(
      :run_pass,
      lambda do |_deps, **kwargs|
        captured = { mode: guard.mode, limit: ledger.max_files, kwargs: }
        "selected"
      end,
    ) do
      Master::CLI::CommandRegistry.dispatch_fix(
        scanner: nil, fix_loop: nil, deliberation: nil, root: Master::ROOT, bus: nil,
        ctx: { args: "RAILS --autofix=off --max-files=2 --only critique" }
      )
    end

    assert_equal "off", captured.fetch(:mode)
    assert_equal 2, captured.fetch(:limit)
    assert_equal previous_mode, guard.explicit_mode_override
    assert_equal previous_limit, ledger.max_files_override
  ensure
    guard&.restore_mode_override(previous_mode) if defined?(previous_mode)
    ledger&.restore_max_files_override(previous_limit) if defined?(previous_limit)
  end

  def test_fix_only_flag_reaches_the_selected_stage_without_widening
    captured = nil
    Master::CLI::CommandRegistry.stub(
      :run_pass,
      ->(_deps, **kwargs) { captured = kwargs; "selected" },
    ) do
      Master::CLI::CommandRegistry.dispatch_fix(
        scanner: nil, fix_loop: nil, deliberation: nil, root: Master::ROOT, bus: nil,
        ctx: { args: "RAILS --dry-run --only critique" }
      )
    end

    assert_equal "critique", captured[:only]
    assert_equal false, captured[:apply]
  end

  def test_only_critique_is_read_only_even_with_apply_permission
    captured = nil
    Master::CLI::CommandRegistry.stub(
      :run_pass,
      ->(_deps, **kwargs) { captured = kwargs; "selected" },
    ) do
      Master::CLI::CommandRegistry.dispatch_fix(
        scanner: nil, fix_loop: nil, deliberation: nil, root: Master::ROOT, bus: nil,
        ctx: { args: "RAILS --apply --only critique" }
      )
    end

    assert_equal "critique", captured[:only]
    assert_equal false, captured[:apply]
  end

  def test_named_trees_fix_command_runs_each_tree_in_order_and_preserves_check_scope
    repaired = []
    verified = []
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| repaired << target; Master::Result.ok("DONE: clean") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 0, laws: {}, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    Operator::CheckChain.stub(:verify_fix, ->(target:, baseline: nil) { verified << target; [0, []] }) do
      Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
        Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
          ctx: { args: "MASTER RAILS OPENBSD --no-aesthetic --no-critique" }
        )
      end
    end

    # Named trees run one at a time in the order typed, each proved on its own.
    assert_equal %w[MASTER RAILS OPENBSD].map { |tree| File.join(Master::REPO_ROOT, tree) }, repaired
    assert_equal repaired, verified
  end

  # Commits stay local while the run works; the one push comes after every tree
  # has verified, however many trees were named.
  def test_a_multi_tree_fix_publishes_once_after_all_trees_verify
    events = []
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { events << :publish }
    fix_loop.define_singleton_method(:run) { |target, **| events << [:repair, File.basename(target)]; Master::Result.ok("DONE: clean") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 0, laws: {}, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    Operator::CheckChain.stub(:verify_fix, ->(target:, baseline: nil) { events << [:verify, File.basename(target)]; [0, []] }) do
      Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
        Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
          ctx: { args: "MASTER RAILS --no-aesthetic --no-critique" }
        )
      end
    end

    assert_equal 1, events.count(:publish)
    assert_equal :publish, events.last
    assert_equal [[:verify, "MASTER"], [:verify, "RAILS"]], events.grep(Array).select { |e| e.first == :verify }
  end

  def test_final_push_failure_is_delivery_failed_and_does_not_persist_baselines
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { raise IOError, "push token should not appear in the report" }

    result = nil
    no_cache = ->(*) { flunk("failed publish must not cache a delivered baseline") }
    stubs = [
      [Master::CLI::CommandRegistry, :run_pass, ->(_deps, **_kwargs) { "DONE: clean" }],
      [Operator::CheckChain, :baseline, ->(target:) { {} }],
      [Operator::CheckChain, :verify_fix, ->(target:, baseline:) { [0, []] }],
      [Operator::CheckChain, :persist_verified_baselines!, no_cache],
      [Operator::CheckChain, :clear_verified_fix_snapshots!, nil],
    ]

    stubbed(stubs) do
      result = Master::CLI::CommandRegistry.dispatch_fix(
        scanner: nil, fix_loop:, deliberation: nil, root: Master::ROOT, bus: @bus,
        ctx: { args: "MASTER RAILS --no-aesthetic --no-critique" }
      )
    end

    assert_instance_of Master::Result::Err, result
    assert_equal :delivery_failed, result.category
    assert_match(/\ADELIVERY_FAILED: final publish failed after verification \(IOError\)\z/, result.message)
    refute_includes result.message, "push token"
  end

  def test_fix_does_not_start_repair_when_read_only_baseline_mutates
    fix_loop = Object.new
    fix_loop.define_singleton_method(:run) { |*| flunk("repair must not start after the proof changed the checkout") }

    result = nil
    Operator::CheckChain.stub(:baseline_scope_key, ->(*) { "RAILS" }) do
      Operator::CheckChain.stub(
        :baseline,
        ->(**) { raise Operator::CheckChain::BaselineMutation, "read-only pre-repair proof changed 1 path: MASTER/lib/changed.rb" },
      ) do
        result = Master::CLI::CommandRegistry.run_fix_target(
          scanner: Object.new, fix_loop:, root: Master::ROOT, deliberation: nil, bus: nil, swarm: nil,
          target: "RAILS", writes_requested: true, effective_critique: false, critique: false,
          aesthetic: false, only: "fix"
        )
      end
    end

    assert_instance_of Master::Result::Err, result
    assert_equal :validation, result.category
    assert_match(/pre-repair proof blocked/, result.message)
    assert_includes result.message, "MASTER/lib/changed.rb"
  end

  def test_fix_reenters_after_check_repairs_until_the_tree_stabilises
    verified = []
    states = [[0, ["RAILS/app/models/item.rb"]], [0, []]]
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| Master::Result.ok("DONE: clean") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 0, laws: {}, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    result = Operator::CheckChain.stub(:verify_fix, ->(target:, baseline: nil) { verified << target; states.shift }) do
      Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
        Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
          ctx: { args: "RAILS --no-aesthetic --no-critique --trace" }
        )
      end
    end

    assert_equal 2, verified.size
    assert_equal "RAILS", verified.first
    assert_includes result, "DONE: clean"
  end

  def test_critique_stage_calls_council_directly_without_reentering_pipeline
    captured = nil
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    scanner = Object.new
    deliberation = Object.new
    bus = Object.new

    refute Master::CLI::CommandRegistry.respond_to?(:dispatch_critique), "the critique adapter came back"
    begin
      Master::CLI::CouncilCrit.stub(
        :run,
        lambda do |root:, deliberation:, bus:|
          captured = { root:, deliberation:, bus: }
          Master::Result.ok("critique: ok")
        end,
      ) do
        pass = Master::CLI::Pipeline::Pass.new(
          scanner:,
          fix_loop:,
          root: Master::ROOT,
          deliberation:,
          bus:,
        )
        assert_equal "critique: ok", pass.send(:deliberation_critique, Master::ROOT)
      end
    end

    assert_equal Master::ROOT, captured[:root]
    assert_equal deliberation, captured[:deliberation]
    assert_equal bus, captured[:bus]
  end

  def test_fix_reports_execution_trace_failure_as_validation_error
    trace_result = Struct.new(:clean?, :summary, :failures).new(
      false,
      "execution_trace: failed",
      ["MASTER/test/broken.rb: syntax failed: Prism::ParseError"],
    )
    fake_trace = Object.new
    fake_trace.define_singleton_method(:run) { trace_result }

    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| flunk("repair started after failed preflight") }
    scanner = Object.new
    scanner.define_singleton_method(:scan) { |*| Master::Result.ok([]) }
    scanner.define_singleton_method(:scan_dir) { |*| Master::Result.ok([]) }

    saved = ENV.delete("MASTER_FIX_DEEP_TRACE")
    result = Master::Fix::ExecutionTrace.stub(:new, ->(**) { fake_trace }) do
      Master::CLI::CommandRegistry.dispatch_fix(
        scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
        ctx: { args: "RAILS --no-aesthetic --no-critique" }
      )
    end

    assert_instance_of Master::Result::Err, result
    assert_equal :validation, result.category
    assert_includes result.message, "execution trace failed"
  ensure
    ENV["MASTER_FIX_DEEP_TRACE"] = saved if saved
  end

  def test_fix_runs_deep_execution_trace_before_repair
    order = []
    fake_trace = Object.new
    fake_trace.define_singleton_method(:run) do
      order << :trace
      Struct.new(:clean?, :summary, :failures).new(true, "execution_trace: clean", [])
    end

    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) do |target, **|
      order << :repair
      Master::Result.ok("DONE: clean")
    end
    scanner = Object.new
    scanner.define_singleton_method(:scan) { |*| Master::Result.ok([]) }
    scanner.define_singleton_method(:scan_dir) { |*| Master::Result.ok([]) }

    saved = ENV.delete("MASTER_FIX_DEEP_TRACE")
    result = Master::Fix::ExecutionTrace.stub(:new, ->(**) { fake_trace }) do
      Operator::CheckChain.stub(:verify_fix, ->(**) { [0, []] }) do
        Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
          Master::CLI::CommandRegistry.dispatch_fix(
            scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
            ctx: { args: "RAILS --no-aesthetic --no-critique" }
          )
        end
      end
    end

    assert_equal [:trace, :repair], order
    assert_includes result, "DONE: clean"
  ensure
    ENV["MASTER_FIX_DEEP_TRACE"] = saved if saved
  end

  # Applies each [owner, method, value] stub in turn around the block, so a test does not nest them.
  def stubbed(stubs, &block)
    return block.call if stubs.empty?

    (owner, name, value), *rest = stubs
    owner.stub(name, value) { stubbed(rest, &block) }
  end

  def test_proof_resolves_the_foreign_operator_namespace
    pass = Master::CLI::Pipeline::Pass.allocate
    name, runner = pass.proof_runner(Master::ROOT)

    assert_equal "MASTER", name
    assert_respond_to runner, :call
  end

  # A file or directory inside a tree proves with the tests that map to it; only the tree
  # itself runs the whole suites. One file once took the full thirty-minute suite per pass.
  def test_a_narrower_target_proves_with_its_own_tests_not_the_whole_suite
    pass = Master::CLI::Pipeline::Pass.allocate
    target = File.join(Master::ROOT, "lib", "cli", "fold_risk.rb")
    ran = []
    Operator::CheckChain.stub(:capture, ->(*cmd, **) { ran << cmd; [true, ["ok"], 0] }) do
      name, runner = pass.proof_runner(target)
      ok, = runner.call

      assert_equal "MASTER tests for fold_risk.rb", name
      assert ok
    end

    assert_equal 1, ran.size
    assert_equal ["test", target], ran.first.last(2)
    refute_includes ran.first.join(" "), "--profile=ci", "the whole suite is not run for one file"
  end

  def test_a_target_no_test_maps_to_is_not_a_failed_repair
    pass = Master::CLI::Pipeline::Pass.allocate
    Operator::CheckChain.stub(:capture, ->(*_cmd, **) { [false, ["test0: failed, no suite maps to lib/x.rb"], 1] }) do
      _name, runner = pass.proof_runner(File.join(Master::ROOT, "lib", "x.rb"))
      ok, = runner.call

      assert ok
    end
  end

def test_a_named_stage_list_without_source_leaves_rails_with_no_proof_runner
  pass = Master::CLI::Pipeline::Pass.allocate
  rails = File.join(Master::RAILS_ROOT, "brgen", "engines", "dating")
  previous = ENV.delete("MASTER_FIX_CHECK_STAGES")

  assert_equal "rails checks", pass.proof_runner(rails).first

  ENV["MASTER_FIX_CHECK_STAGES"] = "lexical,sprawl"

  assert_nil pass.proof_runner(rails)
  assert_equal "MASTER", pass.proof_runner(Master::ROOT).first

  ENV["MASTER_FIX_CHECK_STAGES"] = "source"

  assert_equal "rails checks", pass.proof_runner(rails).first
ensure
  previous ? ENV["MASTER_FIX_CHECK_STAGES"] = previous : ENV.delete("MASTER_FIX_CHECK_STAGES")
end

  def test_fix_wraps_the_full_lifecycle_in_trace_verbosity
    levels = []
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| Master::Result.ok("DONE: clean") }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    Master::Trace::Dmesg.stub(:with_verbosity, ->(level, &block) { levels << level; block.call }) do
      Operator::CheckChain.stub(:verify_fix, ->(target:, baseline: nil) { [0, []] }) do
        Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
          Master::CLI::CommandRegistry.dispatch_fix(
            scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
            ctx: { args: "RAILS --no-aesthetic --no-critique --trace" }
          )
        end
      end
    end

    # The mode line and the lifecycle are each wrapped, so the level repeats; it is always trace.
    assert_equal ["trace"], levels.uniq
  end

  def test_fix_surfaces_a_check_failure_when_it_makes_no_changes
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| Master::Result.ok("DONE: clean") }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    result = Operator::CheckChain.stub(:verify_fix, ->(target:, baseline: nil) { [1, []] }) do
      Master::CLI::CommandRegistry.stub(:observe, ->(*) { "clean" }) do
        Master::CLI::CommandRegistry.dispatch_fix(
          scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
          ctx: { args: "RAILS --no-aesthetic --no-critique" }
        )
      end
    end

    assert_instance_of Master::Result::Err, result
    assert_equal :validation, result.category
    assert_equal "check verification did not pass (status 1)", result.message
  end

  # 2-4. /fix observes, repairs what the reading found, and observes again.
  def test_fix_observes_repairs_and_observes_again
    seen = []
    repaired = []
    fix_loop = Object.new
    fix_loop.define_singleton_method(:publish_pending!) { :nothing_to_publish }
    fix_loop.define_singleton_method(:run) { |target, **| repaired << target; Master::Result.ok("DONE: clean") }
    fix_loop.define_singleton_method(:preview) { |_| Master::Result.ok(total: 0, laws: {}, files: {}) }
    scanner = Object.new
    def scanner.scan(*) = Master::Result.ok([])
    def scanner.scan_dir(*) = Master::Result.ok([])

    # The proof after a writing pass is MASTER's whole suite, which holds this
    # test; stubbed, so the test measures the pass rather than the suite.
    suites = ->(*) { [true, ["suites: 1/1 green"], 0] }
    # verify_fix would run the real check stages in a subprocess; this test is about the pass.
    out = Operator::CheckChain.stub(:verify_fix, ->(**) { [0, []] }) do
      Operator::CheckChain.stub(:suites, suites) do
        Master::CLI::CommandRegistry.stub(:observe, ->(*, **kw) { seen << kw[:ctx][:args]; "clean" }) do
          Master::CLI::CommandRegistry.dispatch_fix(
            scanner:, fix_loop:, deliberation: nil, root: Master::ROOT, bus: nil,
            ctx: { args: "lib/io --no-aesthetic --no-critique" }
          )
        end
      end
    end

    assert_equal 2, seen.size, "a fix observes before and after the repair"
    assert_equal 1, repaired.size, "the repair runs between the two readings"
    assert_match(/^obs0 at review0: observe$/, out.lines.map(&:chomp).join("\n"))
    assert_match(/^obs1 at review0: re-observe$/, out.lines.map(&:chomp).join("\n"))
  end

  # A suite run as a proof holds tests that run /fix; their proof must not
  # start the suites again, or each level spawns the next without end.
  def test_a_proof_started_inside_a_proof_is_skipped
    pass = Master::CLI::Pipeline::Pass.allocate
    ran = false
    saved = ENV["MASTER_IN_PROOF"]
    ENV["MASTER_IN_PROOF"] = "1"
    name, body = Operator::CheckChain.stub(:suites, ->(*) { ran = true; [true, [], 0] }) do
      pass.send(:proof_section, Master::ROOT)
    end

    assert_equal "proof", name
    assert_match(/already inside a proof run/, body) # source-assertion: ok — the section proof_section returned
    refute ran, "the nested proof ran the suites"
  ensure
    ENV["MASTER_IN_PROOF"] = saved
  end

  # Contribution checks may remain inconclusive outside /fix, but a proof that
  # measured nothing cannot certify the repaired tree. The proof owns strictness
  # for its duration and restores the environment afterwards.
  def test_rails_proof_blocks_inconclusive_measurements_inside_a_proof
    pass = Master::CLI::Pipeline::Pass.allocate
    _name, runner = pass.proof_runner(Master::RAILS_ROOT)
    previous_strict = ENV["CHECK_STRICT_INCONCLUSIVE"]
    # test_helper.rb sets MASTER_IN_PROOF for the whole suite; the ordinary
    # call below must run outside a proof, so the flag is lifted for this test.
    previous_proof = ENV.delete("MASTER_IN_PROOF")
    ENV.delete("CHECK_STRICT_INCONCLUSIVE")
    strict_calls = []
    inconclusive = lambda do |strict_inconclusive: false, **|
      strict_calls << strict_inconclusive
      [false, ["deploy_drift measured nothing"], 3]
    end

    ok, out = Operator::CheckChain.stub(:rails_checks, inconclusive) { runner.call }
    assert ok, "ordinary contribution mode should preserve its inconclusive policy"
    assert_match(/CHECK_STRICT_INCONCLUSIVE/, out.last)

    ok, out = pass.send(:inside_proof) do
      Operator::CheckChain.stub(:rails_checks, inconclusive) { runner.call }
    end
    refute ok, "an inconclusive check passed a proof"
    assert_match(/forbids passing/, out.last)
    assert_equal [false, true], strict_calls, "the proof did not request strict child-check handling"
    assert_nil ENV["CHECK_STRICT_INCONCLUSIVE"], "the proof did not restore its strictness override"

    failed = ->(**) { [false, ["port_inventory failed"], 1] }
    ok, = Operator::CheckChain.stub(:rails_checks, failed) { runner.call }
    refute ok, "a failed check passed the proof"
  ensure
    previous_strict.nil? ? ENV.delete("CHECK_STRICT_INCONCLUSIVE") : ENV["CHECK_STRICT_INCONCLUSIVE"] = previous_strict
    ENV["MASTER_IN_PROOF"] = previous_proof if previous_proof
  end

  def test_a_repair_proof_sweeps_only_the_apps_its_paths_belong_to
    pass = Master::CLI::Pipeline::Pass.allocate
    scoped = lambda do |paths|
      pass.stub(:rails_repair_paths, paths) { pass.send(:proof_surfaces) }
    end

    assert_nil scoped.call([]), "the pre-repair proof sweeps every app"
    assert_equal %w[amber], scoped.call(["RAILS/amber/app/views/home/index.html.erb"])
    assert_equal %w[master], scoped.call(["MASTER/web/index.html"])
    assert_nil scoped.call(["RAILS/amber/app/a.rb", "RAILS/test/x_test.rb"]), "an unowned path could move any page"
  end

  def test_rails_checks_narrow_the_sweep_to_named_surfaces
    envs = []
    capture = ->(*_cmd, env:, **) { envs << env; [true, [], 0] }
    Operator::CheckChain.stub(:capture, capture) do
      Operator::CheckChain.rails_checks(scan_only: true, surfaces: %w[amber brgen])
      Operator::CheckChain.rails_checks(scan_only: true)
    end

    assert_equal "amber,brgen", envs.first.fetch("CHECK_SURFACES")
    refute envs.last.key?("CHECK_SURFACES")
  end

  def test_rails_checks_launches_a_runner_that_exists
    seen = nil
    capture = ->(*cmd, **) { seen = cmd; [true, [], 0] }
    Operator::CheckChain.stub(:capture, capture) { Operator::CheckChain.rails_checks(scan_only: true) }

    script = seen.map(&:to_s).find { |arg| arg.end_with?("runner.rb") }
    refute_nil script, "rails_checks launched no runner.rb"
    assert File.file?(script), "rails_checks launches #{script}, which does not exist"
  end

  def test_rails_fix_verification_runs_premerge_after_the_repair_aware_runner
    calls = []
    capture = ->(*cmd, chdir: nil, env: {}, **) {
      calls << { cmd:, chdir:, env: }
      [true, ["ok"], 0]
    }

    Operator::CheckChain.stub(:capture, capture) do
      ok, _body, status = Operator::CheckChain.rails_verification(scan_only: true)
      assert ok
      assert_equal 0, status
    end

    assert_equal 2, calls.size
    assert calls.first[:cmd].any? { |arg| arg.to_s.end_with?("runner.rb") }
    assert calls.last[:cmd].any? { |arg| arg.to_s.end_with?("MASTER/tools/rails/premerge.rb") }
    assert_equal File.join(Master::REPO_ROOT, "RAILS"), calls.last[:chdir]
    assert_equal "1", calls.last[:env]["MASTER_FIX_VERIFY"]
  end

  def test_rails_source_stage_uses_the_full_verification_path
    stage = Operator::CheckChain.stages(scan_only: true, trees: ["RAILS"])
                         .find { |candidate| candidate.name == "source" }
    refute_nil stage
    seen = nil

    Operator::CheckChain.stub(:rails_verification, ->(**args) { seen = args; [true, [], 0] }) do
      ok, _body, status = stage.run.call
      assert ok
      assert_equal 0, status
    end

    assert_equal({ scan_only: true, strict_inconclusive: false, pre_repair: false }, seen)
  end

  def test_a_proof_marks_its_children_and_restores_the_parent
    pass = Master::CLI::Pipeline::Pass.allocate
    saved = ENV.delete("MASTER_IN_PROOF")

    assert_equal "1", pass.send(:inside_proof) { ENV["MASTER_IN_PROOF"] }
    assert_nil ENV["MASTER_IN_PROOF"]
  ensure
    ENV["MASTER_IN_PROOF"] = saved
  end

  # The loop builds its own council: the test below injects one, and an
  # injected double would pass just as well against a loop that never built it.
  def test_preflight_runs_before_scanner_and_can_stop_parser_cascades
    path = File.join(@root, "broken.rb")
    File.write(path, "def broken(\n")

    scanner_called = false
    scanner = Object.new
    scanner.define_singleton_method(:scan) { |*| scanner_called = true; raise "scanner should not run" }

    preflight = Master::Fix::Preflight.new(root: @root)
    loop = Master::Fix::FixLoop.new(
      laws: [StubRule.new("TEST_RULE", :warning)],
      agent: OpenCircuitAgent.new,
      scanner:,
      root: @root,
      bus: @bus,
      git: StubGit.new,
    )
    runner = loop.instance_variable_get(:@pass_runner)
    runner.instance_variable_set(:@preflight, preflight)

    violations = runner.send(:violations_for, path)

    assert_equal "PREFLIGHT", violations.first[:law]
    refute scanner_called
  end

  def test_a_fix_loop_carries_a_council_of_its_own
    runner = build_loop([]).instance_variable_get(:@pass_runner)

    assert_instance_of Master::Fix::FixLoop::CouncilRound, runner.instance_variable_get(:@council)
  end

  def test_a_fix_loop_builds_a_visual_pass
    runner = build_loop([]).instance_variable_get(:@pass_runner)

    assert_instance_of Master::Fix::VisualPass, runner.instance_variable_get(:@visual_pass)
  end

  # 9. The council argues inside the loop, and 11: its pick reaches the repair.
  def test_the_council_runs_inside_the_pass_and_its_picks_reach_the_repair
    council = Object.new
    asked = []
    council.define_singleton_method(:run) do |files:, pass:, deadline:|
      asked << { files:, pass: }
      { feedback: [{ feedback: "the name hides the intent" }], cherry_picks: ["rename the flag to what it checks"] }
    end
    loop = build_loop([{ rule: "TEST_RULE", file: File.join(@root, "dummy.yml"), line: 1, message: "x" }],
                      council:)
    runner = loop.instance_variable_get(:@pass_runner)

    loop.run(@root, max_passes: 1)

    refute_empty asked, "the council never ran inside the pass"
    preamble = runner.send(:council_preamble, { cherry_picks: ["rename the flag to what it checks"] })
    assert_includes preamble, "rename the flag to what it checks"
    assert_nil runner.send(:council_preamble, { cherry_picks: [] })
  end

  def test_fix_council_uses_hard_review_briefing
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)
    briefing = round.send(:hard_briefing, [File.join(@root, "dummy.yml")])

    assert_includes briefing, "hard critique"
    assert_includes briefing, "authority"
    assert_includes briefing, "bypasses"
    assert_includes briefing, "verification"
    assert_includes briefing, "inversion"
    assert_includes briefing, "product experience"
    assert_includes briefing, "trust and stewardship"
    assert_includes briefing, "cross-product coherence"
    assert_includes briefing, "polish discipline"
    assert_includes briefing, "dummy.yml"
  end

  def test_hard_review_disable_is_runtime_safe
    previous = ENV["MASTER_FIX_HARD_CRITIQUE"]
    ENV["MASTER_FIX_HARD_CRITIQUE"] = "0"
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)

    result = round.send(:critique, [File.join(@root, "dummy.yml")])

    assert_predicate result, :ok?
    assert_equal [], result.value![:cherry_picks]
  ensure
    previous.nil? ? ENV.delete("MASTER_FIX_HARD_CRITIQUE") : ENV["MASTER_FIX_HARD_CRITIQUE"] = previous
  end

  def test_hard_critique_inconclusive_evidence_is_not_reported_as_completed
    critique = Object.new
    critique.define_singleton_method(:run) do
      Master::Result.ok(status: :inconclusive, reason: "all probes are inconclusive", issues: [], cherry_picks: [])
    end
    round = Master::Fix::FixLoop::CouncilRound.new(agent: Object.new, root: @root, bus: @bus)

    result = Master::Review::Council::Critique.stub(:new, ->(**_options) { critique }) do
      round.send(:critique, [File.join(@root, "dummy.yml")])
    end

    assert_predicate result, :err?
    assert_equal :inconclusive, result.category
    event = @bus.events.find { |row| row[:event] == "fix_loop:hard_critique_inconclusive" }
    refute_nil event
    assert_equal "all probes are inconclusive", event[:payload][:reason]
    refute_includes @bus.names, "fix_loop:hard_critique"
  end

  def test_hard_critique_records_a_real_veto_separately_from_inconclusive
    critique = Object.new
    critique.define_singleton_method(:run) do
      Master::Result.err("council: veto from Security\ncritical finding", category: :validation)
    end
    round = Master::Fix::FixLoop::CouncilRound.new(agent: Object.new, root: @root, bus: @bus)

    result = Master::Review::Council::Critique.stub(:new, ->(**_options) { critique }) do
      round.send(:critique, [File.join(@root, "dummy.yml")])
    end

    assert_predicate result, :err?
    event = @bus.events.find { |row| row[:event] == "fix_loop:hard_critique_veto" }
    refute_nil event
    assert_equal "Security", event[:payload][:vetoed_by]
    refute_includes @bus.names, "fix_loop:hard_critique_inconclusive"
    refute_includes @bus.names, "fix_loop:hard_critique"
  end

  def test_skipped_council_pass_records_the_reason
    round = Master::Fix::FixLoop::CouncilRound.new(agent: Object.new, root: @root, bus: @bus)
    round.define_singleton_method(:council_enabled?) { false }

    round.run(files: [File.join(@root, "dummy.yml")], pass: 3, deadline: Time.now + 60)

    event = @bus.events.find { |row| row[:event] == "fix_loop:council_skipped" }
    refute_nil event
    assert_equal 3, event[:payload][:pass]
    assert_equal "source_findings", event[:payload][:trigger]
    assert_equal :council_disabled, event[:payload][:reason]
  end

  def test_council_result_is_passed_into_the_repair_stage
    findings = { feedback: [], cherry_picks: ["dummy.yml line 1: tighten the boundary"] }
    council = Object.new
    council.define_singleton_method(:run) { |files:, pass:, deadline:| findings }
    loop = build_loop(
      [{ rule: "TEST_RULE", file: File.join(@root, "dummy.yml"), line: 1, message: "x" }],
      council:,
    )
    runner = loop.instance_variable_get(:@pass_runner)
    received = nil
    runner.define_singleton_method(:run_llm_stage) do |found, files, pass, deadline, council:|
      received = council
      0
    end

    runner.send(
      :dispatch_llm_stages,
      [{ rule: "TEST_RULE", file: File.join(@root, "dummy.yml"), line: 1, message: "x" }],
      [File.join(@root, "dummy.yml")],
      1,
      Time.now + 60,
      nil,
    )

    assert_equal findings, received, "council findings must reach the repair stage as repair context"
  end

  def test_finish_run_publishes_machine_readable_repair_outcome
    loop = prove(build_loop([]))
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)

    loop.send(:finish_run, Master::Result.ok("DONE: clean"), @root, "run-123", requested: true)
    event = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }

    refute_nil event
    assert_equal "run-123", event[:payload][:task_id]
    assert_equal "code_repair", event[:payload][:capability]
    assert_equal true, event[:payload][:ok]
    assert_equal :done, event[:payload][:state]
  end

  def test_expired_resumed_mission_publishes_timeout_terminal
    commit_fixture!
    loop = build_loop([])
    terminal_rows = []
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:phase_start) { |*| true }
    journal.define_singleton_method(:phase_finish) { |*| true }
    opened = []
    journal.define_singleton_method(:start_or_resume) do |**|
      opened << (opened.empty? ? "run-timeout" : "run-fresh")
      { "id" => opened.last, "remaining_seconds" => 0.0 }
    end
    journal.define_singleton_method(:active_pass) { |_run| nil }
    journal.define_singleton_method(:terminal) do |run_id, state, message:, evidence: nil|
      terminal_rows << { run_id:, state:, message:, evidence: }
    end
    loop.instance_variable_set(:@run_journal, journal)

    deferred = []
    mission = Object.new
    mission.define_singleton_method(:id) { "mission-expired" }
    mission.define_singleton_method(:defer!) { |reason:, retry_key: nil| deferred << reason }
    mission.define_singleton_method(:requeue_if_requested!) { false }

    Master::Fix::RunBudget.stub(:finish_run, ->(**) {}) do
      Master::Io::LaneSelection.stub(:announce, nil) do
        loop.stub(:outcome_guidance, { incremental: false, prediction: nil }) do
          loop.stub(:mission_for, mission) do
            result = loop.run_unlocked(
              @root, max_passes: 1, budget_seconds: 60, incremental: false, requested: false
            )

            assert result.err?
            assert_equal :timeout, result.category
          end
        end
      end
    end

    # The expired run is closed and a fresh one opened; this fixture's journal
    # hands back no budget for the fresh run either, so it ends there.
    assert_equal %w[run-timeout run-fresh], opened
    assert_equal %w[run-timeout run-fresh], terminal_rows.map { |row| row[:run_id] }
    assert_equal :timeout, terminal_rows.first[:state]
    assert_match(/budget exhausted before resume/, terminal_rows.first[:message])
    assert_equal 2, deferred.size
    assert_match(/attempt timeout:/, deferred.first)

    event = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }
    refute_nil event, "an expired resumed run needs the canonical terminal event"
    assert_equal :timeout, event[:payload][:state]
  end

  def test_expired_run_recovers_a_persisted_transaction_before_timeout
    commit_fixture!
    loop = build_loop([])
    terminal_rows = []
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:phase_start) { |*| true }
    journal.define_singleton_method(:phase_finish) { |*| true }
    journal.define_singleton_method(:start_or_resume) do |**|
      { "id" => "run-stranded", "remaining_seconds" => 0.0 }
    end
    journal.define_singleton_method(:active_pass) do |_run|
      { "transaction_id" => "tx-stranded", "pass" => 1 }
    end
    journal.define_singleton_method(:next_pass) { |_run| 2 }
    journal.define_singleton_method(:terminal) do |run_id, state, message:, evidence: nil|
      terminal_rows << { run_id:, state:, message:, evidence: }
    end
    loop.instance_variable_set(:@run_journal, journal)

    recovered_calls = []
    mission = Object.new
    mission.define_singleton_method(:id) { "mission-expired" }
    mission.define_singleton_method(:defer!) { |reason:, retry_key: nil| nil }
    mission.define_singleton_method(:requeue_if_requested!) { false }

    Master::Fix::Transaction::Recovery.stub(:persisted?, true) do
      loop.stub(:resume_active_transaction, lambda { |journal:, run_id:, start_pass:|
        recovered_calls << [run_id, start_pass]
        Master::Result.ok(start_pass)
      }) do
        Master::Fix::RunBudget.stub(:finish_run, ->(**) {}) do
          Master::Io::LaneSelection.stub(:announce, nil) do
            loop.stub(:outcome_guidance, { incremental: false, prediction: nil }) do
              loop.stub(:mission_for, mission) do
                result = loop.run_unlocked(
                  @root, max_passes: 1, budget_seconds: 60,
                  incremental: false, requested: false
                )
                assert result.err?
                assert_equal :timeout, result.category
              end
            end
          end
        end
      end
    end

    assert_equal [["run-stranded", 2]], recovered_calls
    assert_equal :timeout, terminal_rows.first[:state]
  end

  # The journaled half of a run, callable from a test.
  class JournaledLoop < Master::Fix::FixLoop
    public :run_journaled
  end

  # A journal that records its terminal rows and starts every run at pass 1.
  class TerminalJournal
    attr_reader :rows

    def initialize = @rows = []
    def next_pass(_run) = 1
    def phase_start(*) = true
    def phase_finish(*) = true
    def terminal(run_id, state, message:, evidence: nil) = @rows << { run_id:, state:, message:, evidence: }
    def history(**) = []
    def crash(*) = nil
  end

  class PassingReachability
    def verify!(*, **) = true
  end

  def journaled_loop(journal)
    Master::Fix::RunJournal.stub(:new, journal) do
      Master::Fix::Reachability.stub(:new, PassingReachability.new) do
        JournaledLoop.new(laws: [StubRule.new("TEST_RULE", :warning)], agent: OpenCircuitAgent.new,
                          scanner: ConstantScanner.new([]), root: @root, bus: @bus, git: StubGit.new)
      end
    end
  end

  JOURNALED = { files: [], max_passes: 1, budget_seconds: 60, mission: nil, requested: false,
                incremental: false }.freeze

  def run_journal_at(loop, elapsed:, journal_row:)
    budget = Master::Fix::RunBudget
    loop.define_singleton_method(:resume_active_transaction) { |**| Master::Result.ok(1) }

    budget.stub(:elapsed_seconds, elapsed) do
      budget.stub(:finish_run, ->(**) {}) { loop.run_journaled(journal_row, target: @root, **JOURNALED) }
    end
  end

  # The RAILS run of 2026-10-23 crashed "deadline must be positive" when the stages before its
  # first pass had spent the budget. Spent is a timeout the run reports, before any pass.
  def test_a_budget_spent_before_the_first_pass_ends_as_a_timeout_not_a_crash
    journal = TerminalJournal.new
    loop = journaled_loop(journal)
    row = { "id" => "run-spent", "remaining_seconds" => 60.0, "resumed" => false, "budget_clock_at" => 0.0 }

    result = nil
    capture_io { result = run_journal_at(loop, elapsed: 120.0, journal_row: row) }

    assert_equal :timeout, result.category
    assert_match(/spent before pass 1 began/, result.message)
    assert_equal [:timeout], journal.rows.map { |entry| entry[:state] }
  end

  # The command's baseline and first reading ran before the journal opened; they are not the passes'.
  def test_time_spent_before_the_journal_opened_is_not_taken_from_the_passes
    loop = journaled_loop(TerminalJournal.new)
    deadlines = []
    loop.define_singleton_method(:run_passes) do |deadline:, **|
      deadlines << deadline.remaining
      Master::Result.err("stopped", category: :timeout)
    end
    row = { "id" => "run-late", "remaining_seconds" => 60.0, "resumed" => false, "budget_clock_at" => 1800.0 }

    capture_io { run_journal_at(loop, elapsed: 1830.0, journal_row: row) }

    assert_equal 1, deadlines.size
    assert_in_delta 30.0, deadlines.first, 2.0
  end

  def test_failed_resume_recovery_publishes_terminal_and_finishes_budget
    loop = build_loop([])
    terminal_rows = []
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:next_pass) { |_| 1 }
    journal.define_singleton_method(:phase_start) { |*| true }
    journal.define_singleton_method(:phase_finish) { |*| true }
    journal.define_singleton_method(:terminal) do |run_id, state, message:, evidence: nil|
      terminal_rows << { run_id:, state:, message:, evidence: }
    end
    loop.instance_variable_set(:@run_journal, journal)

    lifecycle = []
    mission = Object.new
    mission.define_singleton_method(:defer!) { |reason:, retry_key: nil| lifecycle << [:mission_deferred, reason] }
    mission.define_singleton_method(:requeue_if_requested!) { false }
    recovery_error = Master::Result.err("delivery recovery failed", category: :delivery_failed)
    reachability = loop.instance_variable_get(:@reachability)

    Master::Fix::RunBudget.stub(:begin_run, ->(**) { lifecycle << [:budget_started] }) do
      Master::Fix::RunBudget.stub(:finish_run, ->(reason: "completed", **_) { lifecycle << [:budget_finished, reason] }) do
        reachability.stub(:verify!, true) do
          loop.stub(:resume_active_transaction, recovery_error) do
            result = loop.send(
              :run_journaled,
              { "id" => "run-recovery", "remaining_seconds" => 60.0, "resumed" => false },
              files: [], target: @root, max_passes: 1, budget_seconds: 60,
              mission:, requested: false, incremental: false
            )

            assert result.err?
            assert_equal :delivery_failed, result.category
          end
        end
      end
    end

    assert_equal 1, terminal_rows.size
    assert_equal "run-recovery", terminal_rows.first[:run_id]
    assert_equal :delivery_failed, terminal_rows.first[:state]
    assert_match(/delivery recovery failed/, terminal_rows.first[:message])
    deferred = lifecycle.find { |entry| entry.first == :mission_deferred }
    refute_nil deferred, "a failed recovery attempt must leave the durable mission retryable"
    assert_match(/attempt delivery_failed:/, deferred.last)
    assert lifecycle.any? { |entry| entry.first == :budget_finished },
           "recovery failure must stop the run budget watchdog"

    event = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }
    refute_nil event, "recovery failure needs the canonical terminal event"
    assert_equal :delivery_failed, event[:payload][:state]
  end

  def test_delivery_recovery_cannot_publish_when_operator_holds_delivery
    loop = Master::Fix::FixLoop.allocate
    previous = ENV["MASTER_FIX_NO_PUBLISH"]
    ENV["MASTER_FIX_NO_PUBLISH"] = "1"
    result = loop.send(:retry_delivery, transaction_id: "tx-1", expected_head: "deadbeef")
    assert result.err?
    assert_equal :delivery_failed, result.category
    assert_match(/no-publish/, result.message)
  ensure
    previous.nil? ? ENV.delete("MASTER_FIX_NO_PUBLISH") : ENV["MASTER_FIX_NO_PUBLISH"] = previous
  end

  def test_missing_delivery_manifest_blocks_repair
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@transaction_root, @root)
    journal = Master::Fix::RunJournal.new(root: @root)
    loop.instance_variable_set(:@run_journal, journal)
    row = { "passes" => [{ "pass" => 1, "state" => "delivery_failed", "transaction_id" => "missing" }] }

    result = loop.send(:resume_active_transaction, journal: row, run_id: "r1", start_pass: 1)
    assert result.err?
    assert_equal :delivery_failed, result.category
    assert_match(/manifest missing/, result.message)
  end

  def test_recovered_delivery_is_recorded_before_terminal_manifest_cleanup
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@transaction_root, @root)
    journal = Object.new
    order = []
    journal.define_singleton_method(:pass_finish) { |*args, **| order << :receipt }
    loop.instance_variable_set(:@run_journal, journal)
    pass = { "pass" => 1, "transaction_id" => "tx-1" }
    cleanup = lambda do |**|
      order << :cleanup
      Master::Result.ok(:committed)
    end

    Master::Fix::Transaction::Recovery.stub(:recover!, cleanup) do
      result = loop.send(:settle_recovered_delivery, active_pass: pass, run_id: "r1")
      assert_equal 2, result.value!
    end
    assert_equal [:receipt, :cleanup], order
  end

  def test_pending_delivery_recovery_keeps_delivery_failure_typed
    loop = build_loop([])
    transport_error = Master::Result.err("push refused", category: :infrastructure)

    result = loop.stub(:retry_delivery, transport_error) do
      loop.send(
        :recover_pending_delivery,
        active_pass: { "transaction_id" => "tx-1", "pass" => 1 },
        run_id: "run-delivery", commit: "deadbeef"
      )
    end

    assert result.err?
    assert_equal :delivery_failed, result.category
    assert_match(/delivery recovery failed: push refused/, result.message)
    assert_equal :delivery_failed, loop.send(:terminal_state_for, result)
  end

  def test_terminal_state_preserves_every_typed_outcome
    loop = build_loop([])

    expected = {
      human_decision: :human_decision,
      plateau: :plateau,
      inconclusive: :inconclusive,
      reloading: :reloading,
      failed: :failed,
      delivery_failed: :delivery_failed,
      policy: :blocked,
      validation: :validation_failed,
    }

    expected.each do |category, state|
      result = Master::Result.err("terminal #{category}", category:)
      assert_equal state, loop.send(:terminal_state_for, result), category.to_s
    end
  end

  def test_a_canonical_repo_leaves_a_hashed_outcome_receipt_the_terminal_event_names
    %w[MASTER RAILS OPENBSD STUDIO BIZ].each { |tree| FileUtils.mkdir_p(File.join(@root, tree)) }
    loop = build_loop([])
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)

    loop.send(:finish_run, Master::Result.ok("DONE: clean"), File.join(@root, "MASTER"), "run-9", requested: true)
    payload = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }[:payload]
    receipt = payload[:outcome_receipt]

    assert_equal "MASTER", payload[:target]
    assert_equal "run-9", payload[:run_id]
    body = File.binread(File.join(@root, receipt[:source]))
    assert_equal Digest::SHA256.hexdigest(body), receipt[:sha256]
    assert_equal "run-9", JSON.parse(body).dig("details", "run_id")
  end

  def test_a_partial_workspace_leaves_no_outcome_receipt
    loop = build_loop([])
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)

    loop.send(:finish_run, Master::Result.ok("DONE: clean"), @root, "run-10", requested: true)

    assert_nil @bus.events.find { |row| row[:event] == "fix_loop:terminal" }[:payload][:outcome_receipt]
  end

  def test_low_learned_fix_success_probability_forces_full_scope_on_incremental_runs
    loop = build_loop([])
    seen = []
    cognition = Object.new
    cognition.define_singleton_method(:predict_outcome) do |context:, action:|
      seen << [context, action]
      { status: :learned, samples: 6, success_probability: 0.3 }
    end
    loop.wire_cognition(cognition)

    guidance = loop.send(:outcome_guidance, target: "MASTER", incremental: true)

    assert_equal [["target=MASTER", "/fix"]], seen
    assert_equal false, guidance[:incremental]
    assert_equal :learned, guidance[:prediction][:status]
  end

  # vm23: boot wired cognition through the /fix execution lock, a file the
  # master user cannot open, and the agent container never booted.
  def test_wiring_cognition_at_boot_takes_no_fix_execution_lock
    loop = build_loop([])
    lock = Object.new
    lock.define_singleton_method(:synchronize) { raise Errno::EACCES, ".master/fix-execution.lock" }
    loop.instance_variable_set(:@run_mutex, lock)
    cognition = Object.new

    assert_same loop, loop.wire_cognition(cognition)
    assert_same cognition, loop.instance_variable_get(:@cognition)
  end

  def test_outcome_prior_receipt_refuses_missing_or_malformed_probabilities
    loop = build_loop([])
    base = { status: :learned, samples: 6, success_probability: 0.3 }
    assert_equal 0.3, loop.send(:prior_receipt, base, target: "MASTER").fetch(:success_probability)
    [nil, "0.3", -0.1, 1.1, Float::NAN, Float::INFINITY, Complex(0.3, 1)].each do |value|
      assert_nil loop.send(:prior_receipt, base.merge(success_probability: value), target: "MASTER")
    end
    assert_nil loop.send(:prior_receipt, base.merge(samples: -1), target: "MASTER")
    assert_nil loop.send(:prior_receipt, base.merge(status: :unknown), target: "MASTER")
  end

  def test_sparse_fix_outcome_history_does_not_change_requested_scope
    loop = build_loop([])
    cognition = Object.new
    cognition.define_singleton_method(:predict_outcome) do |context:, action:|
      { status: :insufficient_data, samples: 2, success_probability: 0.25 }
    end
    loop.wire_cognition(cognition)

    guidance = loop.send(:outcome_guidance, target: "MASTER", incremental: true)

    assert_equal true, guidance[:incremental]
  end

  def test_finish_run_does_not_label_human_escalation_as_a_failed_repair
    loop = build_loop([])
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)

    loop.send(:finish_run, Master::Result.ok("HUMAN_DECISION: approval required"), @root, "run-human", requested: true)
    event = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }

    refute_nil event
    assert_equal :human_decision, event[:payload][:state]
    refute event[:payload].key?(:ok), "human escalation is not evidence that repair capability failed"
  end

  def test_finish_run_only_closes_the_journal
    calls = []
    journal = Object.new
    journal.define_singleton_method(:history) { |**| [] }
    journal.define_singleton_method(:crash) { |*| nil }
    journal.define_singleton_method(:terminal) { |*args, **kwargs| calls << [:terminal, args, kwargs] }

    loop = build_loop([])
    loop.instance_variable_set(:@run_journal, journal)

    loop.send(:finish_run, Master::Result.ok("DONE: clean"), @root, "r1", requested: true)

    assert_equal 1, calls.size
    assert_equal :terminal, calls.first.first
  end

  # 6. A clean tree the ground truth agrees with is the one state that says DONE.
  def test_improvement_receipt_keeps_measured_polish_and_external_review_areas
    runner = build_loop([]).instance_variable_get(:@pass_runner)
    runner.send(
      :record_improvement_assessment!,
      pass: 2, findings: 1, files_seen: 12, measured_files: 9,
      domains: %w[code prose visual],
      quality_areas: %w[accessibility editorial interaction],
      external_review_areas: %w[assistive_technology rendered_composition],
    )
    state = runner.instance_variable_get(:@assessment_improvement_state)

    assert_equal %w[accessibility editorial interaction], state[:quality_areas]
    assert_equal %w[assistive_technology rendered_composition], state[:external_review_areas]
    assert_equal %w[code prose visual], state[:domains]
  end

  def test_a_clean_pass_asks_council_for_improvements
    asked = []
    council = Object.new
    council.define_singleton_method(:improve) do |files:, pass:, deadline:|
      asked << { files:, pass: }
      []
    end
    # Three passes: DONE takes two clean readings, so a clean first pass needs a second.
    result = prove(build_loop([], council:)).run(@root, max_passes: 3)

    assert result.ok?
    assert_match(/\ADONE: /, result.value!)
    assert_equal 1, asked.size, "the first clean streak pass should invoke proactive review once"
    refute_empty asked.first[:files]
  end

  def test_unavailable_improvement_council_records_a_proof_gap
    council = Object.new
    council.define_singleton_method(:improve) do |**|
      Master::Result.err("no local model available", category: :inconclusive)
    end
    runner = build_loop([], council:).instance_variable_get(:@pass_runner)
    runner.define_singleton_method(:elevation_findings) { |**| [] }
    found, shed = runner.send(:supplement_with_improvements, [], pass: 1, files: [File.join(@root, "dummy.yml")], deadline: Time.now + 60, consecutive_clean: 0)
    assert_empty found
    assert_nil shed
    assert runner.gaps?
    assert_match(/no local model available/, runner.gaps.fetch(:stage_failures).fetch(:improvements).first)
  end

  def test_dirty_pass_applies_anchored_council_proposals_before_routine_source_fixes
    file = File.join(@root, "dummy.yml")
    proposal = { law: Master::Fix::FixLoop::CouncilRound::IMPROVEMENT_LAW_ID,
                 file:, line: 1, message: "improve intent", severity: :warning }
    council = Object.new
    council.define_singleton_method(:run) { |**| { cherry_picks: ["anchored"], improvements: [proposal] } }
    runner = build_loop([], council:).instance_variable_get(:@pass_runner)
    events = []
    runner.define_singleton_method(:run_improvement_stage) { |findings, **| events << [:improvement, findings] }
    runner.define_singleton_method(:run_visual_stage) { |findings, **| events << [:visual, findings] }
    runner.define_singleton_method(:run_llm_stage) { |findings, *, **| events << [:source, findings] }
    source = { law: "TEST_RULE", file:, line: 1, severity: :warning }
    visual = { law: Master::Fix::VisualPass::LAW_ID, file:, line: 1 }
    routes = { source: [source], improvement: [], visual: [visual], opportunity: [], wishlist: [] }
    runner.stub(:route_findings, routes) do
      runner.send(:dispatch_llm_stages, [source, visual], [file], 1, Time.now + 60, nil)
    end
    assert_equal [[:visual, [visual]], [:improvement, [proposal]], [:source, [source]]], events
    events.clear
    source[:severity] = :error
    runner.stub(:route_findings, routes) do
      runner.send(:dispatch_llm_stages, [source, visual], [file], 1, Time.now + 60, nil)
    end
    assert_equal [[:source, [source]], [:visual, [visual]], [:improvement, [proposal]]], events
  end

  def test_council_run_returns_only_anchored_selected_improvements
    file = File.join(@root, "dummy.yml")
    round = Master::Fix::FixLoop::CouncilRound.new(agent: Object.new, root: @root, bus: @bus)
    value = { cherry_picks: ["dummy.yml line 1: simplify the redundant declaration",
                            "unanchored suggestion"], feedback: [] }
    round.stub(:council_enabled?, true) do
      round.stub(:critique, Master::Result.ok(value)) do
        result = round.run(files: [file], pass: 1, deadline: Time.now + 60)
        assert_equal 1, result.fetch(:improvements).size
        assert_equal file, result.fetch(:improvements).first.fetch(:file)
      end
    end
  end

  def test_structured_council_pick_uses_location_not_claim_references
    file = File.join(@root, "dummy.yml")
    other = File.join(@root, "other.yml")
    File.write(other, "other: true\n")
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)
    pick = "dummy.yml:1 — other.yml line 23 duplicates this — reuse the existing declaration"

    assert_equal [file, 1], round.send(:anchor_for, pick, [file, other])
    wrong = "RAILS/dummy.yml:1 — duplicate declaration — simplify it"
    assert_equal [nil, nil], round.send(:anchor_for, wrong, [file, other])
  end

  def test_structured_council_picks_preserve_distinct_biz_line_anchors
    picks = [
      "BIZ/plan.rb:4 — issue 1 duplicate authority — reuse the owner",
      "BIZ/plan.rb:4 — alternate — remove duplicate branch",
      "BIZ/plan.rb:9 — issue 1 missing validation — validate input"
    ]
    cherry = Master::Review::Council::Critique::CherryPick
    assert_equal [picks[0], picks[2]], cherry.one_per_issue(picks)
  end

  def test_council_improvements_require_a_file_and_line_or_symbol_anchor
    file = File.join(@root, "dummy.yml")
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)
    anchored = round.send(
      :improvement_findings,
      { cherry_picks: ["dummy.yml line 1: simplify the redundant empty declaration"] },
      [file],
    )
    unanchored = round.send(
      :improvement_findings,
      { cherry_picks: ["simplify the redundant empty declaration"] },
      [file],
    )

    assert_equal 1, anchored.size
    assert_equal file, anchored.first[:file]
    assert_equal 1, anchored.first[:line]
    assert_empty unanchored
    assert_equal :improvement, anchored.first[:kind]
  end

  def test_council_line_colon_requires_the_anchored_path
    file = File.join(@root, "dummy.yml")
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)

    anchored = round.send(
      :improvement_findings,
      { cherry_picks: ["dummy.yml:12 simplify the declaration"] },
      [file],
    )
    ambiguous_line = round.send(
      :improvement_findings,
      { cherry_picks: ["Rails 8.2: simplify the declaration"] },
      [file],
    )

    assert_equal 12, anchored.first[:line]
    assert_empty ambiguous_line
  end

  def test_council_repo_root_still_produces_repo_relative_anchors
    file = File.join(@root, "MASTER", "dummy.yml")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "one
" + "two
" + "three
" + "four
" + "five
" + "six
" + "seven
")

    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)
    anchored = round.send(
      :improvement_findings,
      { cherry_picks: ["MASTER/dummy.yml:7 simplify this declaration"] },
      [file],
    )

    assert_equal file, anchored.first[:file]
    assert_equal 7, anchored.first[:line]
  end

  def test_council_allows_narrow_safe_remove_wording
    file = File.join(@root, "dummy.yml")
    round = Master::Fix::FixLoop::CouncilRound.new(agent: nil, root: @root, bus: @bus)

    safe = round.send(
      :improvement_findings,
      { cherry_picks: ["dummy.yml line 1 remove the unused parameter"] },
      [file],
    )
    unsafe = round.send(
      :improvement_findings,
      { cherry_picks: ["dummy.yml line 1 remove the behavior"] },
      [file],
    )

    assert_equal 1, safe.size
    assert_empty unsafe
  end

  def test_audit_critique_uses_the_named_source_and_keeps_proposals_ephemeral
    source = File.join(Master::ROOT, "lib", "core.rb")
    deliberation = Struct.new(:agent).new(Object.new)
    pass = Master::CLI::Pipeline::Pass.new(scanner: nil, fix_loop: nil, root: Master::ROOT, deliberation:)
    captured = nil
    panel = Object.new
    panel.define_singleton_method(:run) do
      Master::Result.ok(coverage: { read: 1, excerpts: 1 }, cherry_picks: [], reason: nil)
    end
    result = Master::Review::Council::Critique.stub(:new, ->(**options) { captured = options; panel }) do
      Master::CLI::Pipeline::Pass.stub(:new, ->(**) { pass }) do
        Master::CLI::CommandRegistry.run_pass({}, target: source, source_critique: true, apply: false, only: "critique")
      end
    end

    assert_equal [source], captured.fetch(:files)
    assert_equal false, captured.fetch(:harvest)
    assert_equal :inconclusive, result.category
    assert_includes result.message, "source coverage is partial"
  end

  def test_pending_wishlist_becomes_part_of_the_next_fix_mission
    FileUtils.mkdir_p(File.join(@root, "lib"))
    File.write(File.join(@root, "lib", "sample.rb"), "module Sample\nend\n")
    # Proposals are claimed against a git HEAD, so the fixture is a repository.
    system("git", "-C", @root, "init", "-q", "-b", "main")
    system("git", "-C", @root, "add", ".")
    system("git", "-C", @root, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "fixture")
    wishlist = Master::Fix::Wishlist.new(root: @root, agent: RecordingAgent.new(<<~YAML))
      - id: boot_boundary
        title: Measure the boot boundary
        rationale: measure the startup seam
        anchor: lib/sample.rb:1
        change: record one deterministic startup receipt
        effort: cheap
        reversibility: reversible
        implementation: next_fix
        evidence: sample.rb exists
        proof:
          - ruby syntax
    YAML
    wishlist.call(state: "done", target: @root, run_id: "r1")

    plan = build_loop([]).send(:mission_plan, target: @root)

    assert_includes plan, "Pending automatic convergence proposals from the durable /fix ledger."
    assert_includes plan, "Measure the boot boundary"
    refute_includes plan, "### 1."
  end

  def test_structural_sweeps_normalise_each_tree_root_to_the_repository
    fix_loop = Master::Fix::FixLoop.allocate
    rails_root = File.join(Master::REPO_ROOT, "RAILS")

    sweeps = fix_loop.send(:build_sweeps, agent: nil, root: rails_root, bus: nil)

    restructure = sweeps.find { |sweep| sweep.is_a?(Master::Fix::RestructureSweep) }
    rename = sweeps.find { |sweep| sweep.is_a?(Master::Fix::RenameSweep) }

    assert_equal Master::REPO_ROOT, restructure.instance_variable_get(:@root)
    assert_equal Master::REPO_ROOT, rename.instance_variable_get(:@repo_root)
  end

  def test_fix_assessment_verification_maps_complete_clean_matrix_to_pass
    loop = build_loop([])
    verification = loop.send(
      :assessment_verification_result,
      run_id: "a" * 20,
      target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => true,
        "verification" => "verified", "matrix_status" => "complete",
      },
      matrix: {
        status: "complete", recorded_cells: 20, finding_cells: 0,
        unassessed_cells: 0, inconclusive_cells: 0,
      },
      provenance_matches: true,
    )

    assert_instance_of Master::Execution::Contract::VerificationResult, verification
    assert_predicate verification, :pass?
    assert_predicate verification, :conclusive?
    assert_equal 20, verification.checked_count
    assert_equal 0, verification.failure_count
    assert_equal Digest::SHA256.hexdigest(@root), verification.scope_digest
  end

  def test_fix_assessment_verification_separates_complete_findings_from_incomplete_coverage
    loop = build_loop([])
    complete_with_findings = loop.send(
      :assessment_verification_result,
      run_id: "b" * 20, target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => true,
        "verification" => "verified", "matrix_status" => "complete",
      },
      matrix: { recorded_cells: 20, finding_cells: 3, unassessed_cells: 0, inconclusive_cells: 0 },
      provenance_matches: true,
    )
    incomplete = loop.send(
      :assessment_verification_result,
      run_id: "c" * 20, target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => true,
        "verification" => "verified", "matrix_status" => "incomplete",
      },
      matrix: { recorded_cells: 18, finding_cells: 2, unassessed_cells: 1, inconclusive_cells: 1 },
      provenance_matches: true,
    )

    assert_equal :fail, complete_with_findings.status
    assert_predicate complete_with_findings, :conclusive?
    assert_equal 3, complete_with_findings.failure_count
    assert_equal :partial, incomplete.status
    refute incomplete.complete
    assert_equal 2, incomplete.unchecked_count
  end

  def test_fix_assessment_verification_does_not_assume_missing_counts_are_zero
    loop = build_loop([])
    verification = loop.send(
      :assessment_verification_result,
      run_id: "f" * 20, target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => true,
        "verification" => "verified", "matrix_status" => "complete",
        "cells" => 20,
      },
      matrix: { status: "complete" },
      provenance_matches: true,
    )

    assert_equal :inconclusive, verification.status
    refute verification.complete
    assert_equal 20, verification.checked_count
    assert_nil verification.failure_count
  end

  def test_fix_assessment_verification_fails_closed_on_missing_readback_or_plan_binding
    loop = build_loop([])
    missing_readback = loop.send(
      :assessment_verification_result,
      run_id: "d" * 20, target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => false,
        "verification" => "unavailable", "matrix_status" => "complete",
      },
      matrix: { recorded_cells: 20, finding_cells: 0, unassessed_cells: 0, inconclusive_cells: 0 },
      provenance_matches: true,
    )
    unbound = loop.send(
      :assessment_verification_result,
      run_id: "e" * 20, target: @root,
      receipt: {
        "status" => "persisted", "readback_verified" => true,
        "verification" => "verified", "matrix_status" => "complete",
      },
      matrix: { recorded_cells: 20, finding_cells: 0, unassessed_cells: 0, inconclusive_cells: 0 },
      provenance_matches: false,
    )

    assert_equal :error, missing_readback.status
    refute missing_readback.complete
    assert_equal :error, unbound.status
    refute unbound.complete
  end

  def test_a_converged_run_is_done
    loop = prove(build_loop([]))
    runner = loop.instance_variable_get(:@pass_runner)
    runner.define_singleton_method(:assessment_matrix_evidence) do
      {
        status: "complete", expected_cells: 20, recorded_cells: 20,
        finding_cells: 0, unassessed_cells: 0, inconclusive_cells: 0,
        quality_contract: { compliance_status: "PASS" },
      }
    end
    council = Object.new
    council.define_singleton_method(:improve) { |**| [] }
    runner.instance_variable_set(:@council, council)
    result = loop.run(@root)

    assert result.ok?
    assert_match(/\ADONE: /, result.value!)

    terminal = @bus.events.find { |row| row[:event] == "fix_loop:terminal" }
    refute_nil terminal
    verification = terminal.fetch(:payload).fetch(:assessment_verification)
    assert_equal "pass", verification.fetch(:status).to_s
    assert_equal 20, verification.fetch(:checked_count)
    record = loop.instance_variable_get(:@run_journal).history(limit: Master::Fix::RunJournal::MAX_RUNS)
                  .find { |row| row["id"] == terminal.fetch(:payload).fetch(:run_id) }
    persisted = record.dig("evidence", "assessment_verification")
    assert_equal verification[:id], persisted.fetch("id")
    assert_equal "pass", persisted.fetch("status")
    assert_equal 20, persisted.fetch("checked_count")
  end

  def test_wishlist_leaves_proposals_unclaimed_without_a_runnable_budget
    wishlist = Object.new
    wishlist.define_singleton_method(:call) { |**| "wishlist: drafted 1" }
    wishlist.define_singleton_method(:pending_count) { |**| 1 }
    wishlist.define_singleton_method(:claimable) { |**| raise "must not claim unavailable work" }

    loop = build_loop([])
    loop.instance_variable_set(:@wishlist, wishlist)
    loop.define_singleton_method(:wishlist_rounds) { 1 }
    journal = loop.instance_variable_get(:@run_journal)
    journal.define_singleton_method(:remaining_seconds) { |_run_id| 1 }
    result = loop.send(
      :continue_with_wishlist, Master::Result.ok("DONE: clean"),
      files: [], target: @root, max_passes: 3, budget_seconds: 1, run_id: "r1",
    )
    assert_match(/\APLATEAU: /, result.value!)

    journal.define_singleton_method(:remaining_seconds) { |_run_id| 600 }
    journal.define_singleton_method(:history) { |limit:| [{ "id" => "r1" }] }
    journal.define_singleton_method(:next_pass) { |_record| Master::Fix::FixLoop::ABSOLUTE_MAX_PASSES + 1 }
    result = loop.send(
      :continue_with_wishlist, Master::Result.ok("DONE: clean"),
      files: [], target: @root, max_passes: 3, budget_seconds: 600, run_id: "r1",
    )
    assert_match(/\APLATEAU: /, result.value!)
  end

  def test_wishlist_open_proof_downgrades_done_to_plateau
    proposal = { "uid" => "wish-open", "status" => "claimed" }
    wishlist = Object.new
    wishlist.define_singleton_method(:call) { |**| "wishlist: drafted 1" }
    wishlist.define_singleton_method(:claimable) { |**| [proposal] }
    wishlist.define_singleton_method(:claim) { |rows, **| rows }
    wishlist.define_singleton_method(:pending_count) { |**| 0 }
    wishlist.define_singleton_method(:mark_verified) do |**|
      [{ "uid" => "wish-open", "status" => "applied", "proof_state" => "open" }]
    end

    loop = build_loop([])
    loop.instance_variable_set(:@wishlist, wishlist)
    loop.define_singleton_method(:wishlist_rounds) { 3 }
    journal = loop.instance_variable_get(:@run_journal)
    journal.define_singleton_method(:remaining_seconds) { |_run_id| 600 }
    journal.define_singleton_method(:history) { |limit:| [{ "id" => "r1", "next_pass" => 1 }] }
    journal.define_singleton_method(:next_pass) { |_record| 1 }
    loop.instance_variable_set(:@file_collector, Object.new.tap do |collector|
      collector.define_singleton_method(:collect) { |_target| [] }
    end)
    loop.define_singleton_method(:run_passes) { |**| Master::Result.ok("DONE: clean") }

    result = loop.send(
      :continue_with_wishlist,
      Master::Result.ok("DONE: clean"),
      files: [],
      target: @root,
      max_passes: 3,
      budget_seconds: 600,
      run_id: "r1",
    )

    assert_match(/\APLATEAU: /, result.value!)
    assert_includes result.value!, "wishlist proof inconclusive"
  end

  # 7. Running out of passes is not finishing.
  # Structure is a post-delivery checkpoint: the first ordinary pass delivers its
  # verified repair, then the bounded sweep runs on freshly observed files.
  def test_structure_checkpoint_runs_after_the_first_repair_pass
    target = File.join(@root, "RAILS")
    FileUtils.mkdir_p(target)

    order = []
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@root, @root)
    discipline = Object.new
    discipline.define_singleton_method(:improving?) { false }
    loop.instance_variable_set(:@convergence_discipline, discipline)
    loop.define_singleton_method(:sweep_tree) do |target, run_id, phase:|
      order << [:structure, target, run_id, phase]
      []
    end
    loop.define_singleton_method(:run_one_pass) do |index, **|
      order << [:pass, index]
      nil
    end
    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }

    saved = ENV["MASTER_FIX_STRUCTURAL"]
    ENV["MASTER_FIX_STRUCTURAL"] = "1"
    result = loop.send(
      :run_passes,
      files: [],
      target:,
      max_passes: 1,
      deadline:,
      budget_seconds: 60,
      start_pass: 1,
      run_id: "r1",
    )

    assert_match(/\APLATEAU: /, result.value!)
    assert_equal [:pass, 0], order.first
    assert_equal [:structure, target, "r1-structure-checkpoint", :structure_first], order.last
  ensure
    saved.nil? ? ENV.delete("MASTER_FIX_STRUCTURAL") : ENV["MASTER_FIX_STRUCTURAL"] = saved
  end

  def test_structure_checkpoint_runs_after_every_continuing_pass
    target = File.join(@root, "RAILS")
    FileUtils.mkdir_p(target)
    order = []
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@root, @root)
    discipline = Object.new
    discipline.define_singleton_method(:improving?) { false }
    loop.instance_variable_set(:@convergence_discipline, discipline)
    loop.define_singleton_method(:run_one_pass) do |index, **|
      order << [:pass, index + 1]
      nil
    end
    loop.define_singleton_method(:sweep_tree) do |_target, id, phase:|
      order << [phase, id]
      []
    end
    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }

    saved = ENV["MASTER_FIX_STRUCTURAL"]
    ENV["MASTER_FIX_STRUCTURAL"] = "1"
    result = loop.send(
      :run_passes, files: [], target:, max_passes: 3, deadline:,
      budget_seconds: 60, start_pass: 1, run_id: "r1",
    )

    assert_match(/\APLATEAU: /, result.value!)
    assert_equal [
      [:pass, 1], [:structure_first, "r1-structure-checkpoint"],
      [:pass, 2], [:structure_first, "r1-pass-2-structure-checkpoint"],
      [:pass, 3], [:structure_first, "r1-pass-3-structure-checkpoint"],
    ], order
  ensure
    saved.nil? ? ENV.delete("MASTER_FIX_STRUCTURAL") : ENV["MASTER_FIX_STRUCTURAL"] = saved
  end

  def test_plan_binding_requires_durable_receipt
    loop = Master::Fix::FixLoop.allocate
    journal = Object.new
    journal.define_singleton_method(:bind_plan) { |*| nil }
    loop.instance_variable_set(:@run_journal, journal)
    record = {}

    error = assert_raises(RuntimeError) do
      loop.send(:bind_fix_plan!, record, "missing", {})
    end

    assert_match(/transition_missing/, error.message)
    assert_empty record
  end

  def test_plan_refresh_failure_cannot_be_reported_as_unchanged
    loop = Master::Fix::FixLoop.allocate
    collector = Object.new
    collector.define_singleton_method(:collect) { |_| raise IOError, "inventory unavailable" }
    loop.instance_variable_set(:@file_collector, collector)
    runner = Object.new
    failures = []
    runner.define_singleton_method(:plan_refresh_failed!) { |error| failures << error }
    loop.instance_variable_set(:@pass_runner, runner)
    loop.instance_variable_set(:@bus, @bus)

    error = assert_raises(IOError) do
      loop.send(:refresh_fix_plan!, target: @root, files: [], max_passes: 1,
                budget_seconds: 60, run_id: "r1")
    end

    assert_equal "inventory unavailable", error.message
    assert_equal [error], failures
    assert_includes @bus.names, "fix_loop:plan_refresh_failed"
  end

  def test_structure_checkpoint_keeps_the_original_journal_run_id
    target = File.join(@root, "RAILS")
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@root, @root)
    loop.instance_variable_set(:@fix_plan, Struct.new(:max_passes, :budget_seconds).new(3, 60))
    collector = Object.new
    collector.define_singleton_method(:collect) { |_target| [] }
    loop.instance_variable_set(:@file_collector, collector)
    loop.define_singleton_method(:structural_enabled?) { true }
    loop.define_singleton_method(:sweep_tree) do |_target, _id, phase:|
      [Object.new]
    end
    refreshed = []
    loop.define_singleton_method(:refresh_fix_plan!) { |run_id:, **| refreshed << run_id }

    assert loop.send(:structure_checkpoint, target:, files: [], run_id: "r1", checkpoint_id: "r1-pass-2")
    assert_equal ["r1"], refreshed
  end

  def test_structural_repair_does_not_trigger_a_second_first_pass_sweep
    target = File.join(@root, "RAILS")
    FileUtils.mkdir_p(target)
    order = []
    loop = Master::Fix::FixLoop.allocate
    loop.instance_variable_set(:@root, @root)
    discipline = Object.new
    discipline.define_singleton_method(:improving?) { false }
    loop.instance_variable_set(:@convergence_discipline, discipline)
    loop.define_singleton_method(:run_one_pass) do |_index, **|
      order << :repair_pass
      :structural_repaired
    end
    loop.define_singleton_method(:sweep_tree) do |_target, _run_id, phase:|
      order << phase
      []
    end
    deadline = Object.new
    deadline.define_singleton_method(:expired?) { false }

    saved = ENV["MASTER_FIX_STRUCTURAL"]
    ENV["MASTER_FIX_STRUCTURAL"] = "1"
    result = loop.send(
      :run_passes, files: [], target:, max_passes: 1, deadline:,
      budget_seconds: 60, start_pass: 1, run_id: "r1",
    )

    assert_match(/\APLATEAU: /, result.value!)
    assert_equal [:repair_pass], order
  ensure
    saved.nil? ? ENV.delete("MASTER_FIX_STRUCTURAL") : ENV["MASTER_FIX_STRUCTURAL"] = saved
  end

  def test_structural_sweep_failure_is_not_swallowed
    sweep = Object.new
    def sweep.run(**) = raise "boom"

    loop = build_loop([])
    loop.instance_variable_set(:@sweeps, [sweep])

    error = assert_raises(RuntimeError) do
      loop.send(:sweep_tree, @root, "r1")
    end

    assert_match(/structural sweep failed/, error.message)
    assert_match(/boom/, error.message)
  end

  def test_a_pass_limit_is_a_plateau_not_a_done
    violations = [{ rule: "TEST_RULE", file: File.join(@root, "dummy.yml"), line: 1, message: "stays" }]
    result = build_loop(violations).run(@root, max_passes: 2)

    assert result.ok?
    assert_match(/\APLATEAU: /, result.value!)
    refute_match(/DONE/, result.value!)
  end

  # 13. A repair the tree refuses cannot read as a finished tree.
  def test_a_ground_truth_that_keeps_refusing_is_a_validation_failure
    ground_truth = Object.new
    def ground_truth.assert_fresh!(path, reason:) = Master::Result.err("stale #{path} (#{reason})", category: :validation)

    result = build_loop([], ground_truth:).run(@root, max_passes: 5)

    assert_match(/\AVALIDATION_FAILED: /, result.value!)
  end

  # 14. A halt is the loop saying the decision is not its to make.
  def test_a_halted_loop_is_blocked
    loop = build_loop([])
    loop.halt!(reason: "self_violation")

    result = loop.run(@root, requested: false)

    assert_predicate result, :err?
    assert_match(/\ABLOCKED: /, result.message)
  end

  # Every issue receives several materially distinct options, and headings
  # or near-duplicate paraphrases never take slots away from another issue.
  def test_cherry_pick_keeps_three_distinct_candidates_per_issue
    feedback = [
      { feedback: "the flag name hides what it checks" },
      { feedback: "the retry has no ceiling" },
    ]
    ideas = [
      "Solutions:",
      "issue 1 rename the flag to describe the feature it checks",
      "issue 1 move the flag decision into the existing settings owner",
      "issue 1 remove the duplicate branch and reuse canonical configuration",
      "issue 1 rename the flag to describe the feature it checks again",
      "issue 1 use a shorter name for the flag",
      "issue 2 cap retry attempts and use bounded backoff",
      "issue 2 stop retrying immediately when the error is permanent",
      "issue 2 read the retry cap from the existing policy with a safe default",
      "issue 2 cap retry attempts and use bounded backoff again",
    ].join("\n")

    picks = Master::Review::Council::Critique::CherryPick.rank(feedback, ideas)

    assert_operator picks.size, :<=, Master::Review::Council::Critique::CherryPick::LIMIT
    assert_equal 3, picks.count { |pick| pick.match?(/\bissue 1\b/i) }
    assert_equal 3, picks.count { |pick| pick.match?(/\bissue 2\b/i) }
    refute_includes picks, "Solutions:"
  end

  def test_clean_tree_improvement_uses_one_winner_per_issue_or_anchor
    cherry = Master::Review::Council::Critique::CherryPick
    picks = [
      "issue 1 rename the flag to clarify behavior",
      "issue 1 move flag ownership to settings",
      "issue 2 cap retries with backoff",
      "MASTER/lib/flags.rb line 12 simplify the parser",
      "MASTER/lib/flags.rb line 12 reuse the existing parser",
      "RAILS/brgen/app/models/post.rb line 40 remove repeated coercion",
    ]

    winners = cherry.one_per_issue(picks)

    assert_equal 4, winners.size
    assert_equal picks.values_at(0, 2, 3, 5), winners
  end

  def test_cherry_pick_reads_brainstorm_ideas_not_only_the_final_synthesis
    result = Master::Result.ok(
      ideas: ["issue 1 small repair", "issue 2 distinct repair"],
      critiques: [],
      final: "synthesis",
    )

    text = Master::Review::Council::Critique::CherryPick.ideas_text(result)

    assert_includes text, "issue 1 small repair"
    assert_includes text, "issue 2 distinct repair"
    assert_includes text, "synthesis"
  end

  # The preview printed two Ruby hashes through #inspect: one line past the
  # width of any terminal, with the counts that matter wherever the wrap put
  # them, and every file named by its full path inside a tree the pass has
  # already named.
  def test_the_repair_preview_reads_as_lines
    pass = Master::CLI::Pipeline::Pass.allocate
    counts = { "FEW_ARGUMENTS" => 28, "magic_number" => 26, "FEATURE_ENVY" => 14,
               "CQS" => 9, "NO_GOD_CLASS" => 6, "COUPLER_SMELLS" => 5, "duplicate_code" => 4 }
    lines = pass.preview_lines(total: 107, laws: counts, files: { "lib/voice/engines.rb" => 20 })

    assert_equal "preview: 107 findings at warning or above to repair", lines.lines.first.chomp
    assert_match(/^preview laws: FEW_ARGUMENTS 28, /, lines)
    assert_match(/, and 1 more$/, lines.lines[1].chomp)
    assert_equal "preview files: engines.rb 20", lines.lines[2].chomp
    refute_match(/lib.voice.engines/, lines)
  end

  def test_one_finding_is_not_findings
    pass = Master::CLI::Pipeline::Pass.allocate
    assert_equal "preview: 1 finding at warning or above to repair",
                 pass.preview_lines(total: 1, laws: {}, files: {}).lines.first.chomp
  end

  def test_check_chain_is_explicitly_top_level_from_master_namespace
    assert defined?(::Operator::CheckChain)
    refute defined?(Master::Operator::CheckChain)
  end

  def test_structural_context_uses_real_file_predicates
    source = File.read(File.join(Master::ROOT, "lib", "fix", "restructure_sweep", "context.rb"))
    refute_includes source, "select(&:file?)"
    refute_includes source, "select(&:directory?)"
    assert_includes source, "File.file?(path)"
    assert_includes source, "File.directory?(path)"
  end

  def test_explicit_governed_trees_are_queued_in_operator_order
    root = "/tmp/pub5"
    targets = Master::CLI::CommandRegistry.send(
      :fix_targets, "MASTER RAILS OPENBSD STUDIO", root:
    )

    assert_equal %w[MASTER RAILS OPENBSD STUDIO].map { |tree| File.join(root, tree) }, targets
  end

  def test_named_trees_resolve_against_the_checkout_from_a_session_started_inside_a_tree
    inside = File.join(Master::REPO_ROOT, "RAILS", "brgen")
    targets = Master::CLI::CommandRegistry.send(:fix_targets, "MASTER RAILS OPENBSD STUDIO", root: inside)

    assert_equal %w[MASTER RAILS OPENBSD STUDIO].map { |tree| File.join(Master::REPO_ROOT, tree) }, targets
  end

  def test_single_target_and_mixed_arguments_are_not_reinterpreted
    root = "/tmp/pub5"
    assert_equal ["MASTER"], Master::CLI::CommandRegistry.send(:fix_targets, "MASTER", root:)
    # Flags never reach fix_targets: parse_pass_flags consumes them, so a list
    # of trees here is a queue and a stray word is not a directory name.
    assert_equal(
      %w[MASTER RAILS].map { |tree| File.join(root, tree) },
      Master::CLI::CommandRegistry.send(:fix_targets, "MASTER RAILS", root:),
    )
    # A flag is not a word of the target, so this is still a two-tree queue and
    # not one directory literally named "MASTER RAILS --apply".
    assert_equal(
      %w[MASTER RAILS].map { |tree| File.join(root, tree) },
      Master::CLI::CommandRegistry.send(:fix_targets, "MASTER RAILS --apply", root:),
    )
  end
  def test_dependency_cycle_antigens_are_persisted_once_and_read_back
    adapter = Master::Fix::Kernel::ConvergenceAdapter.allocate
    adapter.instance_variable_set(:@root, @root)
    cycle = {
      paths: %w[MASTER/lib/a.rb MASTER/lib/b.rb],
      edge_count: 2,
      edge_types: ["require"],
      sha256: "a" * 64,
    }

    first = adapter.send(:record_dependency_antigens, { cycles: [cycle] })
    second = adapter.send(:record_dependency_antigens, { cycles: [cycle] })

    assert_equal 1, first.size
    assert_equal 1, second.size
    assert_equal "SINGULARITY_architectural_tangle", first.first.fetch("law")
    assert_equal cycle[:sha256], first.first.dig("evidence", "tangle_digest")
    assert_equal cycle[:paths], first.first.dig("evidence", "paths")
  end

  def visual_panel_adapter
    Master::Fix::Kernel::ConvergenceAdapter.allocate.tap do |adapter|
      adapter.instance_variable_set(:@agent, OpenCircuitAgent.new)
      adapter.instance_variable_set(:@bus, nil)
    end
  end

  def panel_review(adapter:, before:, after:)
    result = Master::Result.ok(feedback: [{ persona: "Judge", position: "concur",
      structured_findings: [{ "location" => "R1", "evidence" => "EIGHT_PX_RHYTHM — aligned" }] }])
    panel = Object.new.tap { _1.define_singleton_method(:run) { result } }
    seen = nil
    Master::Review::Council::Critique.stub(:new, ->(**kwargs) { seen = kwargs; panel }) do
      verdict = adapter.send(:visual_review, "Laws: EIGHT_PX_RHYTHM\nChanged regions:\nR1 0,0 8x8", [before, after])
      [verdict, seen]
    end
  end

  def test_visual_reviewer_routes_paired_crops_through_the_critique_panel
    Dir.mktmpdir do |dir|
      before, after = %w[before after].map do |name|
        path = File.join(dir, "#{name}.png")
        File.binwrite(path, name)
        path
      end
      verdict, seen = panel_review(adapter: visual_panel_adapter, before:, after:)

      assert_equal "APPROVE\nR1: EIGHT_PX_RHYTHM — aligned", verdict
      assert_equal :ui, seen.fetch(:mode)
      assert_equal before, seen.dig(:visual_image, :path)
      assert_equal [after], seen.fetch(:visual_images).map { _1.fetch(:path) }
      assert_includes seen.fetch(:briefing), "position `concur` to approve"
      refute seen.fetch(:explore)
    end
  end

  def test_fix_does_not_start_repair_when_verification_scope_is_invalid
    fix_loop = Object.new
    fix_loop.define_singleton_method(:run) do |*|
      flunk("repair must not start when the verification scope is invalid")
    end

    result = nil
    Operator::CheckChain.stub(:baseline_scope_key, ->(*) { "RAILS" }) do
      Operator::CheckChain.stub(
        :baseline,
        ->(**) { raise Operator::CheckChain::InvalidVerificationScope, "target escaped its governed tree" },
      ) do
        result = Master::CLI::CommandRegistry.run_fix_target(
          scanner: Object.new, fix_loop:, root: Master::ROOT, deliberation: nil, bus: nil, swarm: nil,
          target: "RAILS", writes_requested: true, effective_critique: false, critique: false,
          aesthetic: false, only: "fix"
        )
      end
    end

    assert_instance_of Master::Result::Err, result
    assert_equal :validation, result.category
    assert_match(/verification scope invalid/, result.message)
    assert_includes result.message, "target escaped its governed tree"
  end

end

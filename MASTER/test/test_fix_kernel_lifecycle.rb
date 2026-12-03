# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "json"
require "digest"
require "socket"
require "rbconfig"
require "timeout"
require_relative "../lib/fix/kernel"
require_relative "../lib/fix/run_journal"
require_relative "../lib/fix/kernel/repair_adapter"
require_relative "../lib/fix/kernel/convergence_adapter"

class TestFixKernelLifecycle < Minitest::Test
  K = Master::Fix::Kernel

  def cancellation_protocol(adapter)
    adapter.define_singleton_method(:with_cancellation) do |token, &operation|
      previous = @cancellation
      @cancellation = token
      operation.call
    ensure
      @cancellation = previous
    end
    adapter
  end

  def with_workspace
    Dir.mktmpdir("pub5-kernel-lifecycle") do |root|
      Dir.mkdir(File.join(root, ".git"))
      File.write(File.join(root, ".pub5"), <<~YAML)
        schema: 1
        tree: lifecycle
        allows:
          master: read_write
        adapters: []
      YAML
      yield root
    end
  end

  def task_contract(root)
    Master::Fix::TaskContract.for_target(target: root, root:)
  end

  def test_evidence_outcomes_are_distinct_from_workflow_terminal_states
    outcomes = Master::Fix::Outcome

    assert_equal %i[measured changed rejected inconclusive blocked resumed], outcomes::ALL
    assert outcomes.valid?(:measured)
    assert outcomes.valid?("CHANGED")
    refute outcomes.valid?(:done)
    refute outcomes.valid?(:pass)
    assert_equal :resumed, outcomes.coerce!("RESUMED")
    assert_raises(ArgumentError) { outcomes.coerce!(:done) }
  end

  def test_convergence_adapter_restores_the_previous_cancellation_token_after_exception
    adapter = K::ConvergenceAdapter.allocate
    token_class = Class.new do
      attr_reader :activated

      def activate!
        @activated = true
      end

      def cancelled?
        activated == true
      end
    end
    previous = token_class.new
    active = token_class.new
    adapter.instance_variable_set(:@cancellation, previous)

    error = assert_raises(RuntimeError) do
      adapter.with_cancellation(active) do
        assert_predicate active, :activated
        assert adapter.cancellation_requested?
        raise "controlled cancellation-scope failure"
      end
    end

    assert_match(/controlled cancellation-scope failure/, error.message)
    assert_same previous, adapter.instance_variable_get(:@cancellation)
    refute adapter.cancellation_requested?
  end

  def test_kernel_settings_lock_is_reentrant_and_serializes_competing_runs
    entered = Queue.new
    release = Queue.new
    next_entered = Queue.new
    holder = Thread.new do
      K.with_settings_lock do
        K.with_settings_lock { entered << true }
        other_fiber = Fiber.new { K.with_settings_lock { :wrongly_entered } }
        assert_raises(ThreadError) { other_fiber.resume }
        release.pop
      end
    end
    Timeout.timeout(2) { entered.pop }
    contender = Thread.new { K.with_settings_lock { next_entered << true } }
    assert_raises(Timeout::Error) { Timeout.timeout(0.05) { next_entered.pop } }
    release << true
    Timeout.timeout(2) { next_entered.pop }
    Timeout.timeout(2) { holder.join; contender.join }
  ensure
    release << true if release && holder&.alive?
    [holder, contender].compact.each { |thread| thread.join(2) }
  end

  def test_kernel_refuses_execution_on_production_host_before_lock_or_receipt
    with_workspace do |root|
      kernel = K.new(root:)
      error = kernel.stub(:production_host?, true) do
        assert_raises(Master::Fix::TaskContract::Invalid) do
          kernel.run(
            adapter: Object.new, contract: nil, target: root, max_passes: 1,
            budget_seconds: 1, incremental: false, requested: true
          )
        end
      end

      assert_match(/disabled on production vm23/, error.message)
      refute File.exist?(File.join(root, ".master", "fix-execution.lock"))
      assert_empty kernel.verify_log!
    end
  end

  def test_kernel_refuses_a_missing_task_contract_before_lock_or_receipt
    with_workspace do |root|
      kernel = K.new(root:)
      adapter = cancellation_protocol(Object.new)
      adapter.define_singleton_method(:last_terminal_state) { nil }
      error = assert_raises(Master::Fix::TaskContract::Invalid) do
        kernel.run(
          adapter:, contract: nil, target: root, max_passes: 2, budget_seconds: 60,
          incremental: false, requested: true
        )
      end

      assert_match(/requires a TaskContract/, error.message)
      refute File.exist?(File.join(root, ".master", "fix-execution.lock"))
      assert_empty kernel.verify_log!
    end
  end

  def test_kernel_activation_error_is_recorded_as_unknown_outcome
    with_workspace do |root|
      kernel = K.new(root:)
      adapter = cancellation_protocol(Object.new)
      adapter.define_singleton_method(:last_terminal_state) { nil }
      adapter.define_singleton_method(:run_unlocked) do |*_args, **_options|
        raise "unexpected adapter execution"
      end
      token = Object.new
      token.define_singleton_method(:activate!) { raise IOError, "activation failed" }

      error = assert_raises(IOError) do
        kernel.run(adapter:, contract: task_contract(root), target: root, max_passes: 2, budget_seconds: 60,
          incremental: false, requested: true, cancellation: token
        )
      end

      assert_match(/activation failed/, error.message)
      events = kernel.verify_log!
      started = events.find { |row| row["kind"] == "coordinator_started" }
      terminal = events.find do |row|
        row["kind"] == "coordinator_terminal" && row["run_id"] == started.fetch("run_id")
      end
      assert_equal "unknown_outcome", terminal.dig("payload", "state")
      assert_nil adapter.instance_variable_get(:@cancellation)
      assert_nil kernel.instance_variable_get(:@current_run_id)
    end
  end

  def test_mission_link_requires_run_attempt_and_mission_identity
    with_workspace do |root|
      kernel = K.new(root:)
      kernel.instance_variable_set(:@current_run_id, "fixture-run")
      error = assert_raises(RuntimeError) do
        kernel.link_fix_mission(mission_id: "fixture-mission", run_id: "fixture-run")
      end
      assert_includes error.message, "transition_missing"

      kernel.instance_variable_set(:@current_attempt_id, "fixture-attempt")
      error = assert_raises(RuntimeError) do
        kernel.link_fix_mission(mission_id: nil, run_id: "fixture-run")
      end
      assert_includes error.message, "transition_missing"
      assert_empty kernel.verify_log!

      kernel.link_fix_mission(mission_id: "fixture-mission", run_id: "fixture-run")
      row = kernel.verify_log!.last
      assert_equal "fixture-run", row.fetch("run_id")
      assert_equal "fixture-attempt", row.dig("payload", "attempt_id")
      assert_equal "fixture-mission", row.dig("payload", "mission_id")
    end
  end

  def test_kernel_serializes_and_terminalizes_a_fix_loop_adapter
    with_workspace do |root|
      kernel = K.new(root:, actor: "fix-test")
      adapter = cancellation_protocol(Object.new)
      adapter.define_singleton_method(:last_terminal_state) { :done }
      adapter.define_singleton_method(:run_unlocked) do |target, **options|
        @target = target
        @options = options
        kernel.bind_fix_run(
          adapter: self, run_id: "fixture-run", target:,
          max_passes: options.fetch(:max_passes),
          budget_seconds: options.fetch(:budget_seconds),
          requested: options.fetch(:requested)
        )
        kernel.record_repair_outcome(
          law: "TEST_REPAIR", status: :fixed, fixed: 1, breakdown: { applied: 1 },
        )
        Master::Result.ok("DONE: fixture")
      end

      result = kernel.run(adapter:, contract: task_contract(root), target: root, max_passes: 2, budget_seconds: 60,
        incremental: false, requested: true
      )

      assert result.ok?
      assert_equal root, adapter.instance_variable_get(:@target)
      assert_equal false, adapter.instance_variable_get(:@options).fetch(:incremental)
      events = kernel.verify_log!
      start = events.find { |row| row["kind"] == "coordinator_started" }
      terminal = events.find { |row| row["kind"] == "coordinator_terminal" }
      repair = events.find { |row| row["kind"] == "repair_pass" }
      assert_equal start.fetch("run_id"), terminal.fetch("run_id")
      assert_equal start.fetch("run_id"), repair.fetch("run_id")
      expected_contract = Master::Fix::TaskContract.coerce(task_contract(root))
      expected_digest = Digest::SHA256.hexdigest(JSON.generate(expected_contract.to_h))
      assert_equal expected_digest, start.dig("payload", "task_contract_digest")
      assert_equal "functional_change", start.dig("payload", "task_contract", "intent")
      assert_equal expected_contract.scope, start.dig("payload", "task_contract", "scope")
      assert_equal expected_contract.new_paths, start.dig("payload", "task_contract", "new_paths")
      assert_equal "done", terminal.dig("payload", "state")
      assert_equal "ok", terminal.dig("payload", "result")
      assert_equal 1, repair.dig("payload", "fixed")
      assert_equal 1, repair.dig("payload", "breakdown", "applied")

      receipt = kernel.terminal_receipt(
        run_id: start.fetch("run_id"),
        attempt_id: start.dig("payload", "attempt_id")
      )
      assert_instance_of Master::Fix::TerminalReceipt, receipt
      assert_equal "fixture-run", receipt.run_id
      assert_equal "functional_change", receipt.task_contract.fetch("intent")
      assert_equal "done", receipt.terminal_state
      assert receipt.measured
      assert_equal 1, receipt.changed
      assert_empty receipt.rejected
      assert_includes receipt.outcomes, Master::Fix::Outcome::MEASURED
      assert_includes receipt.outcomes, Master::Fix::Outcome::CHANGED
      assert_includes receipt.outcomes, Master::Fix::Outcome::INCONCLUSIVE
      assert_same receipt, receipt.verify!(log_path: kernel.log_path)

      # A stale writer may append a row later, but a terminal receipt is bound
      # to the ledger prefix ending at its own terminal event.
      kernel.append_event(
        "repair_pass",
        {
          law: "LATE_REPAIR", status: :fixed, fixed: 9,
          breakdown: { applied: 9 },
          attempt_id: start.dig("payload", "attempt_id")
        },
        run_id: start.fetch("run_id")
      )
      stable_receipt = kernel.terminal_receipt(
        run_id: start.fetch("run_id"),
        attempt_id: start.dig("payload", "attempt_id")
      )
      assert_equal 1, stable_receipt.changed
      assert_equal ["TEST_REPAIR"], stable_receipt.repair_passes.map { |row| row.fetch("law") }
      assert_same stable_receipt, stable_receipt.verify!(log_path: kernel.log_path)

      assert_nil kernel.terminal_receipt(run_id: "not-a-run")
      assert_nil adapter.instance_variable_get(:@cancellation)
      assert_nil kernel.instance_variable_get(:@current_run_id)
    end
  end

  def test_adapter_exception_records_unknown_outcome_and_cleans_run_context
    with_workspace do |root|
      kernel = K.new(root:)
      adapter = cancellation_protocol(Object.new)
      adapter.define_singleton_method(:last_terminal_state) { nil }
      adapter.define_singleton_method(:run_unlocked) do |*_args, **_options|
        raise IOError, "simulated loss after an unobserved effect"
      end

      error = assert_raises(IOError) do
        kernel.run(adapter:, contract: task_contract(root), target: root, max_passes: 2, budget_seconds: 60,
          incremental: false, requested: true
        )
      end
      assert_match(/simulated loss/, error.message)
      events = kernel.verify_log!
      start = events.find { |row| row["kind"] == "coordinator_started" }
      terminal = events.find do |row|
        row["kind"] == "coordinator_terminal" && row["run_id"] == start.fetch("run_id")
      end
      assert_equal "unknown_outcome", terminal.dig("payload", "state")
      assert_equal "IOError", terminal.dig("payload", "error_class")
      assert_nil kernel.instance_variable_get(:@current_run_id)
    end
  end

  def test_restart_terminalizes_an_orphaned_run_from_a_dead_same_host_process
    with_workspace do |root|
      kernel = K.new(root:)
      dead_pid = 2_147_483_647
      kernel.append_event(
        "coordinator_started",
        { actor: "test", host: Socket.gethostname, pid: dead_pid, target: ".",
          max_passes: 2, budget_seconds: 60, requested: false },
        run_id: "orphaned-kernel-run",
      )

      kernel.begin_coordinated_run(
        target: root, max_passes: 2, budget_seconds: 60, requested: false,
      )

      terminal = kernel.verify_log!.find do |row|
        row["kind"] == "coordinator_terminal" && row["run_id"] == "orphaned-kernel-run"
      end
      assert_equal "unknown_outcome", terminal.dig("payload", "state")
      assert_equal true, terminal.dig("payload", "recovered")
      assert_match(/ended without a terminal receipt/, terminal.dig("payload", "reason"))
    end
  end

  def test_wrapper_reconciles_reaped_owner_without_stealing_execution_lock
    with_workspace do |root|
      kernel = K.new(root:)
      owner = K.new(root:)
      pid = Process.spawn(RbConfig.ruby, "-e", "exit 0")
      Process.wait(pid)
      record_orphaned_child(kernel, pid)
      mission = Master::Fix::Mission.new(root:).start!(goal: "fix .", scope: root)
      path = Master::Fix::Mission.record_path(root:)
      record = mission.record.merge(
        "lease_owner" => "#{Socket.gethostname}:#{pid}:deadbeefdeadbeef",
        "lease_until" => (Time.now.utc + 300).iso8601
      )
      File.write(path, JSON.generate(record))
      spawned_at = Time.now.to_f - 5

      owner.execution_mutex.synchronize do
        refute kernel.reconcile_reaped_process!(pid:, scope: root, spawned_at:)
        assert_equal "running", Master::Fix::Mission.current(root:)["state"]
      end
      assert_equal :lease_released, kernel.reconcile_reaped_process!(pid:, scope: root, spawned_at:)
      saved = Master::Fix::Mission.current(root:)
      assert_equal mission.id, saved["id"]
      assert_equal "waiting", saved["state"]
      assert_nil saved["lease_owner"]
      assert_nil saved["lease_until"]
      assert_equal "verify", saved["stage"]
      assert kernel.reconcile_reaped_process!(pid:, scope: root, spawned_at:)
      assert_equal saved, Master::Fix::Mission.current(root:)
      terminals = kernel.verify_log!.select do |row|
        row["kind"] == "coordinator_terminal" && row["run_id"] == "orphaned-child-run"
      end
      assert_equal 1, terminals.size
      assert_equal "unknown_outcome", terminals.first.dig("payload", "state")
    end
  end

  def test_restart_reconciles_a_gone_child_without_an_exit_receipt
    with_workspace do |root|
      kernel = K.new(root:)
      dead_pid = 2_147_483_647
      record_orphaned_child(kernel, dead_pid)

      kernel.send(:reconcile_coordinated_runs!)

      receipt = kernel.verify_log!.find do |row|
        row["kind"] == "fix_child_exited" && row["run_id"] == "orphaned-child-run"
      end
      assert_recovered_child_receipt(receipt)
    end
  end

  def record_orphaned_child(kernel, pid)
    kernel.append_event(
      "coordinator_started", orphaned_coordinator(pid), run_id: "orphaned-child-run",
    )
    kernel.append_event(
      "fix_child_started", { pid:, attempt_id: "orphan-attempt", command: %w[ruby worker] },
      run_id: "orphaned-child-run",
    )
  end

  def orphaned_coordinator(pid)
    { actor: "test", host: Socket.gethostname, pid:, target: ".", max_passes: 2,
      budget_seconds: 60, requested: false, attempt_id: "orphan-attempt" }
  end

  def assert_recovered_child_receipt(receipt)
    assert_equal true, receipt.dig("payload", "recovered")
    assert_equal true, receipt.dig("payload", "timed_out")
    assert_nil receipt.dig("payload", "exitstatus")
    assert_match(/without an exit receipt/, receipt.dig("payload", "reason"))
  end

  def test_restart_reconciliation_does_not_terminalize_a_live_same_process_run
    with_workspace do |root|
      kernel = K.new(root:)
      kernel.append_event(
        "coordinator_started",
        { actor: "test", host: Socket.gethostname, pid: Process.pid, target: ".",
          max_passes: 2, budget_seconds: 60, requested: false },
        run_id: "same-process-run",
      )

      kernel.begin_coordinated_run(
        target: root, max_passes: 2, budget_seconds: 60, requested: false,
      )

      terminalized = kernel.verify_log!.any? do |row|
        row["kind"] == "coordinator_terminal" && row["run_id"] == "same-process-run"
      end
      refute terminalized, "same-process run ownership is ambiguous to a second Kernel instance"
    end
  end

  def test_legacy_constants_resolve_to_the_kernel_owned_classes
    require_relative "../lib/fix/fix_loop"
    require_relative "../lib/fix/repair_loop"

    assert_same K::ConvergenceAdapter, Master::Fix::FixLoop
    assert_same Master::Fix::FileCollector, Master::Fix::FixLoop::FileCollector
    assert_same K::LifecycleJournal, Master::Fix::RunJournal
    assert_same K::RepairAdapter, Master::Fix::RepairLoop
    assert_same K::RepairAdapter::FixVerification, Master::Fix::RepairLoop::FixVerification
  end

  def test_kernel_owns_a_single_durable_journal_handle
    with_workspace do |root|
      kernel = K.new(root:)

      assert_instance_of K::LifecycleJournal, kernel.lifecycle_journal
      assert_same kernel.lifecycle_journal, kernel.run_journal
      run = kernel.lifecycle_journal.start_or_resume(
        target: root, files: [], max_passes: 2, budget_seconds: 60,
      )
      assert File.file?(File.join(root, ".master", "fix_runs.json"))
      assert_equal run.fetch("id"), kernel.lifecycle_journal.history.last.fetch("id")
    end
  end

  def test_execution_lock_serializes_independent_processes
    child_pid = nil

    with_workspace do |root|
      kernel = K.new(root:)
      ready = File.join(root, "child-ready")
      entered = File.join(root, "child-entered")
      child = <<~'RUBY'
        require "master"
        require "fix/kernel"

        root, ready, entered = ARGV
        File.write(ready, "ready\n")
        kernel = Master::Fix::Kernel.new(root:)
        kernel.execution_mutex.synchronize { File.write(entered, "entered\n") }
      RUBY

      begin
        kernel.execution_mutex.synchronize do
          child_pid = Process.spawn(
            RbConfig.ruby, "-rbundler/setup", "-I", File.join(Master::ROOT, "lib"), "-e", child,
            root, ready, entered, chdir: Master::ROOT, out: File::NULL, err: File::NULL
          )

          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          sleep 0.01 until File.file?(ready) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          assert File.file?(ready), "child did not reach the lock boundary"
          sleep 0.1
          refute File.exist?(entered), "a second process entered /fix while the workspace lock was held"
        end

        _waited_pid, status = Timeout.timeout(5) { Process.wait2(child_pid) }
        child_pid = nil
        assert status.success?, "child failed to acquire the released execution lock"
        assert_equal "entered\n", File.read(entered)
      ensure
        if child_pid
          begin
            Process.kill("KILL", child_pid)
            Process.wait(child_pid)
          rescue Errno::ESRCH, Errno::ECHILD
            nil
          end
        end
      end
    end
  end

  def test_independent_kernel_instances_share_the_process_execution_lease
    with_workspace do |root|
      first = K.new(root:)
      second = K.new(root:)
      first_entered = Queue.new
      release_first = Queue.new
      second_attempting = Queue.new
      second_entered = Queue.new

      first_adapter = cancellation_protocol(Object.new)
      first_adapter.define_singleton_method(:last_terminal_state) { :done }
      first_adapter.define_singleton_method(:run_unlocked) do |_target, **_options|
        first_entered << :entered
        release_first.pop
        Master::Result.ok("DONE: first fixture")
      end

      second_adapter = cancellation_protocol(Object.new)
      second_adapter.define_singleton_method(:last_terminal_state) { :done }
      second_adapter.define_singleton_method(:run_unlocked) do |_target, **_options|
        second_entered << :entered
        Master::Result.ok("DONE: second fixture")
      end

      first_thread = Thread.new do
        first.run(adapter: first_adapter, contract: task_contract(root), target: root, max_passes: 2, budget_seconds: 60,
          incremental: false, requested: true
        )
      end
      second_thread = nil
      begin
        assert_equal :entered, Timeout.timeout(5) { first_entered.pop }
        second_thread = Thread.new do
          second_attempting << :attempting
          second.run(adapter: second_adapter, contract: task_contract(root), target: root, max_passes: 2, budget_seconds: 60,
            incremental: false, requested: true
          )
        end
        assert_equal :attempting, Timeout.timeout(5) { second_attempting.pop }
        assert_raises(Timeout::Error) { Timeout.timeout(0.15) { second_entered.pop } }
        release_first << :finish
        assert first_thread.value.ok?
        assert_equal :entered, Timeout.timeout(5) { second_entered.pop }
        assert second_thread.value.ok?
      ensure
        release_first << :finish if first_thread&.alive?
        [first_thread, second_thread].compact.each { |thread| thread.join(5) }
      end
    end
  end

  def test_kernel_repair_receipt_preserves_fixed_count_and_breakdown
    with_workspace do |root|
      kernel = K.new(root:)
      law = Struct.new(:id, :severity).new("TEST_REPAIR", :warning)
      repair = kernel.build_repair_loop(law:, agent: nil, scanner: Object.new, root:)
      repair.define_singleton_method(:scan_files) do |_files|
        [{ law: "TEST_REPAIR", file: "sample.rb" }]
      end
      repair.define_singleton_method(:fix_batch) do |_violations|
        @batch_breakdown = { applied: 2, rejected: 1 }
        2
      end
      repair.define_singleton_method(:pass_outcome) { |_fixed| :fixed }
      repair.define_singleton_method(:record_outcomes) { |_files, _status| nil }

      result = repair.run_once(["sample.rb"])
      event = kernel.verify_log!.find { |row| row["kind"] == "repair_pass" }

      assert_equal 2, result.fetch(:fixed)
      assert_equal :fixed, result.fetch(:status)
      assert_equal 2, event.dig("payload", "fixed")
      assert_equal({ "applied" => 2, "rejected" => 1 }, event.dig("payload", "breakdown"))
    end
  end

  def test_kernel_refuses_a_symlinked_audit_ledger
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      external = File.join(root, "external-ledger.jsonl")
      original = "leave this file untouched\\n"
      File.write(external, original)
      File.chmod(0o600, external)
      File.symlink(external, File.join(directory, "log.jsonl"))

      assert_raises(K::LedgerCorruption) do
        kernel.append_event("coordinator_started", { target: "." }, run_id: "symlink-test")
      end
      assert_raises(K::LedgerCorruption) do
        K.read_log(File.join(directory, "log.jsonl"))
      end
      assert_equal original, File.read(external)
    end
  end

  def test_kernel_refuses_a_symlinked_audit_directory
    with_workspace do |root|
      kernel = K.new(root:)
      outside = File.join(root, "outside")
      Dir.mkdir(outside, 0o700)
      File.symlink(outside, File.join(root, ".master"))

      assert_raises(K::LedgerCorruption) do
        kernel.append_event("coordinator_started", { target: "." }, run_id: "symlink-test")
      end
      refute File.exist?(File.join(outside, "log.jsonl"))
    end
  end

  def test_kernel_refuses_a_non_private_existing_audit_ledger
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      ledger = File.join(directory, "log.jsonl")
      File.write(ledger, "")
      File.chmod(0o644, ledger)

      assert_raises(K::LedgerCorruption) do
        kernel.append_event("coordinator_started", { target: "." }, run_id: "mode-test")
      end
      assert_empty File.read(ledger)
    end
  end

  def test_execution_lock_refuses_a_symlinked_master_directory
    with_workspace do |root|
      kernel = K.new(root:)
      outside = File.join(root, "outside")
      Dir.mkdir(outside)
      File.symlink(outside, File.join(root, ".master"))

      assert_raises(IOError) { kernel.execution_mutex.synchronize {} }
      refute File.exist?(File.join(outside, "fix-execution.lock"))
    end
  end

  def test_execution_lock_refuses_a_symlinked_lock_file
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      outside = File.join(root, "outside-lock")
      File.write(outside, "")
      File.chmod(0o600, outside)
      File.symlink(outside, File.join(directory, "fix-execution.lock"))

      assert_raises(IOError) { kernel.execution_mutex.synchronize {} }
      assert_equal "", File.read(outside)
    end
  end

  def test_execution_lock_refuses_a_hard_linked_lock
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      external = File.join(root, "external-lock")
      File.write(external, "untouched")
      File.chmod(0o600, external)
      File.link(external, File.join(directory, "fix-execution.lock"))

      assert_raises(IOError) { kernel.execution_mutex.synchronize {} }
      assert_equal "untouched", File.read(external)
      assert_equal 2, File.stat(external).nlink
    end
  end

  def test_execution_lock_refuses_a_replaced_lock_inode
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      path = File.join(directory, "fix-execution.lock")
      File.write(path, "")
      File.chmod(0o600, path)
      lock = kernel.execution_mutex

      File.open(path, File::RDWR) do |opened|
        original_directory_stat = File.lstat(directory)
        replaced = "#{path}.replaced"
        File.rename(path, replaced)
        File.write(path, "")
        File.chmod(0o600, path)

        error = assert_raises(IOError) do
          lock.send(:validate_lock_identity!, opened, original_directory_stat)
        end
        assert_match(/execution lock path changed/, error.message)
        assert File.file?(replaced)
      end
    end
  end

  def test_execution_lock_refuses_a_replaced_state_directory
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      path = File.join(directory, "fix-execution.lock")
      File.write(path, "")
      File.chmod(0o600, path)
      lock = kernel.execution_mutex

      File.open(path, File::RDWR) do |opened|
        original_directory_stat = File.lstat(directory)
        moved = File.join(root, ".master.old")
        File.rename(directory, moved)
        Dir.mkdir(directory, 0o700)
        File.write(path, "")
        File.chmod(0o600, path)

        error = assert_raises(IOError) do
          lock.send(:validate_lock_identity!, opened, original_directory_stat)
        end
        assert_match(/changed .master directory/, error.message)
        assert File.file?(File.join(moved, "fix-execution.lock"))
      end
    end
  end

  def test_execution_lock_refuses_a_group_or_world_writable_state_directory
    with_workspace do |root|
      kernel = K.new(root:)
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      File.chmod(0o770, directory)

      assert_raises(IOError) { kernel.execution_mutex.synchronize {} }
      refute File.exist?(File.join(directory, "fix-execution.lock"))
    end
  end

  def test_repair_scan_failure_is_recorded_as_an_error_outcome
    with_workspace do |root|
      kernel = K.new(root:)
      scanner = Object.new
      scanner.define_singleton_method(:scan) { |*_args, **_options| raise "synthetic scanner failure" }
      law = Struct.new(:id, :severity).new("TEST_SCAN_FAILURE", :warning)
      repair = kernel.build_repair_loop(law:, agent: nil, scanner:, root:)
      path = File.join(root, "sample.rb")
      File.write(path, "fixture\n")

      result = repair.run_once([path])
      assert_equal :error, result.fetch(:status)
      assert_match(/synthetic scanner failure/, result.fetch(:error))
      event = kernel.verify_log!.find do |row|
        row["kind"] == "repair_pass" && row.dig("payload", "law") == "TEST_SCAN_FAILURE"
      end
      assert_equal "error", event.dig("payload", "status")
      assert_equal 0, event.dig("payload", "fixed")
      assert_equal 1, event.dig("payload", "breakdown", "error")
    end
  end

  def test_clean_repair_pass_is_recorded_in_the_kernel_ledger
    with_workspace do |root|
      kernel = K.new(root:)
      law = Struct.new(:id, :severity).new("TEST_REPAIR", :warning)
      repair = kernel.build_repair_loop(law:, agent: nil, scanner: Object.new, root:)

      result = repair.run_once([])
      assert_equal :clean, result.fetch(:status)
      event = kernel.verify_log!.find { |row| row["kind"] == "repair_pass" }
      assert_equal "TEST_REPAIR", event.dig("payload", "law")
      assert_equal "clean", event.dig("payload", "status")
    end
  end
end

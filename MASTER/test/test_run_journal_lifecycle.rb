# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "json"
require "open3"
require "rbconfig"
require "thread"
require "timeout"

class TestRunJournalLifecycle < Minitest::Test
  class RecordingBus
    attr_reader :events
    attr_accessor :failure

    def initialize
      @events = []
    end

    def publish_required(name, payload = {})
      raise IOError, "simulated required audit failure" if name == failure

      @events << [name, payload]
      self
    end

    def publish(_name, **_payload)
      self
    end
  end

  def start_journal(root, bus)
    Master::Fix::RunJournal.new(root:, bus:).start_or_resume(
      target: File.join(root, "MASTER"),
      files: [File.join(root, "private.rb")],
      max_passes: 2,
      budget_seconds: 60,
    )
  end

  def test_phase_exception_stays_open_until_crash_terminalizes_it
    Dir.mktmpdir("fix-phase-crash") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      run_id = start_journal(root, nil).fetch("id")
      adapter = Master::Fix::FixLoop.allocate
      adapter.instance_variable_set(:@run_journal, journal)

      error = assert_raises(RuntimeError) { adapter.send(:journal_phase, "missing", "plan") { flunk } }
      assert_match(/transition_missing/, error.message)
      assert_equal :started, adapter.send(:journal_phase, run_id, "budget") { :started }
      assert_raises(IOError) do
        adapter.send(:journal_phase, run_id, "plan") { raise IOError, "plan write failed" }
      end
      assert_equal "active", journal.history.last.dig("phase", "state")

      journal.crash(run_id, "plan write failed")

      crashed = journal.history.last
      assert_equal "crashed", crashed.fetch("state")
      assert_equal "interrupted", crashed.dig("phase", "state")
      assert_equal crashed.fetch("phase"), crashed.fetch("last_interrupted_phase")
      assert_equal "budget", crashed.dig("last_completed_phase", "name")
    end
  end

  def test_phase_finish_requires_a_matching_active_receipt
    Dir.mktmpdir("fix-phase-handoff") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      run_id = start_journal(root, nil).fetch("id")
      journal.phase_start(run_id, "budget")
      before = journal.history.last

      [["missing", "budget"], [run_id, "plan"]].each do |id, phase|
        error = assert_raises(RuntimeError) { journal.phase_finish(id, phase) }
        assert_match(/transition_missing/, error.message)
      end
      assert_equal before, journal.history.last

      error = assert_raises(RuntimeError) { journal.phase_start(run_id, "plan") }
      assert_match(/transition_missing/, error.message)
      journal.phase_finish(run_id, "budget")
      error = assert_raises(RuntimeError) { journal.phase_finish(run_id, "budget") }
      assert_match(/transition_missing/, error.message)
      assert_equal "budget", journal.history.last.dig("last_completed_phase", "name")
    end
  end

  def test_pass_finish_requires_a_matching_receipt_and_allows_delivery_recovery
    Dir.mktmpdir("fix-pass-handoff") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      run_id = start_journal(root, nil).fetch("id")

      assert_raises(RuntimeError) { journal.pass_start("missing", 1, transaction_id: "tx") }
      assert_raises(RuntimeError) { journal.pass_start(run_id, 1, transaction_id: nil) }
      assert_raises(RuntimeError) { journal.pass_finish(run_id, 1, status: :committed) }
      journal.pass_start(run_id, 1, transaction_id: "tx")
      before = journal.history.last
      assert_raises(RuntimeError) { journal.pass_finish(run_id, 2, status: :committed) }
      assert_equal before, journal.history.last

      journal.pass_finish(run_id, 1, status: :delivery_failed)
      journal.pass_finish(run_id, 1, status: :committed)
      assert_equal "committed", journal.history.last.fetch("passes").last.fetch("state")
      assert_raises(RuntimeError) { journal.pass_finish(run_id, 1, status: :committed) }
    end
  end

  def test_latest_pass_receipt_supersedes_an_earlier_interrupted_attempt
    Dir.mktmpdir("fix-pass-replay") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      id = start_journal(root, nil).fetch("id")
      journal.pass_start(id, 1, transaction_id: "tx")
      journal.pass_start(id, 1, transaction_id: "tx")
      assert_equal 1, journal.next_pass(journal.history.last)
      journal.pass_finish(id, 1, status: :delivery_failed)
      assert_equal 1, journal.next_pass(journal.history.last)
      assert_equal "delivery_failed", journal.active_pass(journal.history.last).fetch("state")
      journal.pass_finish(id, 1, status: :committed)
      assert_equal 2, journal.next_pass(journal.history.last)
      assert_nil journal.active_pass(journal.history.last)
    end
  end

  def test_plan_and_convergence_handoffs_require_an_active_run
    Dir.mktmpdir("fix-missing-handoff") do |root|
      bus = RecordingBus.new
      def bus.publish(name, **payload)
        events << [name, payload]
        self
      end
      journal = Master::Fix::RunJournal.new(root:, bus:)
      run_id = start_journal(root, bus).fetch("id")
      plan = { "digest" => "a" * 64 }
      checkpoint = { "clean_streak" => 1 }
      before = journal.history.last

      error = assert_raises(RuntimeError) { journal.bind_plan("missing", plan) }
      assert_match(/transition_missing/, error.message)
      error = assert_raises(RuntimeError) { journal.save_convergence_state("missing", checkpoint) }
      assert_match(/transition_missing/, error.message)
      assert_equal before, journal.history.last
      refute bus.events.any? { |name, _| name == "fix:plan_bound" }

      journal.bind_plan(run_id, plan)
      journal.save_convergence_state(run_id, checkpoint)
      journal.crash(run_id, "interrupted")
      before = journal.history.last
      events = bus.events.count { |name, _| name == "fix:plan_bound" }
      assert_equal 1, events

      error = assert_raises(RuntimeError) { journal.bind_plan(run_id, plan.merge("digest" => "b" * 64)) }
      assert_match(/transition_missing/, error.message)
      error = assert_raises(RuntimeError) { journal.save_convergence_state(run_id, { "clean_streak" => 2 }) }
      assert_match(/transition_missing/, error.message)
      assert_equal before, journal.history.last
      assert_equal events, bus.events.count { |name, _| name == "fix:plan_bound" }
    end
  end

  def test_unbound_convergence_is_invalidated_when_a_plan_is_bound
    Dir.mktmpdir("fix-plan-unbound") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      run_id = start_journal(root, nil).fetch("id")
      journal.save_convergence_state(run_id, { "clean_streak" => 2 }, pass_state: { "pass" => 1 })

      receipt = journal.bind_plan(run_id, { "digest" => "a" * 64, "source_digest" => "b" * 64 })
      run = journal.history.last

      assert receipt.fetch(:invalidated)
      assert_equal ["missing_prior_plan"], receipt.fetch(:dimensions)
      refute run.key?("convergence_state")
      refute run.key?("pass_state")
      assert_nil run.dig("convergence_invalidated", "previous_source_digest")
      assert_equal "b" * 64, run.dig("convergence_invalidated", "current_source_digest")
    end
  end

  def test_reaped_wrapper_terminalizes_phase_without_discarding_transaction_recovery
    Dir.mktmpdir("fix-reaped-phase") do |root|
      spawned_at = Time.now.to_f
      pid = fork do
        journal = Master::Fix::RunJournal.new(root:)
        id = start_journal(root, nil).fetch("id")
        journal.phase_start(id, "budget")
        journal.phase_finish(id, "budget")
        journal.phase_start(id, "plan")
        journal.pass_start(id, 1, transaction_id: "tx")
        exit! 0
      end
      assert Process.wait2(pid).last.success?

      journal = Master::Fix::RunJournal.new(root:)
      target = File.join(root, "MASTER")
      refute journal.reconcile_reaped_run!(pid:, target: File.join(root, "RAILS"), spawned_at:)
      refute journal.reconcile_reaped_run!(pid:, target:, spawned_at: spawned_at + 60)
      assert journal.reconcile_reaped_run!(pid:, target:, spawned_at:)
      row = journal.history.last
      assert_equal "crashed", row.fetch("state")
      assert_equal "interrupted", row.dig("phase", "state")
      assert_equal "budget", row.dig("last_completed_phase", "name")
      assert_equal "tx", journal.active_pass(row).fetch("transaction_id")
      refute journal.reconcile_reaped_run!(pid:, target:, spawned_at:)

      resumed = start_journal(root, nil)
      assert_equal row.fetch("id"), resumed.fetch("id")
      assert_equal "tx", journal.active_pass(resumed).fetch("transaction_id")
    end
  end

  def test_new_process_interrupts_abandoned_phase_before_replaying_it
    Dir.mktmpdir("fix-phase-resume") do |root|
      pid = fork do
        journal = Master::Fix::RunJournal.new(root:)
        run_id = start_journal(root, nil).fetch("id")
        journal.phase_start(run_id, "budget")
        journal.phase_finish(run_id, "budget")
        journal.phase_start(run_id, "plan")
        exit! 0
      end

      assert Process.wait2(pid).last.success?

      journal = Master::Fix::RunJournal.new(root:)
      active = start_journal(root, nil)
      assert_equal [true, "interrupted", "budget"],
                   [active.fetch("resumed"), active.dig("phase", "state"), active.dig("last_completed_phase", "name")]
      journal.phase_start(active.fetch("id"), "plan")
      journal.phase_finish(active.fetch("id"), "plan")
      recovered = journal.history.last
      assert_equal "done", recovered.dig("phase", "state")
      assert_equal %w[interrupted plan], recovered.fetch("last_interrupted_phase").values_at("state", "name")
    end
  end

  def test_first_run_imports_the_legacy_MASTER_state_and_keeps_rollback_sources
    Dir.mktmpdir("master-fix-state-cutover") do |root|
      master_root = File.join(root, "MASTER")
      legacy = File.join(master_root, ".master")
      legacy_assessments = File.join(legacy, "fix_assessments")
      FileUtils.mkdir_p(legacy_assessments, mode: 0o700)
      File.chmod(0o700, legacy)
      legacy_journal = File.join(legacy, "fix_runs.json")
      legacy_bytes = JSON.pretty_generate("version" => 1, "runs" => []) + "\n"
      File.write(legacy_journal, legacy_bytes, mode: "wb")
      File.chmod(0o600, legacy_journal)

      run_id = "a" * 20
      legacy_report = File.join(legacy_assessments, "#{run_id}.json")
      report_bytes = "{\"legacy\":true}\n"
      File.write(legacy_report, report_bytes, mode: "wb")
      File.chmod(0o600, legacy_report)

      journal = Master::Fix::RunJournal.new(root: master_root, bus: RecordingBus.new)
      run = journal.start_or_resume(
        target: master_root, files: [], max_passes: 1, budget_seconds: 60,
      )

      destination = File.join(root, ".master")
      assert File.file?(File.join(destination, "fix_runs.json"))
      assert File.file?(File.join(destination, "fix_assessments", "#{run_id}.json"))
      assert_equal report_bytes, File.binread(File.join(destination, "fix_assessments", "#{run_id}.json"))
      assert File.file?(File.join(destination, ".legacy-migration.json"))
      assert File.file?(legacy_journal), "the old journal remains available for rollback"
      assert_equal legacy_bytes, File.binread(legacy_journal)
      assert File.file?(legacy_report), "the old evidence artifact remains available for rollback"
      assert_equal run.fetch("id"), journal.history.last.fetch("id")
    end
  end

  def test_architecture_tournament_report_survives_journal_reconstruction_and_is_checksum_verified
    Dir.mktmpdir("master-architecture-journal") do |root|
      bus = RecordingBus.new
      journal = Master::Fix::RunJournal.new(root:, bus:)
      run = start_journal(root, bus)
      candidate = { "id" => "AX01", "title" => "Keep current boundaries", "score" => 77,
                    "scorecard" => { "source_evidence" => 20 }, "runtime_tests" => "NOT_RUN" }
      report = {
        "schema_version" => 2, "target" => "MASTER", "status" => "RUNNING",
        "requested_candidates_per_tree" => 30,
        "targets" => [{ "tree" => "MASTER", "status" => "COMPLETE", "requested" => 30,
                         "accepted" => 30, "qualified" => 10, "candidates" => Array.new(30, candidate),
                         "evidence_manifest" => [{ "path" => "MASTER/lib/owner.rb", "sha256" => "a" * 64 }] }],
        "brief" => "Runtime tests: NOT_RUN."
      }
      provenance = { "source_digest" => "a" * 64, "scope_digest" => "b" * 64,
                     "law_digest" => "c" * 64, "identity_digest" => "d" * 64 }
      receipt = journal.persist_architecture_report(run.fetch("id"), target: File.join(root, "MASTER"), report:, provenance:)

      assert receipt.fetch("readback_verified")
      assert_match(%r{\A\.master/fix_architecture/}, receipt.fetch("path"))
      path = File.join(root, receipt.fetch("path"))
      assert_equal 0, File.stat(path).mode & 0o077
      restored = Master::Fix::RunJournal.new(root:, bus:).verify_architecture_report(run.fetch("id"))
      assert_equal "verified", restored.fetch("status")
      assert_equal 30, restored.fetch("report").fetch("targets").first.fetch("candidates").size
      assert_equal provenance, restored.fetch("provenance")

      File.write(path, "tampered\n")
      assert_equal "checksum_mismatch", Master::Fix::RunJournal.new(root:, bus:).verify_architecture_report(run.fetch("id")).fetch("status")
    end
  end

  def test_architecture_report_cannot_be_pruned_between_write_and_receipt_indexing
    Dir.mktmpdir("master-architecture-prune-race") do |root|
      begin
      bus = RecordingBus.new
      journal = Master::Fix::RunJournal.new(root:, bus:)
      run = start_journal(root, bus)
      report = {
        "schema_version" => 2, "target" => "MASTER", "status" => "RUNNING",
        "targets" => [{ "tree" => "MASTER", "status" => "COMPLETE", "accepted" => 0, "candidates" => [] }],
        "brief" => "Publication remains recoverable."
      }
      provenance = { "source_digest" => "a" * 64, "scope_digest" => "b" * 64,
                     "law_digest" => "c" * 64, "identity_digest" => "d" * 64 }
      artifact_written = Queue.new
      continue_writer = Queue.new
      original_writer = journal.method(:write_atomic)
      journal.define_singleton_method(:write_atomic) do |file_path, payload, **options|
        result = original_writer.call(file_path, payload, **options)
        if file_path.to_s.include?(File.join(".master", "fix_architecture"))
          artifact_written << true
          continue_writer.pop
        end
        result
      end

      writer = Thread.new do
        journal.persist_architecture_report(
          run.fetch("id"), target: File.join(root, "MASTER"), report:, provenance:
        )
      end
      Timeout.timeout(5) { artifact_written.pop }

      pruner_started = Queue.new
      pruner = Thread.new do
        pruner_started << true
        journal.prune_architecture_reports!
      end
      pruner_started.pop
      assert_nil pruner.join(0.1), "pruner passed the journal lock while publication was incomplete"

      continue_writer << true
      receipt = writer.value
      pruner.value

      assert File.file?(File.join(root, receipt.fetch("path")))
      assert_equal "verified", journal.verify_architecture_report(run.fetch("id")).fetch("status")
      ensure
        continue_writer << true if continue_writer && writer&.alive?
        writer&.join(5)
        pruner&.join(5)
      end
    end
  end

  def test_assessment_pruner_keeps_current_receipts_even_with_stale_keep_ids
    Dir.mktmpdir("master-assessment-stale-prune") do |root|
      bus = RecordingBus.new
      journal = Master::Fix::RunJournal.new(root:, bus:)
      run = start_journal(root, bus)
      report = {
        "status" => "complete",
        "ledger" => { "summary" => { "expected_cells" => 0 }, "cells" => [] },
        "cells" => [],
        "dimensions" => {},
      }
      receipt = journal.persist_assessment_report(
        run.fetch("id"), target: File.join(root, "MASTER"), report:
      )
      current_path = File.join(root, receipt.fetch("path"))
      orphan_id = "f" * 20
      orphan_path = File.join(root, ".master", "fix_assessments", "#{orphan_id}.json")
      File.write(orphan_path, "{}")
      File.chmod(0o600, orphan_path)

      journal.prune_assessment_reports!(keep_ids: [])

      assert File.file?(current_path), "a stale keep_ids argument must not delete a currently indexed receipt"
      refute File.exist?(orphan_path), "unreferenced generated artifacts should still be reclaimed"
    end
  end

  def test_architecture_checkpoint_survives_a_real_child_process_exit
    Dir.mktmpdir("master-architecture-process-boundary") do |root|
      FileUtils.mkdir_p(File.join(root, "MASTER"))
      script = <<~'RUBY'
        require "json"
        require "master"
        require "fix/run_journal"

        class ProcessBoundaryBus
          def publish_required(*) = self
          def publish(*) = self
        end

        root = ARGV.fetch(0)
        journal = Master::Fix::RunJournal.new(root:, bus: ProcessBoundaryBus.new)
        run = journal.start_or_resume(
          target: File.join(root, "MASTER"), files: [], max_passes: 2, budget_seconds: 60
        )
        provenance = {
          "source_digest" => "a" * 64, "scope_digest" => "b" * 64,
          "law_digest" => "c" * 64, "identity_digest" => "d" * 64
        }
        report = {
          "schema_version" => 2, "target" => "MASTER", "status" => "RUNNING",
          "requested_candidates_per_tree" => 30,
          "targets" => [{
            "tree" => "MASTER", "status" => "COMPLETE", "requested" => 30,
            "accepted" => 30, "qualified" => 0, "winner" => nil,
            "candidates" => [], "evidence_manifest" => []
          }],
          "brief" => "Interrupted after one checkpoint."
        }
        journal.persist_architecture_report(
          run.fetch("id"), target: File.join(root, "MASTER"), report:, provenance:
        )
        puts JSON.generate("run_id" => run.fetch("id"))
      RUBY

      output, status = Open3.capture2e(
        RbConfig.ruby, "-rbundler/setup", "-I", File.join(Master::ROOT, "lib"), "-e", script, root,
        chdir: Master::ROOT
      )
      assert status.success?, "checkpoint writer process failed: #{output}"
      run_id = JSON.parse(output.lines.last).fetch("run_id")

      restored = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new).verify_architecture_report(run_id)

      assert_equal "verified", restored.fetch("status")
      assert_equal "RUNNING", restored.dig("report", "status")
      assert_equal "Interrupted after one checkpoint.", restored.dig("report", "brief")
    end
  end

  def test_assessment_verifier_refuses_a_symlinked_artifact
    Dir.mktmpdir("master-assessment-symlink-artifact") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "status" => "complete",
        "ledger" => { "summary" => { "expected_cells" => 0 }, "cells" => [] },
        "cells" => [],
        "dimensions" => {},
      }
      receipt = journal.persist_assessment_report(run.fetch("id"), target: File.join(root, "MASTER"), report:)
      path = File.join(root, receipt.fetch("path"))
      target = File.join(root, "outside-assessment.json")
      original = File.binread(path)
      File.write(target, original)
      File.chmod(0o600, target)
      File.unlink(path)
      File.symlink(target, path)

      result = journal.verify_assessment_report(run.fetch("id"))

      assert_equal "artifact_path_unsafe", result.fetch("status")
      assert_equal original, File.binread(target)
    end
  end

  def test_assessment_verifier_refuses_a_hard_linked_artifact
    Dir.mktmpdir("master-assessment-hardlink-artifact") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "status" => "complete",
        "ledger" => { "summary" => { "expected_cells" => 0 }, "cells" => [] },
        "cells" => [],
        "dimensions" => {},
      }
      receipt = journal.persist_assessment_report(run.fetch("id"), target: File.join(root, "MASTER"), report:)
      path = File.join(root, receipt.fetch("path"))
      target = File.join(root, "outside-assessment.json")
      File.link(path, target)

      result = journal.verify_assessment_report(run.fetch("id"))

      assert_equal "artifact_path_unsafe", result.fetch("status")
      assert_equal 2, File.stat(path).nlink
      assert File.file?(target)
    end
  end

  def test_architecture_verifier_refuses_a_symlinked_artifact
    Dir.mktmpdir("master-architecture-symlink-artifact") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "schema_version" => 2, "target" => "MASTER", "status" => "RUNNING",
        "targets" => [{ "tree" => "MASTER", "status" => "COMPLETE", "requested" => 1,
                        "accepted" => 1, "qualified" => 0, "winner" => nil,
                        "candidates" => [], "evidence_manifest" => [] }]
      }
      provenance = { "source_digest" => "a" * 64 }
      receipt = journal.persist_architecture_report(run.fetch("id"), target: File.join(root, "MASTER"), report:, provenance:)
      path = File.join(root, receipt.fetch("path"))
      target = File.join(root, "outside-architecture.json")
      original = File.binread(path)
      File.write(target, original)
      File.chmod(0o600, target)
      File.unlink(path)
      File.symlink(target, path)

      result = journal.verify_architecture_report(run.fetch("id"))

      assert_equal "artifact_path_unsafe", result.fetch("status")
      assert_equal original, File.binread(target)
    end
  end

  def test_assessment_verifier_rejects_invalid_utf8_before_json_parsing
    Dir.mktmpdir("master-assessment-invalid-utf8") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "status" => "complete",
        "ledger" => { "summary" => { "expected_cells" => 0 }, "cells" => [] },
        "cells" => [],
        "dimensions" => {},
      }
      receipt = journal.persist_assessment_report(run.fetch("id"), target: File.join(root, "MASTER"), report:)
      path = File.join(root, receipt.fetch("path"))
      File.binwrite(path, [0xFF, 0xFE].pack("C*"))
      File.chmod(0o600, path)

      result = journal.verify_assessment_report(run.fetch("id"))

      assert_equal "artifact_invalid_encoding", result.fetch("status")
      assert_equal [0xFF, 0xFE], File.binread(path).bytes
    end
  end

  def test_assessment_writer_tightens_an_existing_public_artifact_directory
    Dir.mktmpdir("master-assessment-private-directory") do |root|
      directory = File.join(root, ".master", "fix_assessments")
      FileUtils.mkdir_p(directory, mode: 0o755)
      File.chmod(0o755, directory)
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "status" => "complete",
        "ledger" => { "summary" => { "expected_cells" => 0 }, "cells" => [] },
        "cells" => [],
        "dimensions" => {},
      }

      journal.persist_assessment_report(run.fetch("id"), target: File.join(root, "MASTER"), report:)

      assert_equal 0o700, File.stat(directory).mode & 0o777
      artifact = Dir.children(directory).map { |name| File.join(directory, name) }.find { |path| File.file?(path) }
      refute_nil artifact
      assert_equal 0o600, File.stat(artifact).mode & 0o777
    end
  end

  def test_artifact_verifier_rejects_a_world_readable_artifact_directory
    Dir.mktmpdir("master-artifact-public-directory") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      run = start_journal(root, RecordingBus.new)
      report = {
        "schema_version" => 2, "target" => "MASTER", "status" => "RUNNING",
        "targets" => [{ "tree" => "MASTER", "status" => "COMPLETE", "requested" => 1,
                        "accepted" => 1, "qualified" => 0, "winner" => nil,
                        "candidates" => [], "evidence_manifest" => [] }]
      }
      provenance = { "source_digest" => "a" * 64 }
      receipt = journal.persist_architecture_report(run.fetch("id"), target: File.join(root, "MASTER"), report:, provenance:)
      directory = File.dirname(File.join(root, receipt.fetch("path")))
      File.chmod(0o755, directory)

      result = journal.verify_architecture_report(run.fetch("id"))

      assert_equal "artifact_directory_permissions_insecure", result.fetch("status")
      assert_equal "0755", result.fetch("mode")
    end
  end

  def test_journal_persistence_is_bracketed_by_required_metadata_events
    Dir.mktmpdir("master-journal-audit") do |root|
      bus = RecordingBus.new
      run = start_journal(root, bus)
      events = bus.events.select { |name, _| name.start_with?("fix:journal_lifecycle:") }

      assert_equal %w[fix:journal_lifecycle:before fix:journal_lifecycle:after], events.map(&:first)
      assert_equal events.first.last.fetch(:audit_id), events.last.last.fetch(:audit_id)
      assert_equal "persist", events.first.last.fetch(:operation)
      assert_equal "ok", events.last.last.fetch(:status)
      assert_equal 1, events.last.last.fetch(:item_count)
      assert File.file?(File.join(root, ".master", "fix_runs.json"))
      refute File.exist?(File.join(root, ".master", ".fix_runs.pending"))
      refute_includes events.inspect, "private.rb"
      refute_empty run.fetch("id")
    end
  end

  def test_missing_before_event_prevents_journal_write
    Dir.mktmpdir("master-journal-before-failure") do |root|
      bus = RecordingBus.new
      bus.failure = "fix:journal_lifecycle:before"

      error = assert_raises(IOError) { start_journal(root, bus) }

      assert_match(/required audit failure/, error.message)
      refute File.exist?(File.join(root, ".master", "fix_runs.json"))
      refute File.exist?(File.join(root, ".master", ".fix_runs.pending"))
    end
  end

  def test_missing_after_event_leaves_marker_and_blocks_resume
    Dir.mktmpdir("master-journal-after-failure") do |root|
      bus = RecordingBus.new
      bus.failure = "fix:journal_lifecycle:after"

      assert_raises(IOError) { start_journal(root, bus) }

      journal_path = File.join(root, ".master", "fix_runs.json")
      marker_path = File.join(root, ".master", ".fix_runs.pending")
      before = File.binread(journal_path)
      assert File.file?(marker_path)

      error = assert_raises(RuntimeError) do
        start_journal(root, RecordingBus.new)
      end

      assert_match(/lifecycle audit is incomplete/, error.message)
      assert_equal before, File.binread(journal_path), "resume must not mutate an ambiguously audited journal"
      assert File.file?(marker_path)
    end
  end
  def test_journal_reader_refuses_a_symlinked_journal_file
    Dir.mktmpdir("master-journal-read-symlink") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      state = File.join(root, ".master")
      Dir.mkdir(state, 0o700)
      target = File.join(root, "outside-journal.json")
      original = %({"version":1,"runs":[]}\n)
      File.write(target, original)
      File.chmod(0o600, target)
      File.symlink(target, File.join(state, "fix_runs.json"))

      error = assert_raises(IOError) { journal.history }

      assert_match(/symlinked, hard-linked or non-regular/, error.message)
      assert_equal original, File.read(target)
    end
  end

  def test_journal_reader_refuses_a_hard_linked_journal_file
    Dir.mktmpdir("master-journal-read-hardlink") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      state = File.join(root, ".master")
      Dir.mkdir(state, 0o700)
      target = File.join(root, "outside-journal.json")
      original = %({"version":1,"runs":[]}\n)
      File.write(target, original)
      File.chmod(0o600, target)
      File.link(target, File.join(state, "fix_runs.json"))

      error = assert_raises(IOError) { journal.send(:load) }

      assert_match(/symlinked, hard-linked or non-regular/, error.message)
      assert_equal original, File.read(target)
    end
  end

  def test_journal_reader_refuses_group_or_world_readable_state
    Dir.mktmpdir("master-journal-read-mode") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      state = File.join(root, ".master")
      Dir.mkdir(state, 0o700)
      path = File.join(state, "fix_runs.json")
      original = %({"version":1,"runs":[]}\n)
      File.write(path, original)
      File.chmod(0o644, path)

      error = assert_raises(IOError) { journal.send(:load) }

      assert_match(/permissions must be private/, error.message)
      assert_equal original, File.read(path)
    end
  end

  def test_journal_reader_refuses_a_symlinked_state_directory
    Dir.mktmpdir("master-journal-read-state-symlink") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      outside = File.join(root, "outside")
      Dir.mkdir(outside, 0o700)
      File.symlink(outside, File.join(root, ".master"))

      error = assert_raises(IOError) { journal.send(:load) }

      assert_match(/symlinked journal state directory/, error.message)
      refute File.exist?(File.join(outside, "fix_runs.json"))
    end
  end

  def test_journal_reader_refuses_invalid_utf8
    Dir.mktmpdir("master-journal-read-utf8") do |root|
      journal = Master::Fix::RunJournal.new(root:, bus: RecordingBus.new)
      state = File.join(root, ".master")
      Dir.mkdir(state, 0o700)
      path = File.join(state, "fix_runs.json")
      File.binwrite(path, [0xFF].pack("C"))
      File.chmod(0o600, path)

      error = assert_raises(EncodingError) { journal.send(:load) }

      assert_match(/invalid UTF-8/, error.message)
    end
  end

  def test_journal_lock_refuses_a_symlinked_state_directory
    Dir.mktmpdir("master-journal-lock-directory-symlink") do |root|
      outside = File.join(root, "outside")
      Dir.mkdir(outside, 0o700)
      File.symlink(outside, File.join(root, ".master"))

      error = assert_raises(IOError) { start_journal(root, RecordingBus.new) }

      assert_match(/symlinked journal state directory/, error.message)
      refute File.exist?(File.join(outside, "fix_runs.lock"))
      refute File.exist?(File.join(outside, "fix_runs.json"))
    end
  end

  def test_journal_lock_refuses_a_symlinked_lock_file
    Dir.mktmpdir("master-journal-lock-file-symlink") do |root|
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      outside = File.join(root, "outside-lock")
      File.write(outside, "preserve")
      File.chmod(0o600, outside)
      File.symlink(outside, File.join(directory, "fix_runs.lock"))

      error = assert_raises(IOError) { start_journal(root, RecordingBus.new) }

      assert_match(/symlinked journal lock/, error.message)
      assert_equal "preserve", File.read(outside)
      refute File.exist?(File.join(directory, "fix_runs.json"))
    end
  end

  def test_journal_lock_refuses_a_group_or_world_writable_state_directory
    Dir.mktmpdir("master-journal-writable-directory") do |root|
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      File.chmod(0o770, directory)

      error = assert_raises(IOError) { start_journal(root, RecordingBus.new) }

      assert_match(/group\/world-writable journal state directory/, error.message)
      refute File.exist?(File.join(directory, "fix_runs.lock"))
      refute File.exist?(File.join(directory, "fix_runs.json"))
    end
  end

  def test_journal_lock_refuses_a_non_private_existing_lock_file
    Dir.mktmpdir("master-journal-lock-mode") do |root|
      directory = File.join(root, ".master")
      Dir.mkdir(directory, 0o700)
      lock = File.join(directory, "fix_runs.lock")
      File.write(lock, "")
      File.chmod(0o644, lock)

      error = assert_raises(IOError) { start_journal(root, RecordingBus.new) }

      assert_match(/permissions must be private/, error.message)
      assert_equal 0o644, File.stat(lock).mode & 0o777
      refute File.exist?(File.join(directory, "fix_runs.json"))
    end
  end

  def gone_pid
    pid = Process.spawn("true")
    Process.wait(pid)
    pid
  end

  def plant_marker(root, pid)
    path = File.join(root, ".master", ".fix_runs.pending")
    File.write(path, JSON.generate(pid:, subject: "deadrun", operation: "persist") + "\n")
    path
  end

  def test_marker_left_by_a_gone_process_is_cleared_and_the_run_proceeds
    Dir.mktmpdir("master-journal-dead-marker") do |root|
      first = start_journal(root, RecordingBus.new)
      marker = plant_marker(root, gone_pid)

      out, = capture_io { @run = start_journal(root, RecordingBus.new) }

      refute File.exist?(marker), "a gone writer's marker must not wedge every later run"
      assert_match(%r{cleared \.master/\.fix_runs\.pending left by gone pid=\d+ subject=deadrun}, out)
      assert_equal first.fetch("id"), @run.fetch("id")
      assert @run.fetch("resumed")
    end
  end

  def test_marker_held_by_a_live_process_still_refuses
    Dir.mktmpdir("master-journal-live-marker") do |root|
      start_journal(root, RecordingBus.new)
      journal_path = File.join(root, ".master", "fix_runs.json")
      before = File.binread(journal_path)
      marker = plant_marker(root, Process.pid)

      error = assert_raises(RuntimeError) { start_journal(root, RecordingBus.new) }

      assert_match(/lifecycle audit is incomplete/, error.message)
      assert File.file?(marker)
      assert_equal before, File.binread(journal_path)
    end
  end

  def test_assessment_matrix_validator_rejects_duplicate_axes
    report = {
      "schema_version" => 3,
      "status" => "incomplete",
      "ledger" => {
        "schema_version" => 2,
        "summary" => {},
        "cells" => [],
        "streams" => %w[lexical_violations lexical_violations],
        "surfaces" => ["whole_file"],
        "laws" => [],
      },
    }

    result = Master::Fix::RunJournal.allocate.send(:validate_assessment_matrix_report, report)

    assert_equal "matrix_duplicate_axes", result.fetch("status")
  end

  def test_assessment_matrix_validator_rejects_a_false_clean_streak
    report = {
      "schema_version" => 3,
      "status" => "incomplete",
      "ledger" => {
        "schema_version" => 2,
        "summary" => {
          "clean_passes_required" => 1,
          "generation" => 1,
          "last_mutation_iteration" => 0,
          "laws" => 1,
          "expected_cells" => 1,
        },
        "cells" => [{
          "law" => "FIXTURE_LAW",
          "stream" => "lexical_violations",
          "surface" => "whole_file",
          "status" => "assessed_clean",
          "readings" => [{
            "status" => "assessed_clean",
            "iteration" => 1,
            "generation" => 1,
            "evidence" => ["fixture evidence"],
          }],
          "clean_streak" => 0,
        }],
        "streams" => ["lexical_violations"],
        "surfaces" => ["whole_file"],
        "laws" => ["FIXTURE_LAW"],
      },
    }

    result = Master::Fix::RunJournal.allocate.send(:validate_assessment_matrix_report, report)

    assert_equal "matrix_clean_streak_mismatch", result.fetch("status")
    assert_equal %w[FIXTURE_LAW lexical_violations whole_file], result.fetch("cell")
  end

end

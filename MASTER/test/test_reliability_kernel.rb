# frozen_string_literal: true

require_relative "test_helper"

class TestReliabilityKernel < Minitest::Test
  # The journal lives in the repository's fix state, which for a bare tmpdir
  # is root/.master, not the root itself.
  def journal_path(root) = File.join(MasterPaths.fix_state(root:), Master::Fix::RunJournal::PATH)

  def test_deadline_uses_elapsed_time_not_wall_clock
    deadline = Master::Ground::Reliability::Deadline.new(1)

    assert_operator deadline.remaining, :<=, 1.0
    refute deadline.expired?
    assert_operator deadline.at, :>, Time.now
  end

  def test_deadline_rejects_non_positive_budget
    assert_raises(ArgumentError) { Master::Ground::Reliability::Deadline.new(0) }
    assert_raises(ArgumentError) { Master::Ground::Reliability::Deadline.new(-1) }
  end

  def test_status_has_explicit_health_states
    assert Master::Ground::Reliability::Status.healthy.healthy?
    assert Master::Ground::Reliability::Status.degraded("offline").degraded?
    assert Master::Ground::Reliability::Status.failed("disk").failed?
  end

  def test_fix_journal_records_and_resumes_an_interrupted_run
    with_resumed_run do |first, resumed, root|
      assert_equal first["id"], resumed["id"]
      assert resumed["resumed"]
      assert_equal 2, Master::Fix::RunJournal.new(root:).next_pass(resumed)
      assert_equal 1, resumed["resume_count"]
      assert_resumed_process_ownership(resumed, root)
    end
  end

  def with_resumed_run
    Dir.mktmpdir("master-reliability") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      first = journal.start_or_resume(target: root, files: [File.join(root, "a.rb")],
                                      max_passes: 15, budget_seconds: 60)
      journal.pass_start(first["id"], 1, transaction_id: "test-pass")
      journal.pass_finish(first["id"], 1, status: :continue, message: "still fixing")
      resumed = Master::Fix::RunJournal.new(root:).start_or_resume(
        target: root, files: [File.join(root, "a.rb")], max_passes: 15, budget_seconds: 60,
      )
      yield first, resumed, root
    end
  end

  def assert_resumed_process_ownership(resumed, root)
    assert_equal Process.pid, resumed["pid"]
    assert_equal Master::Fix::RunJournal.instance_id, resumed["process_token"]
    assert_equal resumed["pid"], Master::Fix::RunJournal.new(root:).history.last["pid"]
  end

  def test_fix_journal_replays_an_active_pass_after_crash
    Dir.mktmpdir("master-reliability") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      first = journal.start_or_resume(target: root, files: [], max_passes: 5, budget_seconds: 30)
      journal.pass_start(first["id"], 1, transaction_id: "test-pass")
      journal.crash(first["id"], "killed during pass")

      resumed = Master::Fix::RunJournal.new(root:).start_or_resume(
        target: root, files: [], max_passes: 5, budget_seconds: 30,
      )

      assert resumed["resumed"]
      assert_equal "active", resumed["state"]
      assert_equal 1, Master::Fix::RunJournal.new(root:).next_pass(resumed)
    end
  end

  # A crashed run on one target, its process gone, blocked /fix on every other
  # target until someone reran exactly that one.
  def test_a_dead_run_on_another_target_is_interrupted_not_blocking
    Dir.mktmpdir("master-reliability") do |root|
      studio = File.join(root, "STUDIO")
      rails = File.join(root, "RAILS")
      journal = Master::Fix::RunJournal.new(root:)
      stale = journal.start_or_resume(target: studio, files: [], max_passes: 5, budget_seconds: 30)
      journal.crash(stale["id"], "file too long")
      path = journal_path(root)
      File.write(path, File.read(path).sub(/"pid": ?\d+/, %("pid": 999999999)))

      fresh = Master::Fix::RunJournal.new(root:).start_or_resume(target: rails, files: [], max_passes: 5, budget_seconds: 30)

      refute fresh["resumed"]
      assert_equal "RAILS", fresh["target"]
      old = Master::Fix::RunJournal.new(root:).history.find { |run| run["id"] == stale["id"] }
      assert_equal "interrupted", old["state"]
    end
  end

  def test_fix_journal_refuses_unknown_terminal_states_without_mutating_the_run
    Dir.mktmpdir("master-reliability-terminal-policy") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      run = journal.start_or_resume(target: root, files: [], max_passes: 1, budget_seconds: 5)

      error = assert_raises(ArgumentError) do
        journal.terminal(run["id"], :mystery, message: "must not be persisted")
      end

      assert_match(/unknown \/fix terminal state/, error.message)
      current = Master::Fix::RunJournal.new(root:).history.find { |entry| entry["id"] == run["id"] }
      assert_equal "active", current["state"]
      refute current.key?("finished_at")
    end
  end

  def test_fix_journal_marks_terminal_runs_and_starts_the_next_run
    Dir.mktmpdir("master-reliability") do |root|
      journal = Master::Fix::RunJournal.new(root:)
      first = journal.start_or_resume(target: root, files: [], max_passes: 1, budget_seconds: 5)
      journal.terminal(first["id"], :done, message: "clean")
      second = journal.start_or_resume(target: root, files: [], max_passes: 1, budget_seconds: 5)

      refute_equal first["id"], second["id"]
      refute second["resumed"]
      assert_equal "active", second["state"]
    end
  end

  # The journal guards its own permissions before it reads a byte, so a test
  # that wants to reach the JSON parser has to write the file the way the
  # writer does. Writing it world-readable proved the permission guard instead,
  # and reported it as an IOError where a corrupt journal was expected.
  def test_corrupt_journal_fails_loudly
    Dir.mktmpdir("master-reliability") do |root|
      path = journal_path(root)
      FileUtils.mkdir_p(File.dirname(path))
      # The guard reads the state directory too, and a umask that hands the
      # group a write bit would test the directory refusal, not the parser.
      File.chmod(0o700, File.dirname(path))
      File.write(path, "{not-json")
      File.chmod(0o600, path)

      error = assert_raises(RuntimeError) do
        Master::Fix::RunJournal.new(root:).history
      end

      assert_match(/fix journal is corrupt/, error.message)
    end
  end

  def test_a_journal_other_users_can_read_is_refused_before_it_is_parsed
    Dir.mktmpdir("master-reliability") do |root|
      path = journal_path(root)
      FileUtils.mkdir_p(File.dirname(path))
      File.chmod(0o700, File.dirname(path))
      File.write(path, JSON.generate("version" => 1, "runs" => []))
      File.chmod(0o644, path)

      error = assert_raises(IOError) { Master::Fix::RunJournal.new(root:).history }

      assert_match(/permissions must be private/, error.message)
    end
  end
end

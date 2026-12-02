# frozen_string_literal: true

require_relative "test_helper"
require "fix/kernel"

# A run left delivery_failed with its recovery manifest gone could neither resume nor be
# replaced; bin/operator fix abandon closes it so the next /fix starts fresh.
class TestFixAbandon < Minitest::Test
  def with_journal
    Dir.mktmpdir do |root|
      state = File.join(root, "state")
      FileUtils.mkdir_p([File.join(root, "MASTER"), state])
      yield Master::Fix::RunJournal.new(root:, state_root: state), root, state
    end
  end

  def start(journal, root)
    journal.start_or_resume(target: File.join(root, "MASTER"), files: [], max_passes: 2, budget_seconds: 60)
  end

  def strand(state, id, pid:)
    path = File.join(state, "fix_runs.json")
    data = JSON.parse(File.read(path))
    run = data["runs"].find { |row| row["id"] == id }
    run["state"] = "delivery_failed"
    run["pid"] = pid
    File.write(path, JSON.generate(data))
  end

  def test_a_stranded_run_is_closed_and_the_next_run_is_fresh
    with_journal do |journal, root, state|
      first = start(journal, root).fetch("id")
      strand(state, first, pid: 999_999)

      assert_equal first, journal.abandon!(reason: "recovery manifest missing")
      refute_equal first, start(journal, root).fetch("id")
    end
  end

  def test_a_live_run_is_refused
    with_journal do |journal, root, state|
      first = start(journal, root).fetch("id")
      strand(state, first, pid: Process.pid)

      assert_raises(RuntimeError) { journal.abandon!(reason: "test") }
    end
  end

  def test_nothing_open_is_nil
    with_journal { |journal, _root, _state| assert_nil journal.abandon!(reason: "test") }
  end
end

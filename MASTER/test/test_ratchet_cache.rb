# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "tmpdir"
require_relative "../lib/operator/ratchet_cache"
require_relative "../lib/operator/ratchets"

# The ratchet stage cost 15 minutes before the first repair of the 2026-11-05 RAILS run and the same
# again after the last; the rows that read MASTER alone cannot move under a RAILS repair.
class TestRatchetCache < Minitest::Test
  Cache = Operator::RatchetCache
  Row = Operator::Ratchets::Row

  def setup
    @enabled = ENV["MASTER_RATCHET_CACHE"]
    ENV["MASTER_RATCHET_CACHE"] = "1"
  end

  def teardown = ENV["MASTER_RATCHET_CACHE"] = @enabled

  def with_repo
    Dir.mktmpdir("ratchet-cache") do |root|
      %w[MASTER RAILS].each do |tree|
        FileUtils.mkdir_p(File.join(root, tree))
        File.write(File.join(root, tree, "a.rb"), "x = 1\n")
      end

      git = ["git", "-C", root]
      system(*git, "init", "-q") && system(*git, "add", ".") &&
        system(*git, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "seed")
      @cache = Cache.new(root:, path: File.join(root, "cache.json"))
      @cache_path = File.join(root, "cache.json")
      yield root
    end
  end

  SELFTEST = Row.new(name: "selftest", current: 3, ceiling: 0, direction: :down)

  def measure(calls, row: SELFTEST)
    @cache.fetch("selftest", trees: %w[MASTER], row_class: Row) do
      calls << 1
      [row]
    end
  end

  def test_a_group_is_measured_again_only_when_its_own_tree_changes
    with_repo do |root|
      calls = []
      measure(calls)
      File.write(File.join(root, "RAILS", "a.rb"), "x = 2\n")
      rows = measure(calls)

      assert_equal 1, calls.size, "a RAILS edit moved a MASTER-only row"
      assert_equal [3, 0, :down], [rows.first.current, rows.first.ceiling, rows.first.direction]

      File.write(File.join(root, "MASTER", "new.rb"), "y = 1\n")
      measure(calls)
      assert_equal 2, calls.size, "an untracked MASTER file must count"
    end
  end

  def test_unratcheted_selfcheck_observation_is_exactly_reusable
    with_repo do |root|
      row = Row.new(name: "selfcheck", current: 0, ceiling: nil, direction: :down, note: "no recorded ceiling")
      read = -> { @cache.fetch("selfcheck", trees: %w[MASTER], row_class: Row, cache_only: true) { flunk "cold scan launched" } }
      assert Operator::Ratchets.inconclusive?(read.call)
      @cache.fetch("selfcheck", trees: %w[MASTER], row_class: Row) { [row] }
      result = read.call.first
      assert_equal 0, result.current
      assert_equal "observed", result.state
      refute Operator::Ratchets.inconclusive?([result])
      File.write(File.join(root, "MASTER", "a.rb"), "x = 2\n")
      assert Operator::Ratchets.inconclusive?(read.call)
    end
  end

  def test_unknown_missing_ceiling_is_not_a_cacheable_observation
    with_repo do
      row = Row.new(name: "other", current: 0, ceiling: nil, direction: :down, note: "no recorded ceiling")
      @cache.fetch("other", trees: %w[MASTER], row_class: Row) { [row] }
      refute File.exist?(@cache_path)
    end
  end

  def test_group_fingerprint_batches_git_queries_without_losing_scope
    with_repo do |root|
      calls = []
      original = @cache.method(:git)
      @cache.stub(:git, ->(*args) { calls << args; original.call(*args) }) do
        before = @cache.key_for(%w[MASTER RAILS])
        assert_equal %w[rev-parse diff ls-files], calls.map(&:first)
        assert_equal before, @cache.key_for(%w[RAILS MASTER MASTER])
        refute_equal before, @cache.key_for(%w[MASTER])
        File.write(File.join(root, "RAILS", "a.rb"), "x = 2\n")
        refute_equal before, @cache.key_for(%w[MASTER RAILS])
      end
    end
  end

  def test_untracked_mode_and_symlink_identity_invalidate_the_receipt
    with_repo do |root|
      path = File.join(root, "MASTER", "new.rb")
      File.write(path, "x = 1\n")
      before = @cache.key_for(%w[MASTER])
      File.chmod(0o755, path)
      after = @cache.key_for(%w[MASTER])
      refute_equal before, after

      File.unlink(path)
      File.symlink("a.rb", path)
      first_link = @cache.key_for(%w[MASTER])
      refute_equal after, first_link
      File.unlink(path)
      File.symlink("../RAILS/a.rb", path)
      second_link = @cache.key_for(%w[MASTER])
      refute_equal first_link, second_link
      File.write(File.join(root, "RAILS", "a.rb"), "x = 2\n")
      refute_equal second_link, @cache.key_for(%w[MASTER])
    end
  end

  def test_changed_inputs_during_measurement_are_inconclusive_and_not_cached
    with_repo do |root|
      measure([])
      before = File.binread(@cache_path)
      File.write(File.join(root, "MASTER", "a.rb"), "x = 2\n")
      result = @cache.fetch("selftest", trees: %w[MASTER], row_class: Row) do
        File.write(File.join(root, "MASTER", "a.rb"), "x = 3\n")
        [SELFTEST]
      end
      assert Operator::Ratchets.inconclusive?(result)
      refute Operator::Ratchets.ok?(result)
      assert_includes result.first.note, "measurement inputs changed"
      assert_equal before, File.binread(@cache_path)
      assert_equal 3, measure([]).first.current
    end
  end

  def test_failed_post_measurement_fingerprint_is_inconclusive
    with_repo do
      key = @cache.key_for(%w[MASTER])
      calls = 0
      @cache.stub(:key_for, ->(*) { calls += 1; calls == 1 ? key : raise(Cache::FingerprintError, "git unavailable") }) do
        rows = measure([])
        assert Operator::Ratchets.inconclusive?(rows)
        refute File.exist?(@cache_path)
      end
    end
  end

  def test_snapshot_uses_the_shared_atomic_writer
    with_repo do
      calls = []
      writer = Master::Io::AtomicWrite.method(:write_atomic)
      instrumented = lambda do |path, content, **options|
        calls << [path, content]
        writer.call(path, content, **options)
      end
      Master::Io::AtomicWrite.stub(:write_atomic, instrumented) do
        measure([])
      end

      assert_equal 1, calls.length
      assert_equal @cache_path, calls.first.first
      assert_includes JSON.parse(calls.first.last), "selftest"
      assert_empty Dir.glob(File.join(File.dirname(@cache_path), ".master_atomic_*"))
    end
  end

  def test_fingerprint_failure_cannot_reuse_or_replace_receipt
    with_repo do
      calls = []
      measure(calls)
      before = File.read(@cache_path)
      error = ->(*) { raise Cache::FingerprintError, "git unavailable" }
      @cache.stub(:key_for, error) { measure(calls) }
      assert_equal 2, calls.size
      assert_equal before, File.read(@cache_path)
    end
  end

  def test_runtime_change_invalidates_even_stale_receipt
    with_repo do
      calls = []
      measure(calls)
      @cache.stub(:runtime_key, "different-runtime") do
        @cache.fetch("selftest", trees: %w[MASTER], row_class: Row, stale_ok: true) do
          calls << 1
          [SELFTEST]
        end
      end
      assert_equal 2, calls.size
    end
  end

  def test_an_unreadable_row_is_never_kept
    with_repo do |root|
      calls = []
      blind = Row.new(name: "selftest", current: nil, ceiling: 0, direction: :down)
      2.times { measure(calls, row: blind) }

      assert_equal 2, calls.size
    end
  end

  # law_audit.blind and law_audit.saturated each ran the whole audit, about twenty minutes cold.
  def test_one_measurement_runs_the_law_audit_once
    require_relative "../lib/operator/law_audit"
    audits = 0
    report = { fixture_blindness: [], saturation: [] }
    Operator::LawAudit.stub(:audit, -> { (audits += 1) && report }) do
      Operator::Ratchets.instance_variable_set(:@law_audit, nil)
      Operator::Ratchets.law_reach_and_blind_rows + Operator::Ratchets.law_saturation_and_silent_rows
    end

    assert_equal 1, audits
  end

  def test_cache_only_never_measures_cold_or_changed_inputs
    with_repo do |root|
      fetch = -> { @cache.fetch("selftest", trees: %w[MASTER], row_class: Row, cache_only: true) { flunk "cold audit launched" } }
      cold = fetch.call
      assert Operator::Ratchets.inconclusive?(cold)
      refute Operator::Ratchets.ok?(cold)
      refute File.exist?(@cache_path)

      calls = []
      measure(calls)
      assert_equal 3, fetch.call.first.current
      before = File.read(@cache_path)
      File.write(File.join(root, "MASTER", "a.rb"), "x = 2\n")
      assert Operator::Ratchets.inconclusive?(fetch.call)
      assert_equal before, File.read(@cache_path)
      measure(calls)
      assert_equal 2, calls.size
      assert_equal 3, fetch.call.first.current
    end
  end

  def test_cold_cache_only_does_not_fingerprint_the_checkout
    with_repo do
      @cache.stub(:key_for, ->(*) { flunk "fingerprinted a missing receipt" }) do
        rows = @cache.fetch("selftest", trees: %w[MASTER], row_class: Row, cache_only: true) { flunk "audit launched" }
        assert Operator::Ratchets.inconclusive?(rows)
      end
    end
  end

  def test_cache_only_does_not_measure_with_disabled_or_broken_cache
    with_repo do
      fetch = -> { @cache.fetch("selftest", trees: %w[MASTER], row_class: Row, cache_only: true) { flunk "audit launched" } }
      measure([])
      @cache.stub(:key_for, ->(*) { raise Cache::FingerprintError, "git unavailable" }) do
        assert Operator::Ratchets.inconclusive?(fetch.call)
      end
      ENV["MASTER_RATCHET_CACHE"] = "0"
      assert Operator::Ratchets.inconclusive?(fetch.call)
    end
  end

  def test_empty_or_malformed_receipt_is_not_evidence
    with_repo do
      calls = []
      measure(calls)
      stored = JSON.parse(File.read(@cache_path))
      [[], [{"name" => "broken", "direction" => []}]].each do |rows|
        stored["selftest"]["rows"] = rows
        File.write(@cache_path, JSON.generate(stored))
        result = @cache.fetch("selftest", trees: %w[MASTER], row_class: Row, cache_only: true) { flunk "audit launched" }
        assert Operator::Ratchets.inconclusive?(result)
      end
    end
  end

  # Explicit diagnostic mode may show a changed-key group from a previous receipt, tagged
  # stale in each row note (the ~20-minute cold law audit answered nothing before the
  # first repair otherwise); the closing measure without stale_ok measures fresh and
  # its rows carry no tag.
  def test_stale_ok_serves_the_previous_receipt_tagged
    with_repo do
      calls = []
      fresh = @cache.fetch("law_audit", trees: %w[MASTER], row_class: Row) { (calls << 1) && [SELFTEST] }
      assert_equal 1, calls.size

      # Rewrite the stored key: the trees have moved since the receipt measured.
      stored = JSON.parse(File.read(@cache_path))
      stored["law_audit"]["key"] = "nudge-#{stored['law_audit']['key']}"
      File.write(@cache_path, JSON.generate(stored))

      stale = @cache.fetch("law_audit", trees: %w[MASTER], row_class: Row, stale_ok: true) { (calls << 1) && [] }
      assert_equal 1, calls.size, "stale_ok must not re-measure a changed-key group"
      assert_equal 3, stale.first.current
      assert_includes stale.first.note, "stale receipt"
      refute_includes fresh.first.note.to_s, "stale receipt"

      # The default stays exact: the closing proof always measures afresh.
      @cache.fetch("law_audit", trees: %w[MASTER], row_class: Row) { (calls << 1) && [SELFTEST] }
      assert_equal 2, calls.size
    end
  end
end

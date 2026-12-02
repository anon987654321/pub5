# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require_relative "../tools/audit/dup_census"

# A tracked symlink and its target read as one file twice. They cannot diverge, which is the
# failure the census counts, so a symlink is never a member of a duplicate set
# (FUN/zshrc.shared -> OPENBSD/lib/zshrc.shared pushed the count over its ceiling).
class TestDupCensus < Minitest::Test
  def test_no_duplicate_set_holds_a_symlink
    linked = Operator::DupCensus.sets.values.flatten.select { |path| File.symlink?(File.join(Operator::DupCensus::ROOT, path)) }

    assert_empty linked, "symlinks counted as duplicate copies: #{linked.join(", ")}"
  end

  def test_duplicate_overage_is_advisory_unless_strict_or_recording
    census = Operator::DupCensus
    sets = { ["digest", 200] => %w[a b] }
    census.stub(:sets, sets) do
      census.stub(:ceiling, 0) do
        census.stub(:recorded_members, []) do
          capture_io do
            assert_equal 0, census.run(strict: false)
            assert_equal 1, census.run(strict: true)
            assert_equal 1, census.run(ratchet: true, strict: false)
          end
        end
      end
    end
  end

  def test_hash_only_equal_size_candidates_and_exclude_symlinks
    Dir.mktmpdir("duplicate-census") do |root|
      { "a" => "x" * 200, "b" => "x" * 200, "c" => "y" * 200,
        "unique" => "z" * 201, "tiny" => "x" }.each { |name, data| File.write(File.join(root, name), data) }
      File.symlink("a", File.join(root, "link"))
      calls = []
      digest = Digest::SHA256.method(:file)
      Digest::SHA256.stub(:file, ->(path) { calls << File.basename(path); digest.call(path) }) do
        sets = Operator::DupCensus.duplicate_sets(%w[a b c unique tiny link], root:)
        assert_equal [%w[a b]], sets.values
      end
      assert_equal %w[a b c], calls.sort
    end
  end

end

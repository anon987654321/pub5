# frozen_string_literal: true

require_relative "test_helper"

class TestSnapshotArtifact < Minitest::Test
  def test_multibyte_file_is_preserved_exactly
    Dir.mktmpdir do |dir|
      path = File.join(dir, "sample.rb")
      source = "€" * 4_000 + "\nlast line\n"
      File.write(path, source)

      result = Master::CLI::CommandRegistry.snapshot_artifact(path)
      assert_equal Encoding::UTF_8, result.encoding
      assert_equal source, result
    end
  end

  def test_directory_snapshot_preserves_every_eligible_file
    Dir.mktmpdir do |dir|
      expected = 45.times.map do |i|
        name = format("file_%02d.rb", i)
        source = "€" * 4_000 + "\nlast line #{i}\n"
        File.write(File.join(dir, name), source)
        "--- #{name} ---\n#{source}"
      end.join("\n\n")

      result = Master::CLI::CommandRegistry.snapshot_artifact(dir)
      assert_equal Encoding::UTF_8, result.encoding
      assert_equal expected, result
    end
  end

  def test_binary_or_invalid_text_is_rejected_instead_of_scrubbed
    Dir.mktmpdir do |dir|
      path = File.join(dir, "invalid.rb")
      File.binwrite(path, "\xFF")
      assert_raises(ArgumentError) { Master::CLI::CommandRegistry.snapshot_artifact(path) }
    end
  end
end

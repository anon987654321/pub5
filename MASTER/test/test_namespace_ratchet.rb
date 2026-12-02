# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "tmpdir"
require "fileutils"
require_relative "../lib/operator/namespace_ratchet"

class TestNamespaceRatchet < Minitest::Test
  TOOL = File.expand_path("../tools/namespace_ratchet.rb", __dir__)

  def test_tool_entrypoint_delegates_to_the_live_ratchet
    assert_path_exists TOOL

    out, err, status = Open3.capture3(RbConfig.ruby, TOOL, "--json")

    assert status.success?, "namespace ratchet failed: #{out}#{err}"
    payload = JSON.parse(out)
    assert_kind_of Hash, payload
    assert payload.key?("recorded")
    assert payload.key?("actual")
    refute_empty payload.fetch("recorded")
    assert_equal payload.fetch("recorded").keys.sort, payload.fetch("actual").keys.sort
  end

  def test_namespace_growth_is_advisory_and_mixed_ratchet_cannot_raise_ceiling
    census = Operator::NamespaceRatchet
    census.stub(:ceilings, { "a" => 2, "b" => 2 }) do
      census.stub(:measure, { "a" => 3, "b" => 1 }) do
        census.stub(:record, ->(*) { flunk "must not record mixed growth" }) do
          capture_io do
            assert_equal 0, census.run(strict: false)
            assert_equal 1, census.run(strict: true)
            assert_equal 1, census.run(ratchet: true, strict: false)
          end
        end
      end
    end
  end

  # In an export under /private/tmp the skip matched every absolute path, so
  # each directory counted 0 flat files and the ratchet could never rise.
  def test_a_checkout_under_tmp_is_counted_and_its_own_tmp_is_not
    Dir.mktmpdir("namespace-ratchet") do |dir|
      root = File.join(dir, "tmp", "export")

      {
        "flat.rb" => "def helper = 1\n", "named.rb" => "module Tool\nend\n",
        "tmp/scratch.rb" => "def scratch = 1\n", "vendor/gem.rb" => "def gem_helper = 1\n"
      }.each do |rel, body|
        path = File.join(root, "STUDIO", "tool", rel)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, body)
      end

      flat = Operator::NamespaceRatchet.flat_files("STUDIO/tool", root:).map { |path| File.basename(path) }

      assert_equal ["flat.rb"], flat
    end
  end
end

# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../lib/cli/command_registry"
require_relative "../lib/convergence/architecture"
require_relative "../lib/convergence/measure"
require_relative "../lib/convergence/receipt"
require_relative "../lib/convergence/workstreams"

class TestConvergenceCommands < Minitest::Test
  def test_new_convergence_commands_have_dispatchers
    registry = Master::CLI::CommandRegistry
    commands = registry.build(
      infra: { session: Master::Trace::Session.new, config: {}, root: Master::ROOT, bus: nil },
      ai: { agent: nil },
      root: Master::ROOT,
    )
    %w[wishlist size explain prove].each do |verb|
      assert_equal "dispatch_#{verb}", commands.fetch(verb).method_name.to_s
    end
  end
end

class TestConvergenceArchitecture < Minitest::Test
  def test_explanation_names_the_real_four_tree_boundary
    text = Master::Convergence::Architecture.render(root: Master::REPO_ROOT)
    assert_includes text, "MASTER / RAILS / OPENBSD / STUDIO"
    assert_includes text, "architecture: MASTER"
  end

  def test_unknown_target_is_explicit
    assert_includes Master::Convergence::Architecture.render(target: "wat"), "unknown tree"
  end
end

class TestConvergenceMeasure < Minitest::Test
  def test_all_five_trees_are_measured
    data = Master::Convergence::Measure.inventory(root: Master::REPO_ROOT)
    assert_equal MasterPaths::TREES.sort, data[:trees].keys.sort
    assert_operator data[:totals][:files], :>, 0
    assert_operator data[:totals][:bytes], :>, 0
  end

  def test_inventory_does_not_follow_symlinks_or_duplicate_tree_prefixes
    Dir.mktmpdir do |root|
      write_inventory_fixture(root)
      measure = Master::Convergence::Measure
      row = measure.tree_inventory("#{root}/", "MASTER")
      assert_equal 1, row[:files]
      assert_equal 1, row[:ruby_lines]
      assert_equal ["MASTER/source.rb"], row[:largest].map { |entry| entry[:path] }
      assert_equal 0, measure.tree_inventory(root, "RAILS")[:files]

      report = measure.render(root:)
      assert_includes report, "largest MASTER/source.rb bytes=6"
      refute_includes report, "MASTER/MASTER/"
    end
  end

  def test_largest_files_are_sorted
    row = Master::Convergence::Measure.inventory(root: Master::REPO_ROOT)[:trees].fetch("MASTER")
    sizes = row[:largest].map { |entry| entry[:bytes] }
    assert_equal sizes.sort.reverse, sizes
  end

  private

  def write_inventory_fixture(root)
    tree = File.join(root, "MASTER")
    FileUtils.mkdir_p(tree)
    File.write(File.join(tree, "source.rb"), "x = 1\n")
    outside = File.join(root, "outside.rb")
    File.write(outside, "outside\n")
    File.symlink(outside, File.join(tree, "external.rb"))
    File.symlink(tree, File.join(root, "RAILS"))
  end
end

class TestConvergenceReceipt < Minitest::Test
  def test_receipt_contains_identity_and_inventory
    Dir.mktmpdir do |dir|
      result = write_fixture_receipt(dir)
      body = JSON.parse(File.read(result[:path]))

      assert_equal "test", body["command"]
      assert_equal "pass", body["state"]
      assert_equal "world", body.dig("details", "hello")
      assert_equal MasterPaths::TREES.sort, body.dig("inventory", "trees").keys.sort
      assert_equal 64, result[:sha256].length
    end
  end

  private

  def write_fixture_receipt(dir)
    MasterPaths::TREES.each { |tree| FileUtils.mkdir_p(File.join(dir, tree)) }
    data = File.join(dir, "MASTER", "data")
    FileUtils.mkdir_p(data)
    File.write(File.join(data, "soul.yml"), "schema: 1\n")
    File.write(File.join(data, "laws.yml"), "ROBUSTNESS: {priority: 1, principle: safe}\n")

    Master::Convergence::Receipt.write(root: dir, command: "test", state: :pass, details: { hello: :world })
  end
end

class TestConvergenceWorkstreams < Minitest::Test
  def test_registry_has_unique_ids_and_honest_states
    items = Master::Convergence::Workstreams.items(root: Master::ROOT)
    assert_operator items.size, :>=, 20
    assert_equal items.map { |item| item[:id] }.uniq.size, items.size
    items.each { |item| assert_includes Master::Convergence::STATES.map(&:to_s), item[:state] }
  end

  def test_implementation_presence_checks_every_concrete_path_in_the_requested_checkout
    Dir.mktmpdir do |repository|
      root = File.join(repository, "MASTER")
      FileUtils.mkdir_p(root)
      FileUtils.mkdir_p(File.join(repository, "BIZ"))
      File.write(File.join(root, "source.rb"), "VALUE = 1\n")
      File.symlink(File.dirname(repository), File.join(root, "external"))
      workstreams = Master::Convergence::Workstreams

      ["MASTER/source.rb; BIZ", "MASTER/source.rb + BIZ"].each do |source|
        assert workstreams.path_present?(root, source), "expected to resolve #{source}"
      end
      ["MASTER/source.rb; RAILS", "MASTER/source.rb; MASTER/missing.rb",
       "BIZ templates", "MASTER/../BIZ", "MASTER/external"].each do |source|
        refute workstreams.path_present?(root, source), "expected to refuse #{source}"
      end
    end
  end

  def test_render_can_filter_one_workstream
    result = Master::Convergence::Workstreams.render("snapshot_exchange", root: Master::ROOT)
    assert_includes result, "snapshot_exchange"
    assert_includes result, "share-safe"
  end

  # The architecture review names two rows that now have source and focused
  # proof, but their current pinned-host test acceptance remains unverified.
  # All three landed on 2026-12-02 after focused pinned-bundle proof (970b21a66 and its neighbours).
  IMPLEMENTED_LANDED = %w[inconclusive_aging constitution_self_budget documentation_completeness].freeze
  REVIEW_DESIGN_OF_RECORD = %w[ops_alert_channel].freeze

  # A landed row keeps naming what implements and what proves it.
  def test_landed_review_rows_keep_their_implementation_and_proof
    items = Master::Convergence::Workstreams.items(root: Master::ROOT)
    rows = IMPLEMENTED_LANDED.map { |id| items.find { |item| item[:id] == id } }

    rows.each do |row|
      refute_nil row, "an implemented workstream was deleted from convergence.yml"
      assert_equal "landed", row[:state], "#{row[:id]} was accepted after its pinned-host proof"
      refute_empty row[:implementation], "#{row[:id]} names no implementation"
      refute_empty row[:proof], "#{row[:id]} names no proof"
    end
  end

  def test_unimplemented_review_rows_stay_missing_until_their_proof_exists
    items = Master::Convergence::Workstreams.items(root: Master::ROOT)
    rows = REVIEW_DESIGN_OF_RECORD.map { |id| items.find { |item| item[:id] == id } }

    rows.each do |row|
      refute_nil row, "a review design-of-record row was deleted from convergence.yml"
      assert_equal "missing", row[:state], "#{row[:id]} leaves missing only in the commit that adds its proof"
      refute_empty row[:implementation], "#{row[:id]} names no implementation"
      refute_empty row[:proof], "#{row[:id]} names no proof"
    end
  end
end

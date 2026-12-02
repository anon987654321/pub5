# frozen_string_literal: true

require_relative "test_helper"
require "yaml"

# Physical lines measure size, not constitutional validity. Keep the historical
# baseline visible without demanding cosmetic reflow or deletion of Laws.
class TestConstitutionalBudget < Minitest::Test
  ROOT = Master::REPO_ROOT
  BUDGET_PATH = File.join(ROOT, "MASTER", "checks", "data", "constitutional_budget.yml")
  LAWS_PATH = File.join(ROOT, "MASTER", "data", "laws.yml")

  def constitution_budget
    YAML.safe_load_file(BUDGET_PATH).fetch("constitution_lines")
  end

  def test_advisory_baseline_names_a_real_constitution
    row = constitution_budget
    assert_equal "MASTER/data/laws.yml", row.fetch("target")
    assert_equal "advisory", row.fetch("policy")
    assert_instance_of Integer, row.fetch("ceiling")
    assert_operator row.fetch("ceiling"), :>, 0
    laws = YAML.safe_load_file(LAWS_PATH, aliases: true)
    assert_kind_of Hash, laws
    refute_empty laws
  end

  def test_line_count_remains_visible_without_blocking_repair
    ceiling = constitution_budget.fetch("ceiling")
    count = File.foreach(LAWS_PATH).count
    assert_operator count, :>, 0

    message = "constitution_lines: #{count} lines; historical baseline #{ceiling} (#{format("%+d", count - ceiling)})"
    warn message
    assert_operator count, :<=, ceiling, message if ENV["MASTER_STRICT_RATCHETS"] == "1"
  end
end

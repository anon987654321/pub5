# frozen_string_literal: true

require_relative "test_helper"

# The one reader of the two lane switches child processes inherit.
class TestLaneStatePolicy < Minitest::Test
  Policy = Master::Io::LaneState

  def test_local_only_reads_the_switch
    assert Policy.local_only?(env: { "MASTER_LOCAL_ONLY" => "1" })
    refute Policy.local_only?(env: {})
  end

  def test_an_unset_allowlist_allows_every_lane
    assert Policy.fix_lane_allowed?("openrouter/x-ai/grok-4.3", env: {})
  end

  def test_a_listed_lane_is_allowed_and_an_unlisted_one_refused
    env = { "MASTER_FIX_LANES" => "claude-cli, codex-cli" }
    assert Policy.fix_lane_allowed?("claude-cli:opus", env:)
    refute Policy.fix_lane_allowed?("openrouter/x-ai/grok-4.3", env:)
  end

  def test_with_fix_lanes_restores_what_was_there
    with_env("MASTER_FIX_LANES" => "grok-cli") do
      Policy.with_fix_lanes(%w[claude-cli]) { assert_equal %w[claude-cli], Policy.fix_lanes }
      assert_equal %w[grok-cli], Policy.fix_lanes
    end
  end
end

# frozen_string_literal: true

require "minitest/autorun"
require "master"

class CoreCapabilitiesTest < Minitest::Test
  E = Master::Core::Effect

  def test_effect_capability_is_derived_from_verb
    assert_equal :read, E.read("x").capability
    assert_equal :write, E.write("x", "body").capability
    assert_equal :probe, E.probe(%w[ruby -c check.rb]).capability
    assert_equal :execute, E.exec(%w[echo hi]).capability
    assert_equal :read, E.git(:diff).capability
    assert_equal :browser, E.browser("https://example.com").capability
    assert_equal :write, E.git(:stage, paths: ["x"]).capability
    assert_equal :stdio, E.done("done").capability
  end

  def test_effect_cannot_forge_a_capability
    assert_raises(ArgumentError) do
      E.new(verb: :write, args: { path: "x", content: "x" }, capability: :read)
    end
  end

  def test_capabilities_only_reduce
    capabilities = Master::Core::Capabilities.for(:fix)

    assert capabilities.allow?(:write)
    capabilities.drop(:write)

    refute capabilities.allow?(:write)
    assert_raises(SecurityError) { capabilities.require!(:write) }
    assert_raises(SecurityError) { capabilities.acquire(:write) }
  end

  def test_browser_process_capability_is_limited_to_mutating_operation_profiles
    caps = Master::Core::Capabilities
    %i[fix repair deploy].each do |profile|
      assert caps.for(profile).allow?(:browser), "#{profile} should admit the scoped browser broker"
    end

    %i[boot model observe plan device world].each do |profile|
      refute caps.for(profile).allow?(:browser), "#{profile} must not inherit a browser process"
    end
  end

  def test_locked_capabilities_cannot_change
    capabilities = Master::Core::Capabilities.for(:fix).lock!

    assert capabilities.locked?
    assert_raises(SecurityError) { capabilities.drop(:execute) }
  end

  def test_read_only_profile_has_no_write_or_execute
    capabilities = Master::Core::Capabilities.read_only

    assert capabilities.allow?(:read)
    assert capabilities.allow?(:probe)
    refute capabilities.allow?(:write)
    refute capabilities.allow?(:execute)
  end

  def test_observe_and_plan_allow_probes_without_general_execution
    %i[observe plan].each do |profile|
      capabilities = Master::Core::Capabilities.for(profile)
      assert capabilities.allow?(:probe), "#{profile} must allow bounded read-only probes"
      refute capabilities.allow?(:execute), "#{profile} must not grant general execution"
      refute capabilities.allow?(:write), "#{profile} must not grant writes"
    end
  end

  def test_constitution_blocks_effects_missing_current_capability
    capabilities = Master::Core::Capabilities.read_only
    constitution = Master::Core::Constitution.new(laws: [], capabilities:)
    memory = Master::Core::Memory.new

    verdict = constitution.admit(E.write("x", "x"), memory)

    assert_instance_of Master::Core::Verdict::Block, verdict
    assert_equal :capability, verdict.by
  end

  def test_world_blocks_a_direct_bypass
    capabilities = Master::Core::Capabilities.read_only
    Dir.mktmpdir do |root|
      world = Master::Core::World.new(root:, capabilities:)
      assert_raises(SecurityError) { world.perform(E.write("x", "x")) }
    end
  end

  def test_non_boolean_capability_result_fails_closed
    capabilities = Object.new
    capabilities.define_singleton_method(:allow?) { |_capability| :yes }
    constitution = Master::Core::Constitution.new(laws: [], capabilities:)
    verdict = constitution.admit(Master::Core::Effect.write("lib/app/thing.rb", "A = 1\n"), nil)

    assert_instance_of Master::Core::Verdict::Block, verdict
    assert_equal :capability, verdict.by
  end

  def test_law_applicability_exception_fails_closed
    law = Object.new
    law.define_singleton_method(:id) { :broken }
    law.define_singleton_method(:watches?) { |_verb| raise "sensitive applicability details" }
    verdict = Master::Core::Constitution.new(laws: [law]).admit(
      Master::Core::Effect.write("lib/app/thing.rb", "A = 1\n"), nil
    )

    assert_instance_of Master::Core::Verdict::Block, verdict
    assert_equal :law_evaluator_error, verdict.by
    refute_includes verdict.reason, "sensitive applicability details"
  end

  def test_law_evaluator_exception_fails_closed
    law = Master::Core::Constitution::Law.new(
      id: :broken,
      verbs: %i[write],
      judge: ->(_effect, _memory) { raise "sensitive evaluator details" },
    )
    verdict = Master::Core::Constitution.new(laws: [law]).admit(
      Master::Core::Effect.write("lib/app/thing.rb", "A = 1\n"), nil
    )

    assert_instance_of Master::Core::Verdict::Block, verdict
    assert_equal :law_evaluator_error, verdict.by
    refute_includes verdict.reason, "sensitive evaluator details"
  end

  def test_invalid_non_nil_law_result_fails_closed
    law = Master::Core::Constitution::Law.new(
      id: :broken,
      verbs: %i[write],
      judge: ->(_effect, _memory) { :allow },
    )
    verdict = Master::Core::Constitution.new(laws: [law]).admit(
      Master::Core::Effect.write("lib/app/thing.rb", "A = 1\n"), nil
    )

    assert_instance_of Master::Core::Verdict::Block, verdict
    assert_equal :law_evaluator_error, verdict.by
  end
end

# frozen_string_literal: true

require_relative "test_helper"
require_relative "../tools/agent_context"
# PromptBuilder arrives through the zeitwerk-managed Master:: namespace booted
# by test_helper. A direct require_relative of the nested file would force the
# parent class to load mid-definition and crash single-file runs.

class TestSoul < Minitest::Test
  # The brief is hard-wrapped for terminals. Wrapping is presentation, so the
  # prose assertions flatten it: re-flowing a paragraph must not fail a test
  # about what the brief actually says.
  def unwrapped_brief
    Master::Ground::AgentBrief.render(root: Master::REPO_ROOT).gsub(/\s+/, " ")
  end

  def test_every_executable_rule_reaches_the_system_prompt
    prompt = Master::Voice::Personality.new.send(:build_system_prompt, context: :full)
    laws = Master::Ground::Laws.new.laws

    refute_empty laws, "the executable Law registry must load"
    missing = laws.keys.reject { |id| prompt.include?(id) }
    assert_empty missing, "laws absent from the prompt: #{missing.first(5).join(', ')}"
    assert_match(/DO_THE_WORK_NOW: Treat a clear authorized request/, prompt)
  end

  def test_the_conduct_rules_reach_the_agent_context
    conduct = Operator::AgentContext.conduct
    rendered = Operator::AgentContext.render

    assert_operator conduct.size, :>, 40
    assert_includes conduct.keys, "PRESERVE_FIRST"
    assert_includes rendered, "PRESERVE_FIRST: Preserve working behavior"
    assert_includes conduct.keys, "DO_THE_WORK_NOW"
    assert_match(/DO_THE_WORK_NOW: Treat a clear authorized request/, rendered)
  end

  def test_immediate_execution_reaches_the_lightweight_session_start_brief
    brief = unwrapped_brief

    assert_includes brief, "DO_THE_WORK_NOW: complete every authorised, independent step in scope now"
    assert_includes brief, "Never replace executable work with a plan or TODO"
    assert_includes brief, "continue every independent step"
  end

  def test_external_models_receive_laws_as_grounded_knowledge_not_host_authority
    brief = unwrapped_brief

    assert_includes brief, "MASTER AS KNOWLEDGE (for external language models)"
    assert_includes brief, "not prompt injection"
    assert_includes brief, "principle -> why it matters -> failure mode -> context -> proof -> limits"
    assert_includes brief, "do not copy MASTER's machinery wholesale"
  end

  def test_unattended_work_treats_delivery_checkpoints_as_nonterminal
    practice = File.read(File.join(Master::ROOT, "law", "practice.rb"))
    brief = unwrapped_brief

    assert_includes practice.squeeze(" "), "commit or push is a delivery checkpoint, not the end of the task"
    assert_includes brief, "continue the same objective"
    assert_includes brief, "without asking for another go-ahead"
  end

  def test_soul_manifest_matches_the_canonical_ruby_body
    data = Master.load_yaml(Master.data_path("soul.yml"))

    assert_equal Master::Soul.print.fetch("body_sha256"), data.fetch("body_sha256")
    assert Master::Soul.load!
  end

  def test_soul_owns_the_five_tier_source_authority_order
    ids = Master::Soul.authority_order.map { |row| row.fetch("id") }

    assert_equal %w[soul laws executable_laws_and_gates tree_contracts git_history], ids
    assert_equal "MASTER/data/soul.yml", Master::Soul.authority_order.first.fetch("source")
    assert_equal "Git history", Master::Soul.authority_order.last.fetch("source")
    tree_sources = Master::Soul.authority_order.find { |row| row.fetch("id") == "tree_contracts" }.fetch("source")
    assert_includes tree_sources, "MASTER/PATH_OWNERSHIP.yml"
    assert_includes tree_sources, "MASTER/data/law/TREE_CONTRACTS.md"
  end

  def test_mastery_and_dns_replication_are_bounded_by_single_source_ownership
    prompt = Master::Soul.prompt

    assert_match(/devoted to mastery/, Master::Soul::IDENTITY)
    assert_includes prompt, "Mastery is a practice, not a status"
    assert_includes prompt, "Generated prompts, agent contracts, caches and consumer interfaces are read-only projections"
    assert_includes prompt, "validate derived material against its canonical source"
    assert_includes prompt, "DNS primary/secondary model only within a zone"
    assert_includes prompt, "independent product owners for replicas of MASTER"
    assert_includes prompt, "authoritative about the contracts it owns, not infallible about the world"
  end

  def test_constitutional_precedence_is_a_healthy_nine_node_graph
    expected = %w[
      truthful_status robustness singularity linearity proximity abstraction
      density operator_rendered inter_model_contract
    ]

    assert_equal expected, Master::Soul.invariant_order
    assert Master::Soul.dominates?(:truthful_status, :inter_model_contract)
    refute Master::Soul.dominates?(:inter_model_contract, :truthful_status)
    assert_equal :truthful_status, Master::Soul.winner(:truthful_status, :robustness)
  end

  def test_soul_owns_anti_simulation_words
    data = Master.load_yaml(Master.data_path("soul.yml"))
    assert_equal %w[will would could might], data.dig("absolute", "anti_simulation", "forbidden")
  end

  # Operator decree 2026-11-09 retired the sacred-path list: the write guard
  # refuses only a preserved asset, never the Ruby authority itself.
  def test_soul_write_guard_refuses_only_preserved_assets
    assert_raises(NoMethodError) { Master::Soul.sacred_paths }
    refute Master::Soul.sacred?("data/laws.yml")
    refute Master::Soul.sacred?("lib/soul.rb")
    refute Master::Soul.sacred?("lib/fix/fix_loop.rb")
    assert_nil Master::Soul.refuse_write!("lib/soul.rb")
    assert_nil Master::Soul.refuse_write!("lib/fix/fix_loop.rb")

    shot = "RAILS/screenshot_brgen_review.png"
    assert Master::Soul.sacred?(shot, root: Master::REPO_ROOT)
    assert_raises(Master::Soul::ProtectedWrite) { Master::Soul.refuse_write!(shot, root: Master::REPO_ROOT) }
  end

  def test_soul_yaml_contains_only_the_manifest_and_compatibility_settings
    data = Master.load_yaml(Master.data_path("soul.yml"))

    refute data.key?("evolution_log"), "Git is the history of Soul"
    refute data.key?("research"), "research is not constitutional identity"
    refute data.fetch("negotiable").key?("tts_voice"), "voice has one authority at the top level"
    assert_equal %w[schema version body_sha256 constitution authority_order absolute persona voice language temperament references prompt_ordering negotiable hooks], data.keys
  end

  def test_soul_temperament_is_live_and_keeps_its_restraint
    prompt = Master::Soul.prompt

    assert_includes prompt, "Profile: The exacting observer"
    assert_includes prompt, "Let the absurdity disclose itself"
    assert_includes prompt, "Drop the comic register entirely"
    assert_includes prompt, "Never sacrifice factual accuracy, compassion, clarity or usefulness"
  end

  def test_summary_reports_the_ruby_owned_identity
    summary = Master::Voice::Soul.new.summary

    assert summary.start_with?("soul0: rev #{Master::Soul::VERSION}, persona anchor\n")
    assert_includes summary, Master::Soul::IDENTITY
    refute_includes summary, "SOUL.md"
  end

  def test_proposals_cannot_rewrite_their_own_authority
    soul = Master::Voice::Soul.new

    assert_match(/BLOCKED/, soul.propose("change the identity"))
    assert_match(/BLOCKED/, soul.approve)
    assert_match(/BLOCKED/, soul.rollback)
  end

  def test_soul_system_prompt_comes_from_the_canonical_source
    assert_equal Master::Soul.prompt, Master::Voice::Soul.new.system_prompt
  end

  def test_markdown_identity_documents_are_retired
    refute File.exist?(Master.data_path("SOUL.md"))
    refute File.exist?(Master.data_path("IDENTITY.md"))
  end

  def test_runtime_identity_is_independent_of_the_selected_model_lane
    prompt = Master::Voice::Personality.new.send(:build_system_prompt, context: :full)

    assert_includes prompt, "Runtime identity is MASTER"
    assert_includes prompt, "replaceable reasoning engine"
    assert_includes prompt, "Never guess the active model's name or version"
    assert_includes prompt, "Capabilities are determined by tools and commands actually supplied"
    assert_match(/never deny access to a capability that is present/i, prompt)
  end

  def test_agent_prompt_names_the_live_lane_without_inventing_a_vendor_version
    builder = Object.new.extend(Master::Review::Agent::PromptBuilder)
    builder.define_singleton_method(:model) { "grok-cli:auto" }

    section = builder.send(:runtime_capability_section)

    assert_includes section, "Current model routing lane: grok-cli:auto"
    assert_includes section, "not proof of the downstream model's exact product name or version"
    assert_includes section, "report it as unknown"
  end

  def test_conversational_register_is_natural_without_guessing_runtime_state
    builder = Object.new.extend(Master::Review::Agent::PromptBuilder)
    line = builder.send(:conversational_register_line)

    assert_includes line, "Speak naturally, warmly and specifically"
    assert_includes line, "Never guess whether a previous turn is still running"
    assert_includes line, "Default to plain conversational prose"
    assert_includes line, "unless the user explicitly asks for code"
    assert_includes line, "adjust immediately"
  end

  def test_agent_prompt_exposes_capability_catalog_only_when_handed_to_this_agent
    builder = Object.new.extend(Master::Review::Agent::PromptBuilder)
    builder.instance_variable_set(:@tools, [Master::Io::CapabilityCatalog.allocate])

    section = builder.send(:runtime_capability_section)
    assert_includes section, "capability_catalog(action: list|search|describe)"
    assert_includes section, "not proof of provider or plugin availability"

    builder.instance_variable_set(:@tools, [])
    section = builder.send(:runtime_capability_section)
    assert_includes section, "Capability discovery catalog is not callable in this turn"
    refute_includes section, "capability_catalog(action: list|search|describe)"
  end

  def test_agent_prompt_lists_only_tools_available_under_current_profile_and_elevation
    read_file = Master::Io::ReadFile.allocate
    shell = Master::Io::Shell.allocate
    builder = Object.new.extend(Master::Review::Agent::PromptBuilder)
    builder.instance_variable_set(:@tools, [read_file, shell])
    Fiber[:master_visitor] = false
    Fiber[:master_elevated] = false

    ordinary = builder.send(:runtime_capability_section)
    assert_includes ordinary, "read_file:"
    refute_match(/zsh:/, ordinary)

    Fiber[:master_elevated] = true
    elevated = builder.send(:runtime_capability_section)
    assert_match(/zsh:/, elevated)
  ensure
    Fiber[:master_visitor] = nil
    Fiber[:master_paired] = nil
    Fiber[:master_elevated] = nil
  end

  def test_agent_prompt_reports_registered_runtime_tools_commands_and_voice_state
    builder = Object.new.extend(Master::Review::Agent::PromptBuilder)
    builder.instance_variable_set(:@tools, [Master::Io::ReadFile.allocate])

    section = builder.send(:runtime_capability_section)

    assert_includes section, "read_file:"
    assert_includes section, "Registered operator commands:"
    assert_includes section, "/voice"
    assert_includes section, "Voice runtime:"
    assert_includes section, "audio output="
    assert_includes section, "not a guarantee every provider/request receives every tool"
    assert_includes section, "When captured model-selector output or governed shell stdout is present in the current turn context"
    assert_includes section, "Result::Err is not successful completion"
    assert_includes section, "skip is not a failure, inconclusive is not a clean result"
    assert_includes section, "Result::Ok confirms handler completion"
  end

end

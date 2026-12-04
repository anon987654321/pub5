# frozen_string_literal: true

require_relative "../test_helper"

class TestPersonalityPromptBuilder < Minitest::Test
  # OpenClaw-inspired core-vs-contextual split (item #9): every persona
  # (lawyer, medic, trader, architect...) previously got the same
  # unconditional Ruby/CSS/HTML/design-rules block stapled onto its prompt
  # regardless of domain. context: :core strips that contextual block;
  # context: :full (the default, used by every current call site) must stay
  # byte-for-byte identical to pre-split behavior.
  def test_full_context_matches_default_and_includes_style_rules
    persona = Master::Voice::Personality.new(:anchor)
    default_prompt = persona.system_prompt
    full_prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :full)

    assert_equal default_prompt, full_prompt
    assert_includes full_prompt, "master_style"
  end

  def test_lyrical_constraints_reach_full_prompt_as_conditional_guidance
    prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :full)

    assert_includes prompt, "<master_lyrical_style>"
    assert_includes prompt, "Only when explicitly requested"
    assert_includes prompt, "Prefer internal rhyme"
    assert_includes prompt, "Do not impose rhyme or poetic language on ordinary answers."
  end

  def test_core_context_omits_lyrical_style
    prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :core)

    refute_includes prompt, "<master_lyrical_style>"
  end

  def test_core_context_omits_code_and_design_style
    persona = Master::Voice::Personality.new(:lawyer)
    core_prompt = persona.system_prompt(context: :core)

    refute_includes core_prompt, "<master_style>"
  end

  # voice.yml's strunk block carries apply_to, never_apply_to and safeguards.
  # All three had no reader, so the prompt banned preambles and hedges without
  # ever saying what they were banned from -- and an unscoped ban on "will",
  # "could" and "might" is a ban on the words an algorithm's own comment needs.
  def test_strunk_scope_reaches_the_constitution
    prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :core)

    assert_includes prompt, "style_applies_to: prose, comments, documentation, strings"
    assert_includes prompt, "style_never_touches: code_logic, algorithms, data_structures"
    assert_includes prompt, "style_safeguards: never_delete_variable_names"
  end

  # A role prompt sets its own output contract, so the law context carries
  # soul's absolute and kernel tiers and nothing that would contradict the role.
  def test_law_context_is_the_constitution_alone
    prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :law)

    assert_includes prompt, "<master_constitution tier=\"absolute\">"
    assert_includes prompt, "<master_constitution tier=\"kernel\">"
    assert_includes prompt, "anti_simulation:"
    refute_includes prompt, "master_output_format"
    refute_includes prompt, "master_identity"
    refute_includes prompt, "<master_style>"
  end

  def test_core_context_keeps_constitution_and_output_contract
    persona = Master::Voice::Personality.new(:medic)
    core_prompt = persona.system_prompt(context: :core)

    assert_includes core_prompt, "master_constitution"
    assert_includes core_prompt, "master_output_format"
  end

  # laws.yml style.typography puts the scale at typography.scale.ratio; this
  # line read typography["ratio"], one level too shallow, so the hardcoded 1.25
  # fallback was the only value the prompt ever carried and editing the section
  # did nothing. `measure` and `leading` were literals beside it for the same reason.
  class Typographer
    include Master::Voice::PersonalityPromptBuilder
    public :typography_style_line
  end

  def test_typography_line_reads_style_yml_rather_than_its_own_fallbacks
    line = Typographer.new.typography_style_line(
      "style" => "brutalist",
      "families_sans" => "Inter",
      "scale_base" => "18px",
      "scale_ratio" => 1.618,
      "leading" => 1.35,
      "measure" => "72ch",
    )

    assert_includes line, "brutalist style"
    assert_includes line, "Inter"
    assert_includes line, "scale 18px x 1.618"
    assert_includes line, "leading 1.35"
    assert_includes line, "measure 72ch"
  end

  def test_typography_line_still_degrades_without_a_scale
    line = Typographer.new.typography_style_line("families_sans" => "Inter")

    assert_includes line, "swiss style"
    assert_includes line, "x 1.25"
  end

  def test_zsh_reference_tables_reach_the_prompt
    prompt = Master::Voice::Personality.new(:anchor).system_prompt(context: :full)

    assert_includes prompt, "MASTER interactive-zsh restrictions:"
    assert_includes prompt, "never transfer this substitution list to ksh/sh scripts"
    assert_includes prompt, "target-host administration commands"
    assert_includes prompt, "Bash, Perl and Python remain prohibited in agent shell calls and committed scripts."
    assert_includes prompt, "Zsh replacements:"
    assert_includes prompt, "SSH reading:"
    assert_includes prompt, "Zsh native patterns:"
  end

  def test_core_and_full_are_cached_independently
    persona = Master::Voice::Personality.new(:trader)
    core = persona.system_prompt(context: :core)
    full = persona.system_prompt(context: :full)

    refute_equal core, full
    assert_same core, persona.system_prompt(context: :core)
    assert_same full, persona.system_prompt(context: :full)
  end

  # A conversation carries the writing Laws, the structural ones read as prose, and none of
  # the code, CSS or commerce corpus that buried them.
  def test_a_chat_prompt_carries_the_writing_laws_and_not_the_code_corpus
    prompt = Master::Voice::Personality.new.system_prompt(context: :chat)

    %w[STRUNK_WHITE BE_CONCISE PROSE_ACTIVE_VOICE DRY KISS SINGULARITY].each { |id| assert_includes prompt, "#{id}:" }
    assert_includes prompt, "a paragraph is a file"
    assert_includes prompt, "Make every sentence earn its place"
    assert_includes prompt, "Lead with the answer"
    assert_includes prompt, "never remove conditions, uncertainty"
    refute_includes prompt, "CLAMP_TYPOGRAPHY:"
    # The budget grew from 16,000 with two deliberate arrivals, not with the
    # corpus this test refuses: soul's live performance profile (the
    # temperament block, ~2.7 KB) and the writing/structure laws the style
    # section renders from law source. The code, CSS and commerce corpus is
    # 44 KB and stays out. 25,000 since 2026-12-04: the operator's 11-23
    # rewrites lengthened the kernel statements by about 5.5 KB (PRESERVE_FIRST
    # 114 to 966 bytes) after each Law was made to appear in the prompt once.
    assert_operator prompt.bytesize, :<, 25_000
  end

  def test_chat_contract_uses_plain_multilingual_strunk_style_without_transcript_scaffolding
    prompt = Master::Voice::Personality.new.system_prompt(context: :chat)

    assert_includes prompt, "match the language of the operator's latest message"
    assert_includes prompt, "standard Bahasa Melayu"
    assert_includes prompt, "Omit needless words"
    assert_includes prompt, "Give the answer itself"
    assert_includes prompt, "Never expose transcripts, role labels"
    assert_includes prompt, "Never present a script that merely prints prose"
    assert_includes prompt, "shortest complete answer"
    assert_includes prompt, "do not show both the full original message or report and its summary"
    assert_includes prompt, "raw provider replies"
    assert_includes prompt, "Git diffs verbatim"
    assert_includes prompt, "material warnings, failures, uncertainty"
    assert_includes prompt, "Routine success: one concise line"
    refute_includes prompt, "No summary, no restatement."
  end

  def test_the_identity_answers_in_the_language_it_is_addressed_in
    prompt = Master::Voice::Personality.new.system_prompt(context: :chat)

    assert_match(/language it is addressed in, and in English/, prompt)
  end
end

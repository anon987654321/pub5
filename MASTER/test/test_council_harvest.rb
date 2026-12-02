# frozen_string_literal: true

require "tmpdir"
require_relative "test_helper"
require_relative "support_council_answer"
require "master"

# The directive this pins (operator, 2026-08-18): a critique is harvested
# automatically into a durable artifact, and the deliberation makes multiple
# proposals per issue, adversarially challenged, before the cherry-pick.
# Four tree-wide critiques ran that day and the one complete deliberation
# survived only as scratchpad scrollback.
class TestCouncilHarvest < Minitest::Test
  FEEDBACK = [
    { persona: "Skeptic", feedback: "apps.yml notes have grown into changelog prose\nmore detail" },
    { persona: "Judge", feedback: "strip dated clauses; git owns history" },
  ].freeze

  def test_harvest_writes_a_durable_artifact_with_all_four_layers
    Dir.mktmpdir do |root|
      path = Master::Review::Council::Harvest.write(
        mode: :general,
        files: ["RAILS/apps.yml"],
        feedback: FEEDBACK,
        ideas: { ideas: ["move notes to git", "add a notes linter"],
                 critiques: ["VERDICT: reject - a linter adds a reader nothing needs"],
                 final: "move notes to git" },
        cherry: ["move notes to git"],
        root:,
      )

      assert File.file?(path), "no harvest written"
      body = File.read(path)
      assert_includes body, "Skeptic"
      assert_includes body, "move notes to git"
      assert_includes body, "adversarial challenges"
      assert_includes body, "cherry-picked"
      latest = File.join(root, ".master", "critiques", "general_latest.md")
      assert File.file?(latest), "no _latest pointer"
      assert_equal body, File.read(latest)
    end
  end

  def test_critique_shares_candidates_before_the_judge_selects_one
    value, prompts = run_critique

    assert_equal :observed, value[:status], value[:reason]
    assert_equal 10, value.dig(:diversity, :distinct)
    assert_operator value.dig(:diversity, :comparison_rounds), :>=, 2
    assert_equal 10, value.dig(:ideas, :ideas).size
    assert_equal 1, value[:cherry_picks].size
    assert_includes value[:cherry_picks].first, "Reuse the registry"
    assert prompts.any? { |prompt| prompt.include?("Prior round") && prompt.include?("candidate 10:") }
    assert prompts.any? { |prompt| prompt.include?("Arbitrate only") && prompt.include?("candidate 10:") }
  end

  def test_incomplete_or_unauthorized_selections_never_become_repairs
    result, prompts = run_critique(count: 1, expect_error: true)
    assert result.err?
    assert_match(/candidate exploration incomplete \(1\/10\)/, result.message)
    refute prompts.any? { |prompt| prompt.include?(%q{"role": "judge"}) }

    [["REJECT", :first], ["KEEP", :invent]].each do |verdict, selection|
      value, = run_critique(verdict:, selection:)

      assert_equal :inconclusive, value[:status]
      assert_empty value[:cherry_picks]
      assert_match(/rejected or unreviewed/, value[:reason])
    end
  end

  def test_judge_cannot_keep_a_candidate_rejected_by_the_specialists
    value, prompts = run_critique(peer_verdict: "REJECT")

    assert_equal :inconclusive, value[:status]
    assert_empty value[:cherry_picks]
    assert_match(/without two supporting specialists: 1/, value[:reason])
    assert prompts.any? { |prompt| prompt.include?("Last complete comparison") && prompt.include?("REJECT") }
  end

  def test_judge_must_report_every_kept_repair
    value, = run_critique(selection: :omit)

    assert_equal :inconclusive, value[:status]
    assert_empty value[:cherry_picks]
    assert_match(/did not report each kept repair exactly once/, value[:reason])

    value, = run_critique(verdict: "REJECT", selection: :omit)

    assert_equal :observed, value[:status], value[:reason]
    assert_empty value[:cherry_picks]
  end

  def test_judge_cannot_hide_a_malformed_verdict_among_valid_rows
    value, = run_critique(selection: :invalid_verdict)

    assert_equal :inconclusive, value[:status]
    assert_empty value[:cherry_picks]
    assert_match(/did not assess each candidate exactly once/, value[:reason])
  end

  # The prompt was reworded from "Attack each idea ... VERDICT: keep/reject"
  # to an exact-coverage demand. The invariant is unchanged: every supplied
  # candidate gets its own verdict, and both directions are named, because a
  # critique that silently drops a candidate hides a real defect.
  def test_adversarial_challenge_demands_a_verdict_per_idea
    source = File.read(File.join(Master::ROOT, "lib", "review", "council", "ideation.rb"))
    challenge = source[/def critique\(ideas\).*?end\n/m]

    refute_nil challenge, "the adversarial challenge must exist"
    assert_includes challenge, "Attack every candidate separately"
    assert_includes challenge, "exactly one finding for each supplied candidate"
    assert_includes challenge, "Do not omit or invent candidates"
    assert_includes challenge, "KEEP"
    assert_includes challenge, "REJECT:"
  end

  def test_candidate_count_alone_cannot_authorize_arbitration
    result, prompts = run_critique(compare: false, expect_error: true)
    assert result.err?
    assert_match(/candidate comparison incomplete/, result.message)
    refute prompts.any? { |prompt| prompt.include?(%q{"role": "judge"}) }
  end

  private

  def run_critique(count: 10, verdict: "KEEP", selection: :first, compare: true, peer_verdict: "KEEP", expect_error: false)
    findings = example_repairs(count)
    prompts = Queue.new
    agent = local_critique_agent(prompts) do |prompt|
      critique_answer(prompt, findings, scenario: { verdict:, selection:, compare:, peer_verdict: })
    end
    critique = Master::Review::Council::Critique
    result = Master::Fix::UserSimulation.stub(:candidate_count, 10) do
      source = File.join(Master::ROOT, "lib", "review", "council", "harvest.rb")
      critique.new(mode: :general, agent:, files: [source], harvest: false).run
    end
    received = Array.new(prompts.size) { prompts.pop }
    return [result, received] if expect_error

    assert result.ok?, (result.message if result.err?)
    [result.value!, received]
  end

  def example_repairs(count)
    repairs = ["Reuse the registry", "Freeze the inputs", "Delete the wrapper", "Link two receipts",
               "Partition the batch", "Defer checkout inspection", "Merge the duplicate prompts",
               "Validate at dispatch", "Reuse the stored snapshot", "Limit candidate authors"]
    repairs.first(count).map do |repair|
      { "location" => "MASTER/test/test_council_harvest.rb:1", "evidence" => "The supplied source.",
        "severity" => "warning", "claim" => "The review loses candidate evidence.", "proposed_repair" => repair }
    end
  end

  def local_critique_agent(prompts, &reply)
    agent = Object.new
    router = Struct.new(:local_models, :local_server_models).new([], ["local:gemma3:4b"])
    agent.define_singleton_method(:model_router) { router }
    agent.define_singleton_method(:ask) { |*| raise "source critique must use the local dispatcher" }
    agent.define_singleton_method(:ask_once) do |prompt, model:, local_only:, **|
      raise "source escaped the local lane" unless local_only && model == "local:gemma3:4b"

      prompts << prompt
      reply.call(prompt)
    end
    agent
  end

  def critique_answer(prompt, findings, scenario:)
    verdict, selection, compare, peer_verdict = scenario.values_at(:verdict, :selection, :compare, :peer_verdict)
    answer = JSON.parse(CouncilAnswer.json)
    answer["position"] = "mixed" if prompt.match?(/"prior_findings"\s*:\s*\[/)
    if prompt.include?(%q{"role": "judge"})
      judge_answer(answer, findings, verdict:, selection:)
    else
      answer["findings"] = findings
      if compare && prompt.include?("The candidate set is closed")
        answer["position_evidence"] = candidate_evidence(findings) do
          "#{peer_verdict}: inspect the source boundary; reject if the contract changes"
        end
      end
    end
    JSON.generate(answer)
  end

  def judge_answer(answer, findings, verdict:, selection:)
    answer["findings"] = judge_findings(findings.first, selection) unless selection == :omit
    answer["position_evidence"] = candidate_evidence(findings) do |index|
      "#{index.zero? ? verdict : 'REJECT'}: cite the stated trade-off"
    end
    if selection == :invalid_verdict
      answer["position_evidence"] << { "location" => "candidate 1", "evidence" => "MAYBE: uncertain" }
    end
  end

  def judge_findings(first, selection)
    return [first.merge("proposed_repair" => "Invent a new repair")] if selection == :invent

    [first]
  end

  def candidate_evidence(findings)
    findings.each_index.map do |index|
      { "location" => "candidate #{index + 1}", "evidence" => yield(index) }
    end
  end
end

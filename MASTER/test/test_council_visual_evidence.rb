# frozen_string_literal: true

require_relative "test_helper"

class CouncilVisualEvidenceTest < Minitest::Test
  def test_judge_receives_the_review_brief
    agent = Object.new
    agent.define_singleton_method(:ask) { |*| raise "unexpected model call" }
    delib = Master::Review::Council::Deliberation.new(personas: [], agent:)
    source = "€" * 20_000 + "\nfinal source line\n"
    prompt = delib.send(:build_judge_prompt, feedback: [], code: source, context: "Keep the canonical renderer and terminal.")

    assert_includes prompt, "Keep the canonical renderer and terminal."
    assert_includes prompt, source
    persona = Struct.new(:name, :role, :bias, :prompt).new("Architect", "Reviewer", "structure", "review")
    critic = delib.send(:build_prompt, persona:, code: source, context: nil)
    assert_includes critic, source
  end

  def test_judge_receives_the_rendered_image
    agent = Object.new
    seen = nil
    agent.define_singleton_method(:ask) do |_prompt, image: nil, **|
      seen = image
      "judge"
    end

    delib = Master::Review::Council::Deliberation.new(
      personas: [],
      agent:,
      judge_enabled: true,
    )
    delib.define_singleton_method(:build_judge_prompt) { |**| "judge this" }

    delib.send(
      :judge,
      feedback: [],
      code: "x = 1",
      context: nil,
      image: { path: "/tmp/ui.png", mime: "image/png" },
    )

    assert_equal "/tmp/ui.png", seen[:path]
  end
end

# frozen_string_literal: true

require_relative "test_helper"
require_relative "support_council_answer"

class TestCouncilDeliberation < Minitest::Test
  Check = Master::Io::QuotaCheck
  CREDITS = "Insufficient credits. Add more using https://openrouter.ai"

  Persona = Struct.new(:name, :role, :bias, :prompt, :veto_role, :emphasizes, keyword_init: true) do
    def veto? = !!veto_role
  end

  # The check is process-wide by design — one account, one fact — so a test
  # that trips it hands the next test a closed council unless it puts it back.
  def setup = Check.reset!
  def teardown = Check.reset!

  # Counts calls, so "did not spend the call" is a measurement and not a
  # reading of the log.
  class BrokeAgent
    attr_reader :calls

    def initialize(fail_times: Float::INFINITY)
      @calls = 0
      @fail_times = fail_times
    end

    def ask(_prompt, **)
      @calls += 1
      raise(StandardError, CREDITS) if @calls <= @fail_times

      CouncilAnswer.json
    end
  end

  class StubAgent
    def initialize(mapping = {})
      @mapping = mapping
    end

    def ask(prompt, **)
      @mapping.each do |needle, response|
        return response if prompt.include?(needle)
      end
      CouncilAnswer.json
    end
  end

  # Stubbed, not inherited: review refuses without a provider key, and keys
  # reach ENV through EnvLoader at boot — which neither tests nor bare
  # requires run. This test failed on any shell without exported keys and
  # passed on any with them, which is an environment reading, not a test.
  def test_convergent_review_refuses_arbitration_without_two_peer_rounds
    deliberation = Master::Review::Council::Deliberation.allocate
    deliberation.instance_variable_set(:@judge_enabled, true)
    feedback = %w[Architect Security].map do |name|
      { persona: name, position: "independent", structured_findings: [{ "claim" => "observed" }] }
    end
    deliberation.stub(:review, Master::Result.ok(feedback)) do
      deliberation.stub(:append_judge_synthesis, ->(**) { flunk "premature arbitration" }) do
        result = deliberation.review_convergent("code", max_rounds: 1)
        assert result.err?
        assert_equal :inconclusive, result.category
        assert_match(/peer deliberation incomplete/, result.message)
      end
    end
  end

  def test_underfilled_candidate_set_stops_before_impossible_comparison
    deliberation = Master::Review::Council::Deliberation.allocate
    deliberation.instance_variable_set(:@candidate_limit, 10)
    deliberation.instance_variable_set(:@judge_enabled, true)
    calls = 0
    feedback = [{ persona: "Architect", structured_findings: [
      { "location" => "MASTER/lib/a.rb:1", "claim" => "duplicate authority", "proposed_repair" => "reuse the owner" }
    ] }]
    review = ->(*, **) { calls += 1; Master::Result.ok(feedback) }
    deliberation.stub(:review, review) do
      deliberation.stub(:append_judge_synthesis, ->(**) { flunk "premature arbitration" }) do
        result = deliberation.review_convergent("code", max_rounds: 3)
        assert result.err?
        assert_equal :inconclusive, result.category
        assert_match(/candidate exploration incomplete/, result.message)
        assert_equal 1, calls
      end
    end
  end

  def test_empty_candidate_exploration_cannot_converge_or_arbitrate
    deliberation = Master::Review::Council::Deliberation.allocate
    deliberation.instance_variable_set(:@candidate_limit, 10)
    deliberation.instance_variable_set(:@judge_enabled, true)
    feedback = %w[Architect Designer].map do |name|
      { persona: name, position: "mixed", position_reason: "reviewed",
        position_evidence: [{ "location" => "code", "evidence" => "observed" }],
        structured_findings: [] }
    end
    calls = 0
    review = ->(*, **) { calls += 1; Master::Result.ok(feedback) }

    deliberation.stub(:review, review) do
      deliberation.stub(:collect_candidates, []) do
        deliberation.stub(:peer_exchange?, true) do
          deliberation.stub(:converged?, true) do
            deliberation.stub(:append_judge_synthesis, ->(**) { flunk "arbitration without candidates" }) do
              result = deliberation.review_convergent("code", max_rounds: 5)
              assert result.err?
              assert_equal :inconclusive, result.category
              assert_match(/candidate exploration incomplete \(0\/10\)/, result.message)
              assert_equal 3, calls
            end
          end
        end
      end
    end
  end

  def test_candidate_deduplication_preserves_conflicting_mechanisms
    cherry = Master::Review::Council::Critique::CherryPick
    pairs = [
      ["Allow access to the existing private cache on each read", "Deny access to the existing private cache on each read"],
      ["Set the existing retry deadline to 30 seconds for every request", "Set the existing retry deadline to 60 seconds for every request"],
      ["Keep the existing guard active if count >= limit", "Keep the existing guard active if count <= limit"],
      ["Move validation before mutation in the existing write path", "Move mutation before validation in the existing write path"],
      ["Use the existing cache when the record is ready", "Use the existing cache when the record is not ready"],
      ["Reuse the existing registry with `Store` as the source", "Reuse the existing registry with `store` as the source"]
    ]
    pairs.each do |first, second|
      refute cherry.near_duplicate?(first, second), "#{first.inspect} versus #{second.inspect}"
      assert_equal [first, second], cherry.materially_distinct([first, second, first])
    end
    assert cherry.near_duplicate?("reuse the existing registry to resolve the current route", "reuse the existing registry to resolve the current route again")

    findings = %w[MASTER/lib/Foo.rb MASTER/lib/foo.rb].map do |location|
      { "location" => location, "claim" => "duplicate logic", "proposed_repair" => "reuse the registry" }
    end
    assert_equal findings, cherry.distinct_findings(findings)
  end

  def test_conflicting_candidate_votes_do_not_count_as_comparison_coverage
    deliberation = Master::Review::Council::Deliberation.allocate
    vote = ->(verdict) { { "location" => "candidate 1", "evidence" => verdict } }
    feedback = [
      { persona: "Architect", position_evidence: [vote.call("KEEP: useful"), vote.call("REJECT: unsafe")] },
      { persona: "Designer", position_evidence: [vote.call("KEEP: simpler"), vote.call("KEEP: clearer")] },
      { persona: "Judge", position_evidence: [vote.call("KEEP: approved")] }
    ]

    votes = deliberation.send(:candidate_comparison_votes, [Object.new], feedback)
    assert_equal({ 1 => { "Designer" => "KEEP" } }, votes)
    assert_equal({ 1 => ["Designer"] }, votes.transform_values(&:keys))
  end

  def test_peer_exchange_requires_two_distinct_cross_reviewer_references
    deliberation = Master::Review::Council::Deliberation.allocate
    prior = %w[Architect Security].map do |name|
      { persona: name, structured_findings: [{ "location" => "file.rb:1", "claim" => "observed" }] }
    end
    answer = ->(name, location, evidence = "specific counterexample") do
      { persona: name, position: "mixed", position_reason: "counterexample",
        position_evidence: [{ "location" => location, "evidence" => evidence }] }
    end
    a = answer.call("Architect", "peer 2")
    b = answer.call("Security", "peer 1")

    assert deliberation.send(:peer_exchange?, prior, [a, b])
    refute deliberation.send(:peer_exchange?, prior, [a, a])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "file.rb:1"), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "peer 1"), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "peer 3"), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "peer 0"), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "peer 2", " "), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Judge", "peer 2"), b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Other", "peer 2"), b])
    refute deliberation.send(:peer_exchange?, [], [a, b])
    refute deliberation.send(:peer_exchange?, prior, [answer.call("Architect", "candidate 2"), b])
    refute deliberation.send(:peer_exchange?, prior, [a, b.merge(position: "independent")])

    summary = deliberation.send(:feedback_summary, prior, nil)
    assert_includes summary, "peer 1: Architect"
    assert_includes summary, "peer 2: Security"
    assert_includes summary, "candidate N vote rows"
  end

  def test_explicit_veto_does_not_require_a_full_panel
    personas = [
      Persona.new(name: "Security", role: "Attacker", bias: "paranoid", prompt: "be strict", veto_role: true),
      Persona.new(name: "Reviewer A", role: "Reviewer", bias: "review", prompt: "review"),
      Persona.new(name: "Reviewer B", role: "Reviewer", bias: "review", prompt: "review"),
    ]
    agent = StubAgent.new("You are Security" => CouncilAnswer.json(severity: "critical", claim: "unsafe eval path"))
    deliberation = Master::Review::Council::Deliberation.new(personas:, agent:, judge_enabled: false)
    feedback = [{ persona: "Security", veto_role: true, structured_findings: [{ "severity" => "critical" }], feedback: "unsafe eval path" }]
    assert_match(/council: veto/, deliberation.send(:enforce_veto, feedback).message)
  end

  def test_veto_blocks_review
    personas = [
      Persona.new(name: "Security", role: "Attacker", bias: "paranoid", prompt: "be strict", veto_role: true),
    ]
    agent = StubAgent.new("You are Security" => CouncilAnswer.json(severity: "critical", claim: "unsafe eval path"))

    result = Master.stub(:any_api_key_present?, true) do
      Master::Review::Council::Deliberation.new(personas:, agent:, judge_enabled: false)
                                           .review("eval(params[:x])")
    end

    assert result.err?
    assert_equal :validation, result.category
    assert_match(/veto/i, result.message)
  end

  # The local-capacity posture: a dev Mac cannot hear 26 personas inside the
  # measured budget, so local runs take one round of a capped panel with veto
  # roles surviving the cut first. vm23 retains the full panel.
  def test_local_posture_caps_the_panel_and_rounds
    old = ENV["MASTER_COUNCIL_LOCAL"]
    ENV["MASTER_COUNCIL_LOCAL"] = "1"
    assert Master::Review::Council::Deliberation.local_posture?
    cap = Master::Review::Council::Deliberation.local_panel_size
    assert_operator cap, :>=, 3, "a panel below quorum cannot deliberate"

    critic = Master::Review::Council::Critique.new(mode: :general, agent: nil, files: [])
    panel = Array.new(26) do |i|
      Persona.new(name: i < 2 ? "Veto#{i}" : "P#{i}", role: "r", bias: "b", prompt: "p", veto_role: i < 2)
    end
    localized = critic.send(:localize_panel, panel)
    assert_equal cap, localized.size
    assert localized.take(2).all?(&:veto?), "veto roles must survive the cut first"

    ENV["MASTER_COUNCIL_LOCAL"] = "0"
    assert_equal panel, critic.send(:localize_panel, panel)
  ensure
    old.nil? ? ENV.delete("MASTER_COUNCIL_LOCAL") : ENV["MASTER_COUNCIL_LOCAL"] = old
  end

  def test_local_only_ignores_a_cloud_lane
    old = ENV["MASTER_LOCAL_ONLY"]
    ENV["MASTER_LOCAL_ONLY"] = "1"
    asked = []

    persona = Persona.new(name: "Architect", role: "r", bias: "b", prompt: "p")

    agent = Object.new
    agent.define_singleton_method(:candidate_models) { |*, **| ["anthropic/claude-sonnet-4"] }
    agent.define_singleton_method(:ask) { |_prompt, **_kwargs| asked << :local; CouncilAnswer.json }
    agent.define_singleton_method(:ask_once) { |_prompt, **_kwargs| raise "cloud persona model was used" }

    delib = Master::Review::Council::Deliberation.new(personas: [persona], agent:, judge_enabled: false)
    entry = delib.send(:ask_persona, persona:, code: "x = 1", context: nil)

    assert_equal [:local], asked
    assert_nil entry[:model]
  ensure
    old.nil? ? ENV.delete("MASTER_LOCAL_ONLY") : ENV["MASTER_LOCAL_ONLY"] = old
  end

  def test_critic_records_answering_model_after_failover
    persona = Persona.new(name: "Architect", role: "r", bias: "b", prompt: "p")
    agent = StubAgent.new
    delib = Master::Review::Council::Deliberation.new(personas: [persona], agent:, judge_enabled: false)
    previous = Thread.current[:master_llm_answer_model]
    Thread.current[:master_llm_answer_model] = "fallback"
    response = { "feedback" => "reviewed", "data" => {}, "repair_attempted" => false }
    entry = delib.send(:record_answer, persona:, response:, model: "requested")

    assert_equal "fallback", entry[:model]
    assert_equal "requested", entry[:requested_model]
    Thread.current[:master_llm_answer_model] = nil
    assert_nil delib.send(:record_answer, persona:, response:, model: "requested")[:model]
  ensure
    Thread.current[:master_llm_answer_model] = previous
  end

  def test_model_coverage_distinguishes_personas_from_model_identifiers
    delib = Master::Review::Council::Deliberation.allocate
    rows = [
      { persona: "Architect", model: "local:a", requested_model: "local:b" },
      { persona: "Designer", model: "local:a", requested_model: "local:c" }
    ]
    coverage = delib.send(:model_coverage, rows)
    assert_equal :single_model, coverage[:status]
    assert_equal ["local:a"], coverage[:answer_models]
    assert_equal 2, coverage[:reviewer_answers]

    rows.last[:model] = "local:b"
    assert_equal :multiple_reported_models, delib.send(:model_coverage, rows)[:status]

    rows.last[:model] = nil
    coverage = delib.send(:model_coverage, rows)
    assert_equal :unknown, coverage[:status]
    assert_equal 1, coverage[:unattributed_answers]
    assert_equal :unknown, delib.send(:model_coverage, [])[:status]
  end

  def test_quorum_error_carries_the_failure_tally
    failing = BrokeAgent.new
    personas = Array.new(4) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }

    result = Master.stub(:any_api_key_present?, true) do
      Master::Review::Council::Deliberation.new(personas:, agent: failing, judge_enabled: false)
                                           .review("puts :ok")
    end

    assert result.err?
    assert_match(/quorum not reached \(0\/4\)/, result.message)
    assert_match(/insufficient_credits/, result.message, "the reason tally is the actionable half")
  end

  def test_quorum_uses_the_selected_panel_size_not_the_full_registry_size
    personas = Array.new(26) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }
    delib = Master::Review::Council::Deliberation.new(personas:, agent: StubAgent.new, judge_enabled: false)
    delib.instance_variable_set(:@panel_size, 4)

    result = delib.send(:quorum_error, [{ persona: "P0" }])

    assert result.err?
    assert_match(/quorum not reached \(1\/4\)/, result.message)
  end

  def test_missing_security_response_blocks_a_quorum_of_other_reviewers
    personas = [
      Persona.new(name: "Security", role: "Security", bias: "Safety", prompt: "strict", veto_role: true),
      *Array.new(3) { |i| Persona.new(name: "P#{i}", role: "Reviewer", bias: "Review", prompt: "review") },
    ]
    agent = Object.new
    agent.define_singleton_method(:ask) do |prompt, **|
      raise "security reviewer unavailable" if prompt.include?("You are Security")

      CouncilAnswer.json
    end
    delib = Master::Review::Council::Deliberation.new(
      personas:, agent:, judge_enabled: false, mode: :sequential
    )

    result = Master.stub(:any_api_key_present?, true) do
      Master::Review::Council::Deliberation.stub(:reachable_for?, true) do
        delib.stub(:panel_blocked?, false) { delib.review("a proposed change") }
      end
    end

    assert result.err?
    assert_equal :inconclusive, result.category
    assert_match(/required veto reviewer\(s\) did not answer: Security/, result.message)
  end

  def test_capacity_reduction_preserves_canonical_veto_order_and_records_omissions
    personas = [
      Persona.new(name: "Maintainer", role: "Maintainer", bias: "Sustainability", prompt: "maintain", veto_role: true),
      Persona.new(name: "Observer", role: "Reviewer", bias: "Review", prompt: "observe"),
      Persona.new(name: "Reliability", role: "Reliability", bias: "Resilience", prompt: "reliable", veto_role: true),
      Persona.new(name: "Security", role: "Security", bias: "Safety", prompt: "secure", veto_role: true),
    ]
    delib = Master::Review::Council::Deliberation.new(personas:, agent: StubAgent.new, judge_enabled: false)
    policy = Object.new
    policy.define_singleton_method(:council_target) { |current:, **| [current, 2].min }
    delib.instance_variable_set(:@availability, policy)
    delib.define_singleton_method(:panel_blocked?) { false }
    delib.define_singleton_method(:local_floor_available?) { false }
    delib.define_singleton_method(:cloud_floor_available?) { true }

    selected = Master::Review::Council::Deliberation.stub(:local_posture?, false) do
      delib.send(:active_personas, nil)
    end

    assert_equal %w[Security Reliability], selected.map(&:name)
    assert_equal ["Maintainer"], delib.instance_variable_get(:@omitted_veto_role_names)
    missing = delib.send(
      :required_veto_response_error,
      [{ persona: "Security" }, { persona: "Reliability" }],
    )
    assert missing.err?
    assert_match(/Maintainer/, missing.message)
  end

  def test_capacity_omission_fails_before_any_reviewer_call
    personas = [
      Persona.new(name: "Maintainer", role: "Maintainer", bias: "Sustainability", prompt: "maintain", veto_role: true),
      Persona.new(name: "Reliability", role: "Reliability", bias: "Resilience", prompt: "reliable", veto_role: true),
      Persona.new(name: "Security", role: "Security", bias: "Safety", prompt: "secure", veto_role: true),
    ]
    calls = []
    agent = Object.new
    agent.define_singleton_method(:ask) { |prompt, **| calls << prompt; CouncilAnswer.json }
    events = []
    bus = Object.new
    bus.define_singleton_method(:publish) { |event, payload = nil, **keywords| events << [event, (payload || {}).merge(keywords)] }
    delib = Master::Review::Council::Deliberation.new(personas:, agent:, event_bus: bus, judge_enabled: false)
    policy = Object.new
    policy.define_singleton_method(:council_target) { |current:, **| [current, 2].min }
    delib.instance_variable_set(:@availability, policy)
    delib.define_singleton_method(:panel_blocked?) { false }
    delib.define_singleton_method(:local_floor_available?) { false }
    delib.define_singleton_method(:cloud_floor_available?) { true }

    result = Master::Review::Council::Deliberation.stub(:local_posture?, false) do
      delib.review("a proposed change")
    end

    assert result.err?
    assert_equal :inconclusive, result.category
    assert_match(/omitted by panel capacity: Maintainer/, result.message)
    assert_empty calls, "the panel must fail before spending a call it cannot complete"
    event = events.find { |name, _payload| name == :council_veto_capacity_missing }
    refute_nil event
    assert_equal ["Maintainer"], event.last[:omitted]
  end

  def test_pre_ship_review_requires_security_even_when_the_supplied_panel_omits_it
    personas = Array.new(3) { |i| Persona.new(name: "P#{i}", role: "Reviewer", bias: "Review", prompt: "review") }
    delib = Master::Review::Council::Deliberation.new(personas:, agent: StubAgent.new, judge_enabled: false)
    policy = Object.new
    policy.define_singleton_method(:council_target) { |current:, **| current }
    delib.instance_variable_set(:@availability, policy)
    delib.define_singleton_method(:panel_blocked?) { false }
    delib.define_singleton_method(:local_floor_available?) { false }
    delib.define_singleton_method(:cloud_floor_available?) { true }

    result = Master::Review::Council::Deliberation.stub(:local_posture?, false) do
      delib.review_pre_ship("change")
    end

    assert result.err?
    assert_equal :inconclusive, result.category
    assert_match(/Security/, result.message)
  end

  # The defect this fixes: four personas each bought the same refusal, and the
  # run then reported on everything else as though nothing were missing.
  # Sequential mode makes the count deterministic — the parallel case cannot
  # recall a batch already in flight, only the batches after it.
  def test_a_spend_limit_stops_the_council_after_one_refusal
    failing = BrokeAgent.new
    personas = Array.new(12) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }

    result = Master.stub(:any_api_key_present?, true) do
      Master::Review::Council::Deliberation.new(personas:, agent: failing, judge_enabled: false, mode: :sequential)
                                           .review("puts :ok")
    end

    assert_equal 1, failing.calls, "the second call was guaranteed to fail; it must not be spent"
    assert result.err?
    assert_equal Check::CATEGORY, result.category, "a chain stage branches on this, not on prose"
    assert_match(/SKIPPED council/, result.message, "could not run must not read as a pass")
    assert_match(/spend limit/, result.message)
    assert_includes Check.skipped_tiers, "council"
  end

  # Once tripped, a second council in the same run does not re-buy the refusal.
  def test_the_next_council_in_the_run_is_skipped_not_retried
    failing = BrokeAgent.new
    personas = Array.new(4) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }
    delib = Master::Review::Council::Deliberation.new(personas:, agent: failing, judge_enabled: false,
                                                     mode: :sequential)

    Master.stub(:any_api_key_present?, true) { delib.review("puts :ok") }
    spent = failing.calls
    second = Master.stub(:any_api_key_present?, true) { delib.review("puts :other") }

    assert_equal spent, failing.calls, "the check is still closed; nothing more is spent"
    assert_equal Check::CATEGORY, second.category
    assert_match(/SKIPPED council/, second.message)
  end

  # Resume, with no code change and no manual reset: the limit lifts, the
  # backoff elapses, and the next round runs. A breaker that latched for the
  # process would have deleted the tier for the rest of a long check.
  def test_the_council_resumes_when_the_limit_lifts
    agent = BrokeAgent.new(fail_times: 1)
    personas = Array.new(4) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }
    delib = Master::Review::Council::Deliberation.new(personas:, agent:, judge_enabled: false, mode: :sequential)

    first = Master.stub(:any_api_key_present?, true) { delib.review("puts :ok") }
    assert first.err?
    assert Check.blocked?

    second = Master::Ground::FailureTaxonomy.stub(:backoff_seconds, 0) do
      Check.trip!(source: "test", message: CREDITS) # re-arm with the backoff elapsed
      Master.stub(:any_api_key_present?, true) { delib.review("puts :ok") }
    end

    assert second.ok?, "the council must come back on its own: #{second.message if second.err?}"
    assert_equal 4, second.value!.size
  end

  def test_parallel_collection_joins_siblings_after_an_unexpected_worker_error
    started = Queue.new
    release = Queue.new
    failures = []
    personas = %w[FAIL SLOW].map do |name|
      Persona.new(name:, role: "r", bias: "b", prompt: "p")
    end
    delib = Master::Review::Council::Deliberation.new(personas:, agent: StubAgent.new, judge_enabled: false)
    delib.define_singleton_method(:circuit_open?) { |_persona = nil| false }
    delib.define_singleton_method(:panel_blocked?) { false }
    delib.define_singleton_method(:ask_persona) do |persona:, **|
      started << persona.name
      raise "persona worker failed" if persona.name == "FAIL"

      release.pop
      { persona: persona.name }
    end
    delib.define_singleton_method(:note_persona_failure) { |persona, error| failures << [persona.name, error.message] }
    result = Queue.new
    coordinator = Thread.new do
      result << delib.send(:collect_parallel, code: "x = 1", context: nil, personas:)
    end

    assert_equal %w[FAIL SLOW], [started.pop, started.pop].sort
    sleep 0.02
    assert coordinator.alive?, "a failed persona must not abandon its sibling"
    release << :continue
    coordinator.join

    feedback = result.pop
    assert_equal ["SLOW"], feedback.map { |entry| entry[:persona] }
    assert_equal [["FAIL", "persona worker failed"]], failures
  end

  def test_parallel_collection_accounts_for_personas_after_partial_thread_startup
    started = Queue.new
    release = Queue.new
    failures = []
    personas = %w[FIRST SECOND THIRD].map do |name|
      Persona.new(name:, role: "r", bias: "b", prompt: "p")
    end
    delib = Master::Review::Council::Deliberation.new(personas:, agent: StubAgent.new, judge_enabled: false)
    delib.define_singleton_method(:circuit_open?) { |_persona = nil| false }
    delib.define_singleton_method(:panel_blocked?) { false }
    delib.define_singleton_method(:ask_persona) do |persona:, **|
      started << persona.name
      release.pop
      { persona: persona.name }
    end
    delib.define_singleton_method(:note_persona_failure) { |persona, error| failures << [persona.name, error.message] }
    original_new = Thread.method(:new)
    calls = 0

    Thread.stub(:new, lambda { |*args, **kwargs, &block|
      calls += 1
      raise ThreadError, "thread limit reached" if calls == 2

      original_new.call(*args, **kwargs, &block).tap do
        raise ThreadError, "first persona did not start" unless started.pop(timeout: 2)
        release << :continue
      end
    }) do
      feedback = delib.send(:collect_parallel, code: "x = 1", context: nil, personas:)
      assert_equal ["FIRST"], feedback.map { |entry| entry[:persona] }
    end

    assert_equal 2, calls
    assert_equal [["SECOND", "thread limit reached"], ["THIRD", "thread limit reached"]], failures
  end

  def test_lane_catalogue_lookup_does_not_block_persona_failure_recording
    previous_local = ENV["MASTER_LOCAL_ONLY"]
    ENV.delete("MASTER_LOCAL_ONLY")
    persona = Persona.new(name: "Maintainer", role: "r", bias: "b", prompt: "p")
    lookup_started = Queue.new
    release_lookup = Queue.new
    agent = Object.new
    agent.define_singleton_method(:ask) { |*| raise "unexpected model call" }
    agent.define_singleton_method(:candidate_models) do |task_type:|
      lookup_started << task_type
      release_lookup.pop
      []
    end
    delib = Master::Review::Council::Deliberation.new(
      personas: [persona], agent:, judge_enabled: false
    )

    lookup_thread = Thread.new { delib.send(:lane_for, persona) }
    assert_equal :review, lookup_started.pop
    failure_thread = Thread.new do
      delib.send(:note_persona_failure, persona, RuntimeError.new("provider unavailable"))
    end

    assert failure_thread.join(1),
           "persona failure bookkeeping must not wait for a slow candidate-model lookup"
  ensure
    release_lookup << true if release_lookup
    lookup_thread&.join(1)
    failure_thread&.join(1)
    ENV["MASTER_LOCAL_ONLY"] = previous_local
  end

  def test_council_emits_machine_synthesis_without_majority_vote
    events = []
    bus = Struct.new(:events) do
      def publish(event, payload = {})
        events << [event, payload]
      end
    end.new(events)
    personas = Array.new(2) { |i| Persona.new(name: "P#{i}", role: "r", bias: "b", prompt: "p") }
    delib = Master::Review::Council::Deliberation.new(
      personas:,
      agent: StubAgent.new,
      event_bus: bus,
      judge_enabled: false,
    )
    feedback = [
      { persona: "P0", model: "m0", feedback: "keep", confidence: 0.9 },
      { persona: "P1", model: "m1", feedback: "remove", confidence: 0.9 },
    ]

    delib.send(:append_judge_synthesis, feedback:, code: "x", context: nil)

    event = events.find { |name, _| name == :council_reasoning_synthesis }
    refute_nil event
    assert_equal true, event.last.fetch(:synthesis).fetch(:disagreement)
    assert_equal true, event.last.fetch(:synthesis).fetch(:requires_measurement)
    assert_equal 2, event.last.fetch(:synthesis).fetch(:positions).size
  end

  def test_empty_personas_fails_validation
    result = Master::Review::Council::Deliberation.new(personas: [], agent: StubAgent.new, judge_enabled: false)
                                        .review("puts :ok")

    assert result.err?
    assert_equal :validation, result.category
    assert_match(/no personas/, result.message)
  end
end

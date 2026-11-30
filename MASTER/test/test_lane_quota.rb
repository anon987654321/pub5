# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "rbconfig"

# A provider that answers "Individual quota reached ... Resets in 165h22m49s"
# must not be asked again by any selection path: one spent reply kills the lane
# until the stated reset, across processes, and every path reads one function.
class TestLaneQuota < Minitest::Test
  Quota = Master::Io::LaneQuota
  Silence = Master::Io::LaneSilence
  Health = Master::Io::LaneHealth
  AGY_REPLY = "agy: error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 165h22m49s."

  def setup
    @dir = Dir.mktmpdir
    @now = Time.now.to_f
    Quota.path = File.join(@dir, "lane_quota.yml")
    Quota.clock = -> { @now }
  end

  # A door test parks the model it failed; selection reads that park, so it
  # must not reach the next test (seed 63433 ordered one ahead of agy's).
  def teardown
    Master::Io::ModelSkipCache.clear!
    Quota.path = nil
    Quota.clock = -> { Time.now.to_f }
    FileUtils.remove_entry(@dir)
  end

  # dead? runs per candidate per filter pass; parsing both YAML files on every
  # call was most of a 66 s boot (2026-11-26). Repeated reads parse once, and a
  # write or an outside edit is seen at once.
  def test_repeated_reads_parse_each_file_once_and_see_every_change
    Quota.note("agy:auto", AGY_REPLY)
    parses = 0
    real = YAML.method(:safe_load_file)

    YAML.stub(:safe_load_file, ->(*args, **kw) { parses += 1; real.call(*args, **kw) }) do
      5.times { assert Quota.dead?("agy:auto") }
      assert_operator parses, :<=, 2, "one parse per file, not per call"

      Quota.revive(Quota.lane_of("agy:auto"))
      refute Quota.dead?("agy:auto"), "our own write clears the cache"
      File.write(Quota.path, { "agy" => @now + 60 }.to_yaml)
      assert Quota.dead?("agy:auto"), "an outside edit changes the file stamp"
    end
  end

# Ollama Cloud answered 402 "Add usage credits" yet stayed primary run after run,
# because no billing pattern knew its wording (2026-11-26).
def test_an_ollama_cloud_402_is_a_billing_hold
  reply = %q(StandardError: ollama_cloud 402: {"error":{"message":"Add usage credits or subscribe and save up to 66%"}})
  assert_equal :billing, Master::Io::LaneReply.read(reply).kind
  Quota.note("ollama_cloud:deepseek-v4.1-flash", reply)
  assert Quota.dead?("ollama_cloud:deepseek-v4.1-flash")
  assert_equal "billing", Quota.reasons.fetch("ollama_cloud")
  refute Master::Io::LaneReply.read("line 402 of the file has an error"), "a bare number is no status"
end

  def test_reset_durations_in_the_forms_providers_use
    assert_equal 165 * 3600 + 22 * 60 + 49, Quota.wait_in(AGY_REPLY)
    assert_equal 7200, Quota.wait_in("quota exceeded, resets in 2h")
    assert_equal 900, Quota.wait_in("rate limited: try again in 15 minutes")
    assert_equal 30, Quota.wait_in("HTTP 429 Retry-After: 30")
    assert_nil Quota.wait_in("quota reached")
  end

  def test_codex_try_again_clock_is_the_stated_reset
    now = Time.local(2026, 11, 26, 15, 0).to_f
    codex = "ERROR: You’ve hit your usage limit. Upgrade to Pro or try again at 6:08 PM."
    assert_equal (3 * 3600) + (8 * 60), Master::Io::LaneReply.stated_wait(codex, now)
  end

  def test_ordinary_failures_are_not_quota
    refute Quota.spent?("agy: timed out after 120s")
    refute Quota.spent?("line 429 of the report is wrong")
    assert Quota.spent?("HTTP 429 too many requests"), "a bare 429 is a limit with no stated time"
    assert Quota.spent?("HTTP 429 Retry-After: 30")
  end

  def test_one_spent_reply_kills_the_lane_and_leaves_the_others
    assert_equal @now + 595_369, Quota.note("agy:auto", AGY_REPLY)

    assert Quota.dead?("agy:auto")
    assert Quota.dead?("agy:other"), "the lane is dead, not the model"
    refute Quota.dead?("grok-cli:opus")
    assert Silence.refuses?("agy:auto")
    refute Silence.refuses?("grok-cli:opus")
    assert_match(/\Aagy: quota spent, back in 165h/, Silence.refusal("agy:auto"))
  end

  def test_unknown_wait_is_an_hour_and_a_long_wait_is_capped
    Quota.note("a:x", "quota reached")
    Quota.note("b:x", "quota reached, resets in 9000h")

    assert_equal @now + 3600, Quota.until_for("a:x")
    assert_equal @now + 8 * 86_400, Quota.until_for("b:x")
  end

  def test_state_survives_a_fresh_process
    Quota.note("agy:auto", AGY_REPLY)
    ruby = <<~RUBY
      require "./lib/io/lane_quota"
      Master::Io::LaneQuota.path = ARGV[0]
      print Master::Io::LaneQuota.dead?("agy:auto")
    RUBY
    out, status = Master::Io::Exec.capture2e(RbConfig.ruby, "-e", ruby, Quota.path, chdir: File.expand_path("..", __dir__))
    assert status.success?, out
    assert_equal "true", out.strip
  end

  def test_report_names_why_each_lane_died_and_the_file_keeps_it
    Quota.note("agy:auto", AGY_REPLY)
    Quota.note("lmstudio:qwen", "ollama unreachable at http://localhost:11434: Connection refused")
    Quota.note("grok-cli:x", "Please run /login")
    Quota.note("deepseek:chat", "HTTP 429")

    rows = Quota.report.to_h { |row| row.split(": ", 2) }
    assert_match(/\Aquota spent, back in 165h/, rows.fetch("agy"))
    assert_match(/\Aunreachable, back in/, rows.fetch("lmstudio"))
    assert_match(/\Alogin or credential rejected, back in/, rows.fetch("grok-cli"))
    assert_match(/\Aquota spent, wait guessed, back in/, rows.fetch("deepseek"))
    assert_equal "unreachable", YAML.safe_load_file(Quota.path).fetch("reason:lmstudio")

    Quota.revive("lmstudio")
    refute YAML.safe_load_file(Quota.path).key?("reason:lmstudio")
    refute(Quota.report.any? { |row| row.start_with?("lmstudio:") })
  end

  def test_claude_past_due_billing_is_a_shared_six_hour_hold_without_probe_ladder
    reply = "Error: payment is past due for this account"
    assert_equal :billing, Master::Io::LaneReply.read(reply).kind
    deadline = Quota.note("grok-cli:opus", reply)

    assert_equal @now + 6 * 3600, deadline
    assert Quota.dead?("grok-cli:sonnet"),
           "Opus and Sonnet share the same signed-in CLI billing boundary"
    assert_equal "billing", Quota.raw.fetch("reason:grok-cli")
    refute Quota.raw.key?("unknown:grok-cli"), "billing is not an unknown quota guess"
    refute Quota.raw.key?("probe:grok-cli"), "billing must not enter the rapid probe ladder"
    report = Quota.report.find { |row| row.start_with?("grok-cli:") }
    assert_match(/billing hold/, report)
    assert_match(/restore the provider's available billing balance/, report)

    @now += 6 * 3600 + 1
    refute Quota.dead?("grok-cli:sonnet"), "the bounded hold expires for a fresh operator/provider check"
  end

  def test_anthropic_low_credit_reply_holds_only_the_direct_anthropic_lane
    reply = "Anthropic API error: Your credit balance is too low to make API requests."
    assert_equal :billing, Master::Io::LaneReply.read(reply).kind

    deadline = Quota.note("claude-sonnet-5-5", reply)

    assert_equal @now + 6 * 3600, deadline
    assert Quota.dead?("claude-sonnet-5-5")
    refute Quota.dead?("replicate:anthropic/claude-opus-5.5", manual: []),
           "the Replicate-hosted Claude mirror has a separate provider billing boundary"
    assert_equal "billing", Quota.raw.fetch("reason:claude")
    refute Quota.raw.key?("unknown:claude"), "a known billing failure is not a guessed quota"
    refute Quota.raw.key?("probe:claude"), "billing must not enter the rapid probe ladder"
    report = Quota.report.find { |row| row.start_with?("claude:") }
    assert_match(/billing hold/, report)
    assert_match(/restore the provider's available billing balance/, report)
  end

  def test_operator_doctor_uses_the_canonical_lane_report
    source = File.read(File.expand_path("../tools/doctor.rb", __dir__))

    assert_includes source, 'require_relative "../lib/io/lane_quota"'
    assert_includes source, "Master::Io::LaneQuota.report"
    refute_match(/lanes_yml.*scan|File\.read\(lanes_yml\).*scan/m, source)
  end

  def test_expiry_revives_the_lane
    Quota.note("agy:auto", "quota reached, resets in 1h")
    @now += 3599
    assert Quota.dead?("agy:auto")
    @now += 2
    refute Quota.dead?("agy:auto")
    refute(Quota.report.any? { |row| row.start_with?("agy:") })
  end

  def test_manual_list_and_persisted_deaths_share_one_reader
    manual = Quota.manual_dead({ "dead" => ["codex-cli:", { "grok-cli" => nil }, "ollama:glm"] })
    assert_equal %w[codex-cli grok-cli ollama:glm], manual

    assert Quota.dead?("grok-cli:auto", manual:)
    Quota.note("agy:auto", AGY_REPLY)
    assert Quota.dead?("agy:auto", manual:)
    refute Quota.dead?("zai-cli:x", manual:), "a lane off the manual list is live"
    assert_equal :manual, Quota.until_for("ollama:glm-4", manual:)
  end

  def test_selection_preserves_declared_lane_order_and_skips_a_quota_dead_lane
    models = %w[agy:auto grok-cli:sonnet]
    assert_equal "agy:auto", Master::Io::LaneSelection.first_live(models),
                 "subscription status does not reorder the caller's declared lane order"
    assert_equal "agy:auto", Master::Io::LaneSelection.first_live(%w[agy:auto deepseek-chat])

    Quota.note("agy:auto", AGY_REPLY)
    assert_equal "grok-cli:sonnet", Master::Io::LaneSelection.first_live(models)
  end

  def test_the_real_data_file_names_dead_lanes_as_strings
    assert_includes Quota.manual_dead, "gemini"
    assert(Quota.manual_dead.none? { |e| e.include?("=>") })
  end

  def test_recovery_canary_resolves_manually_disabled_lanes_across_all_tiers
    gemini = Health.model_for_lane("gemini")
    codex = Health.model_for_lane("codex-cli")

    assert_match(/\Agemini(?:-|:)/, gemini.to_s)
    assert_equal "codex-cli:gpt-5.6-sol", codex
  end

  def test_manual_lane_exclusions_are_reprobed_and_recovered_from_evidence
    assert Quota.dead?("gemini-2.5-flash")

    assert_equal ["gemini"], Quota.due_manual_probes(known: ["gemini"], every: 600)
    assert_empty Quota.due_manual_probes(known: ["gemini"], every: 600)
    @now += 601
    assert_equal ["gemini"], Quota.due_manual_probes(known: ["gemini"], every: 600)

    Silence.silence("gemini", reason: "previous failed probe")
    assert Silence.refuses?("gemini-2.5-flash")

    Quota.with_manual_probe("gemini") do
      refute Quota.dead?("gemini-2.5-flash"), "the canary alone can bypass the manual exclusion"
      refute Silence.refuses?("gemini-2.5-flash"), "the canary must reach the provider past old silence"
    end
    assert Quota.dead?("gemini-2.5-flash"), "outside the canary, it remains excluded until proof"
    assert Silence.refuses?("gemini-2.5-flash"), "the ordinary silence remains in place"
    Silence.record(true, "gemini")
    Quota.revive_manual("gemini")
    refute Quota.dead?("gemini-2.5-flash"), "a verified answer retires the stale exclusion"
    refute_includes Quota.manual_dead, "gemini"
  end

  # The dispatcher learns from one settled reply, then neither the door, the
  # council's pinned critic, nor failover reaches agy; claude still answers.
  def test_dispatcher_door_pin_and_failover_honour_it
    dispatcher = Master::Review::LLMDispatcher.allocate
    dispatcher.instance_variable_set(:@bus, nil)
    calls = []
    dispatcher.define_singleton_method(:send_llm_request) { |model, *_a, **_k| calls << model; Master::Result.ok("hi") }

    err = Master::Result.err(AGY_REPLY, category: :provider_error)
    dispatcher.send(:settle, err, "agy:auto", 0.0)

    refused = dispatcher.send_with_cache("agy:auto", [{ role: "user", content: "hi" }])
    assert_equal :no_api_key, refused.category
    assert_match(/agy: quota spent/, refused.message)
    assert_empty calls, "a dead lane must not be called"

    pinned = Master::Review::LLMDispatcher::ModelPin.with("agy:auto") do
      dispatcher.send(:answering_model, "grok-cli:opus", nil)
    end
    assert_equal "grok-cli:opus", pinned, "a pinned dead lane yields to the live one"
    refute Silence.refuses?(pinned)
  end

  def test_agent_failover_skips_a_dead_lane
    Quota.note("agy:auto", AGY_REPLY)
    agent = Master::Review::Agent.allocate
    hops = []
    agent.instance_variable_set(:@dispatcher, Object.new.tap do |d|
      d.define_singleton_method(:send_with_cache) { |model, *_a, **_k| hops << model; Master::Result.ok("ok") }
    end)
    agent.instance_variable_set(:@bus, nil)
    agent.define_singleton_method(:single_call_fallback_models) { %w[agy:auto grok-cli:sonnet] }
    agent.define_singleton_method(:record_single_call_substitution) { |_f, _t, result, **| result }

    agent.send(:retry_on_broke_lane, Master::Result.err("boom", category: :provider_error), "x:y", [{ role: "user", content: "hi" }])

    assert_equal %w[grok-cli:sonnet], hops
  end

  def test_openrouter_user_not_found_rejects_the_shared_key_not_each_vendor
    Quota.note("google/gemini-2.5-flash", "User not found.")

    assert_equal "google", Quota.lane_of("google/gemini-2.5-flash"),
                 "ordinary vendor quota remains vendor-scoped"
    assert_equal "openrouter", Quota.credential_lane_of("google/gemini-2.5-flash")
    assert_equal "openrouter", Quota.quota_lane_of("google/gemini-2.5-flash", "User not found.")
    %w[
      cohere/command-r-plus-08-2024
      openai/gpt-4o
      x-ai/grok-4.3
      z-ai/glm-4.5
    ].each { |model| assert Quota.dead?(model), "#{model} shares the rejected OpenRouter key" }
    refute Quota.dead?("deepseek-chat"), "the bare DeepSeek model uses its own credential"
    refute Quota.openrouter_model?("gateway:openhands_Default")
    assert_match(/\Aopenrouter: OpenRouter credential rejected/, Quota.report_for("x-ai/grok-4.3"))
    assert_includes Quota.report_for("x-ai/grok-4.3"), "replace OPENROUTER_API_KEY"

    canary_model = Health.model_for_lane("openrouter")
    assert Quota.openrouter_model?(canary_model), "the shared credential lane must have a real canary target"

    Quota.revive("openrouter")
    refute Quota.dead?("cohere/command-r-plus-08-2024"), "a successful canary can release the shared key hold"
  end

  def test_openrouter_free_pool_quota_is_shared_across_vendor_prefixed_models
    reply = "rate_limit: Rate limit exceeded: free-models-per-day-high-balance."
    Quota.note("nvidia/nemotron-3-ultra-550b-a55b:free", reply)

    assert_equal "nvidia", Quota.lane_of("nvidia/nemotron-3-ultra-550b-a55b:free")
    assert_equal "google", Quota.lane_of("google/gemma-4-31b-it:free")
    assert_equal "nvidia", Silence.lane_of("nvidia/nemotron-3-ultra-550b-a55b:free")
    assert Quota.dead?("google/gemma-4-31b-it:free")
    assert Quota.dead?("nvidia/nemotron-3.5-lightning:free")
    refute Quota.dead?("nvidia/nemotron-paid")

    Quota.revive("openrouter-free")
    Quota.note("nvidia/nemotron-3-ultra-550b-a55b:free", "HTTP 429 Retry-After: 900")
    assert Quota.dead?("nvidia/another:free"), "same vendor's short 429 is vendor-scoped"
    refute Quota.dead?("google/gemma-4-31b-it:free"), "a vendor 429 is not the shared free-pool limit"

    Quota.revive("nvidia")
    Quota.note(
      "nvidia/nemotron-3-ultra-550b-a55b:free",
      "HTTP 429 X-RateLimit-Reset: 1791800000000",
    )
    assert Quota.dead?("nvidia/another:free")
    refute Quota.dead?("google/gemma-4-31b-it:free"),
           "a reset timestamp without an explicit free-pool refusal stays vendor-scoped"
  end

  def test_lane_normalization_preserves_hyphenated_cli_provider_names
    assert_equal "grok-cli", Quota.lane_of("grok-cli:opus")
    assert_equal "grok-cli", Quota.lane_of("grok-cli:auto")
    assert_equal "deepseek", Quota.lane_of("deepseek-chat")
    assert_equal "google", Quota.lane_of("google/gemini-2.5-flash")
  end

  def test_browser_chat_failures_are_scoped_to_the_website
    Silence.record(true, "web-chat:grok")
    Silence.record(true, "web-chat:chatgpt")
    assert_equal "web-chat:grok", Quota.lane_of("web-chat:grok")
    assert_equal "web-chat:chatgpt", Quota.lane_of("web-chat:chatgpt")
    refute_equal Quota.lane_of("web-chat:grok"), Quota.lane_of("web-chat:chatgpt")
    assert_equal "web-chat:grok", Silence.lane_of("web-chat:grok")
    Silence::SILENT_AFTER.times { Silence.record(false, "web-chat:grok", reason: "website failure") }
    assert Silence.silent?("web-chat:grok")
    refute Silence.silent?("web-chat:chatgpt"), "Grok's failures must not silence ChatGPT"
  ensure
    Silence.record(true, "web-chat:grok")
    Silence.record(true, "web-chat:chatgpt")
  end

  def test_status_reports_global_free_pool_quota_instead_of_misleading_vendor_silence
    reply = "rate_limit: Rate limit exceeded: free-models-per-day-high-balance."
    Quota.note("nvidia/nemotron-3-ultra-550b-a55b:free", reply)

    assert_match(/\Aopenrouter-free: quota spent/, Quota.report_for("google/gemma-4-31b-it:free"))
    assert_equal [
      Quota.report_for("google/gemma-4-31b-it:free"),
    ], Health.states(
      ["nvidia/nemotron-3-ultra-550b-a55b:free", "google/gemma-4-31b-it:free"],
      refuses: ->(model) { Quota.dead?(model) },
    )
  end

  # A wait a reply did not state is a guess: the canary ladders its probes
  # 30s-1m-5m and settles at the ten-minute ceiling, each failed re-mark
  # advancing a rung.
  def test_the_unknown_wait_probe_ladder_climbs_each_failed_remark
    reply = "quota reached"
    Quota.clock = -> { @now }
    Quota.note("a:x", reply)
    assert_equal 30, Quota.raw["probe:a"], "a fresh guess starts at the first rung"

    Quota.clock = -> { @now + 29 }
    assert_empty Quota.due_probes, "the first rung is half a minute, not ten minutes"
    Quota.clock = -> { @now + 30 }
    assert_equal %w[a], Quota.due_probes

    # The canary revives the lane, probes it, and the failed reply re-marks
    # it, which advances the ladder a rung. Each re-mark lands at its own
    # instant, and a rung falls due that many seconds after its re-mark.
    [60, 300, 600].each_with_index do |rung, index|
      Quota.revive("a")
      Quota.clock = -> { @now + (index + 1) * 1000 }
      Quota.note("a:x", reply)
      assert_equal rung, Quota.raw["probe:a"], "the failed re-mark advances to #{rung}s"

      Quota.clock = -> { @now + (index + 1) * 1000 + rung - 1 }
      assert_empty Quota.due_probes, "rung #{rung}s holds"
      Quota.clock = -> { @now + (index + 1) * 1000 + rung }
      assert_equal %w[a], Quota.due_probes, "rung #{rung}s falls due"
    end

    # A further failed re-mark keeps the top rung; the ladder does not grow.
    Quota.revive("a")
    Quota.clock = -> { @now + 10_000 + 600 }
    Quota.note("a:x", reply)
    Quota.clock = -> { @now + 10_000 + 1200 }
    assert_equal %w[a], Quota.due_probes, "the top rung repeats"
    assert_equal 600, Quota.raw["probe:a"]
  end

  # A probe that answers retires the ladder, as does a next death that comes
  # with a stated wait: the guesswork that earned the ladder is gone.
  def test_the_probe_ladder_resets_on_evidence_of_life
    reply = "quota reached"
    Quota.note("a:x", reply)
    assert_equal 30, Quota.raw["probe:a"], "a fresh guess starts at the first rung"

    Quota.note("a:x", "quota exceeded, resets in 2h")
    assert_nil Quota.raw["probe:a"], "a stated wait never carries probe state"

    Quota.note("a:x", reply)
    refute_nil Quota.raw["probe:a"]
    Quota.clear_probe!("a")
    assert_nil Quota.raw["probe:a"]
    Quota.note("a:x", reply)
    assert_equal 30, Quota.raw["probe:a"], "the next guess starts from the first rung again"
  end

  # One quota file per operator, under the state base, not one per checkout.
  def test_the_default_quota_file_is_the_operators_not_the_checkouts
    Dir.mktmpdir("quota-state") do |state|
      saved = ENV.to_h.slice("MASTER_LANE_QUOTA_PATH", "MASTER_STATE_DIR")
      ENV.delete("MASTER_LANE_QUOTA_PATH")
      ENV["MASTER_STATE_DIR"] = state
      Quota.path = nil

      assert_equal File.join(state, "lane_quota.yml"), Quota.path
    ensure
      ENV.delete("MASTER_STATE_DIR")
      saved.each { |key, value| ENV[key] = value }
    end
  end
end

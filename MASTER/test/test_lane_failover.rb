# frozen_string_literal: true

require_relative "test_helper"
require "minitest/mock"
require "open3"
require "tmpdir"
require "rbconfig"

# Provider failover is tested with Ollama explicitly opted in because its local
# tier is disabled by default. Separate tests prove that the default policy does
# not probe, start, or reintroduce the dormant lane.
class TestLaneFailover < Minitest::Test
  Quota = Master::Io::LaneQuota
  Health = Master::Io::LaneHealth
  Silence = Master::Io::LaneSilence
  Selection = Master::Io::LaneSelection

  SESSION_LIMIT = "Session limit reached - resets 5pm (Europe/Oslo)"
  AGY = "agy: error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 165h22m49s."
  GROK = "Error: rate limit exceeded, try again in 20 minutes"
  HTTP429 = "HTTP 429 Too Many Requests"
  REFUSED = "ollama unreachable at http://localhost:11434: Connection refused - connect(2) for \"localhost\" port 11434 (Errno::ECONNREFUSED)"
  # 2026-10-11 12:00 UTC is 14:00 in Oslo (CEST).
  NOON = Time.utc(2026, 10, 11, 12, 0, 0).to_f

  def setup
    @saved_ollama_enabled = ENV["MASTER_OLLAMA_ENABLED"]
    @saved_no_ollama = ENV["MASTER_NO_OLLAMA"]
    ENV.delete("MASTER_NO_OLLAMA")
    ENV["MASTER_OLLAMA_ENABLED"] = "1"
    @dir = Dir.mktmpdir
    @now = NOON
    Quota.path = File.join(@dir, "lane_quota.yml")
    Quota.clock = -> { @now }
    @lists = %w[default primary strong].to_h { |tier| [tier, Selection.tier(tier)] }
  end

  # The probe is switched off in data/models.yml until the operator rehearses it live; these
  # tests judge the probe itself, so they hand it the same spec switched on.
  def warm_config
    config = Selection.config
    ollama = config.fetch("ollama")
    config.merge("ollama" => ollama.merge("warm_probe" => ollama.fetch("warm_probe").merge("enabled" => true)))
  end

  def warm(now) = Health.warm_probe(config: warm_config, now:)

  def teardown
    Master::Io::ModelSkipCache.clear!
    Quota.path = nil
    Quota.clock = -> { Time.now.to_f }
    @lists.values.flatten.each { |model| Silence.record(true, Silence.lane_of(model)) }
    @saved_ollama_enabled.nil? ? ENV.delete("MASTER_OLLAMA_ENABLED") : ENV["MASTER_OLLAMA_ENABLED"] = @saved_ollama_enabled
    @saved_no_ollama.nil? ? ENV.delete("MASTER_NO_OLLAMA") : ENV["MASTER_NO_OLLAMA"] = @saved_no_ollama
    FileUtils.remove_entry(@dir)
  end

  def spelling(model)
    case Quota.lane_of(model)
    when "grok-cli" then GROK
    when "agy" then AGY
    when "ollama" then REFUSED
    else HTTP429
    end
  end

  # A real dispatcher door with the provider call replaced by a counting stub:
  # `dead` lanes answer in their own spelling, the rest answer "ok from <model>".
  def dispatcher(calls, failing)
    door = Master::Review::LLMDispatcher.allocate
    door.instance_variable_set(:@bus, nil)
    door.instance_variable_set(:@model_router, nil)
    door.instance_variable_set(:@cache, Object.new.tap { |c| c.define_singleton_method(:fetch) { |_key, _model, &blk| blk.call } })
    door.instance_variable_set(:@circuit_breaker, Object.new.tap { |c| c.define_singleton_method(:call) { |_cost, &blk| blk.call } })
    door.instance_variable_set(:@availability, Struct.new(:dispatch_deadline_s).new(5))
    spell = method(:spelling)
    door.define_singleton_method(:send_llm_request) do |model, *_a, **_k|
      calls << model
      failing.include?(Quota.lane_of(model)) ? Master::Result.err(spell.call(model), category: :provider_error) : Master::Result.ok("ok from #{model}")
    end
    door
  end

  def agent_over(door, models)
    agent = Master::Review::Agent.allocate
    agent.instance_variable_set(:@dispatcher, door)
    agent.instance_variable_set(:@bus, nil)
    agent.define_singleton_method(:single_call_fallback_models) { models }
    agent.define_singleton_method(:record_single_call_substitution) { |_f, _t, result, **| result }
    agent
  end

  def ask(agent, door, models)
    first = door.send_with_cache(models.first, [{ role: "user", content: "hi" }])
    agent.send(:retry_on_broke_lane, first, models.first, [{ role: "user", content: "hi" }])
  end

  def test_default_policy_keeps_the_local_bed_off_until_explicit_opt_in
    ENV.delete("MASTER_OLLAMA_ENABLED")
    ENV.delete("MASTER_NO_OLLAMA")
    probes = 0
    starts = 0

    up = ->(_base) { probes += 1; true }
    spawn = ->(_binary) { starts += 1 }
    result = Health.ensure_ollama(base: "http://localhost:11434", up:, spawn:)

    assert_equal :off, result.state
    assert_match(/set MASTER_OLLAMA_ENABLED=1 to opt in/, result.message)
    assert_equal 0, probes, "the disabled lane is not probed"
    assert_equal 0, starts, "the disabled lane is not started"

    ENV["MASTER_OLLAMA_ENABLED"] = "1"
    result = Health.ensure_ollama(base: "http://localhost:11434", up:, spawn:)
    assert_equal :up, result.state
    assert_equal 1, probes
    assert_equal 0, starts, "a healthy bed needs no spawn"

    ENV["MASTER_NO_OLLAMA"] = "1"
    probes = 0
    result = Health.ensure_ollama(base: "http://localhost:11434", up:, spawn:)

    assert_equal :off, result.state
    assert_match(/MASTER_NO_OLLAMA=1 refuses local inference/, result.message)
    assert_equal 0, probes
    assert_equal 0, starts
  end

  def test_each_tier_survives_losing_its_lanes_one_at_a_time
    Master.stub(:llm_reachable?, true) do
      @lists.each do |tier, tier_models|
        Quota.path = File.join(@dir, "#{tier}.yml")
        # A lane parked in the tier before (agy states a 165h reset) would
        # still be parked here; each tier starts with nothing in the skip cache.
        Master::Io::ModelSkipCache.clear!
        models = Selection.order(tier_models)
        lanes = models.map { |m| Quota.lane_of(m) }.uniq
        calls = []
        failing = []
        died = {}
        lanes[0...-1].each_with_index do |lane, index|
          failing << lane
          door = dispatcher(calls, failing)
          result = ask(agent_over(door, models), door, models)
          expected = models.find { |m| !failing.include?(Quota.lane_of(m)) }
          assert_equal "ok from #{expected}", result.to_s, "#{tier}: after #{lane} died, #{expected} answers"
          died[lane] = calls.size
          assert_equal index + 1, failing.size
        end
        dead_calls = calls.select { |m| failing.include?(Quota.lane_of(m)) }
        assert_equal failing.sort, dead_calls.map { |m| Quota.lane_of(m) }.uniq.sort
        failing.each do |lane|
          later = calls.drop(died.fetch(lane)).select { |m| Quota.lane_of(m) == lane }
          assert_empty later, "#{tier}: #{lane} is never asked after it died"
        end
        assert Health.local_model?(tier_models.last),
               "#{tier} ends in a local lane (#{Quota.lane_of(tier_models.last)}, not a named one: the tail's lane is data)"
      end
    end
  end

  def test_with_the_local_lane_dead_too_the_answer_is_a_typed_offline
    Master.stub(:llm_reachable?, true) do
      models = @lists.fetch("strong")
      calls = []
      lanes = models.map { |m| Quota.lane_of(m) }.uniq
      door = dispatcher(calls, lanes)
      agent = agent_over(door, models)

      result = ask(agent, door, models)
      assert_equal :offline, result.category
      assert_match(/\Aoffline: no lane answers; .*ollama: unreachable/, result.message)
      assert_match(/grok-cli: quota spent, back in (?:0h)?20m/, result.message)
      assert_match(/gap: resolves alone in \d+m, checking costs minutes, a fact\z/, result.message)
      assert_kind_of Master::Gap, result.gap
      raised = assert_raises(Health::Offline) { agent.send(:raise_failure, result) }
      assert_equal result.gap, raised.gap

      before = calls.size
      again = ask(agent, door, models)
      assert_equal :offline, again.category
      assert_equal before, calls.size, "nothing is asked of a dead lane"
    end
  end

  def test_a_lane_nothing_revives_waits_for_the_operator
    gap = Health.gap_for(["ollama:none-dead-by-clock"])
    assert_equal :operator, gap.horizon
    assert_equal :operator, gap.cost_to_check
  end

  def test_the_soonest_revival_is_the_horizon
    Quota.note("grok-cli:x", GROK)
    Quota.note("deepseek-chat", HTTP429)
    assert_equal 20 * 60, Health.gap_for(["grok-cli:x", "deepseek-chat"]).horizon
  end

  def test_the_real_spellings_are_read
    assert_equal 3 * 3600, Quota.wait_in(SESSION_LIMIT)
    assert_equal 20 * 60, Quota.wait_in(GROK)
    assert_equal NOON + 3 * 3600, Quota.note("grok-cli:x", SESSION_LIMIT)
    assert_equal NOON + 60, Quota.note("ollama:x", REFUSED)
    assert_equal NOON + 3600, Quota.note("deepseek-chat", HTTP429)
    assert_equal NOON + 3600, Quota.note("grok-cli:auto", "401 Unauthorized, please run /login")
  end

  def test_clock_forms_zone_and_rollover
    zone = ENV.fetch("TZ", nil)
    assert_equal 3 * 3600, Quota.wait_in("resets 5pm (Europe/Oslo)")
    assert_equal 3 * 3600 + 1800, Quota.wait_in("resets 5:30pm (Europe/Oslo)")
    assert_equal 3 * 3600, Quota.wait_in("resets at 17:00 (Europe/Oslo)")
    @now = Time.utc(2026, 10, 11, 16, 30, 0).to_f
    assert_equal 22 * 3600 + 1800, Quota.wait_in("resets 5pm (Europe/Oslo)"), "already past: tomorrow"
    zone.nil? ? assert_nil(ENV.fetch("TZ", nil)) : assert_equal(zone, ENV.fetch("TZ", nil))
  end

  def test_a_bare_limit_is_probed_again_and_a_stated_one_is_not
    Quota.note("agy:auto", HTTP429)
    Quota.note("grok-cli:x", SESSION_LIMIT)
    assert_empty Quota.due_probes
    @now += 700
    assert_equal ["agy"], Quota.due_probes

    probed = []
    agent = Object.new.tap { |a| a.define_singleton_method(:ask_once) { |prompt, **| probed << prompt; prompt } }
    router = Object.new.tap { |r| r.define_singleton_method(:pool) { |wait: false| [] } }
    Master::CLI::Routing::ProviderCanary.new(agent:, router:).run

    assert_equal 1, probed.size
    refute Quota.dead?("agy:auto"), "the canary revived the lane"
    assert Quota.dead?("grok-cli:x")
  end

  def test_a_dead_lane_revives_at_its_deadline_without_the_operator
    Quota.note("grok-cli:x", SESSION_LIMIT)
    @now += 3 * 3600 - 1
    assert Quota.dead?("grok-cli:x")
    @now += 2
    refute Quota.dead?("grok-cli:x")
  end

  def test_state_survives_a_fresh_process
    Quota.clock = -> { Time.now.to_f }
    Quota.note("grok-cli:x", GROK)

    ruby = <<~RUBY
      require "./lib/master"
      Master::Io::LaneQuota.path = ARGV.fetch(0)
      print Master::Io::LaneQuota.dead?("grok-cli:opus")
    RUBY
    root = File.expand_path("..", __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, "-rbundler/setup", "-e", ruby, Quota.path, chdir: root)

    assert_predicate status, :success?, out
    assert_equal "true", out.lines.last.to_s.strip
  end

  # Instrument check: the selection reads the live tiers and lands on the local tail.
  def test_selection_lands_on_the_local_tail_when_every_remote_lane_is_dead
    models = Selection.catalogue
    models.map { |m| Quota.lane_of(m) }.uniq.reject { |l| l == "ollama" }.each { |lane| Quota.note("#{lane}:x", SESSION_LIMIT) }

    live = Selection.order(models)
    assert Health.local_model?(live.first), "a local model leads: #{live}"
    assert(live.none? { |m| Selection.kind(m) == :remote }, "no remote model is left")
    assert_match(/\Aonline: yes via ollama:/, Health.line(models, refuses: ->(m) { Quota.dead?(m) }))
  end

  def test_with_everything_dead_the_status_line_says_so
    models = Selection.catalogue
    models.map { |m| Quota.lane_of(m) }.uniq.each { |lane| Quota.note("#{lane}:x", AGY) }
    line = Health.line(models, refuses: ->(m) { Quota.dead?(m) })
    assert_match(/\Aonline: NO \(all lanes dead\) /, line)
    assert_match(/ollama: quota spent, back in 165h/, line)
    assert_nil Selection.first_live(models)
  end

  def test_every_tier_ends_in_a_local_model
    @lists.each { |tier, models| assert Health.local_model?(models.last), "#{tier} ends local" }
  end

  # The two questions were answered from two lists. A llama.cpp file needs no
  # daemon, so it is local without being Ollama; an Ollama cloud model is a
  # remote call wearing a local prefix. Both answers must come from one place.
  def test_local_and_ollama_are_two_facts_and_kind_agrees_with_local
    %w[ollama:llama3 ollama/llama3 local:gguf llama-cli:gguf].each do |model|
      assert Health.local_model?(model), "#{model} runs here"
      assert_equal :local, Selection.kind(model), "#{model} is kind local"
    end

    %w[ollama:gpt-oss:cloud ollama:llama3-cloud gemini:2.5].each do |model|
      refute Health.local_model?(model), "#{model} is a network call"
      refute_equal :local, Selection.kind(model), "#{model} is not kind local"
    end

    assert Health.ollama_model?("ollama:llama3")
    refute Health.ollama_model?("llama-cli:gguf"), "a GGUF needs no daemon"
    refute Health.ollama_model?("local:gguf")
  end

  def test_the_daemon_is_started_once_and_a_failed_start_is_not_repeated
    spawned = []
    probes = 0
    started = Health.ensure_ollama(base: "http://localhost:11434", up: ->(_) { (probes += 1) > 1 }, spawn: ->(b) { spawned << b }, binary: "ruby")
    assert_equal :started, started.state
    assert_equal ["ruby"], spawned

    Health.instance_variable_set(:@failed_at, nil)
    ticks = 0
    Health.clock = -> { ticks += 6 }
    failed = Health.ensure_ollama(base: "http://localhost:11434", up: ->(_) { false }, spawn: ->(b) { spawned << b }, binary: "ruby")
    assert_equal :failed, failed.state
    assert_match(/run it by hand/, failed.message)
    again = Health.ensure_ollama(base: "http://localhost:11434", up: ->(_) { false }, spawn: ->(b) { spawned << b }, binary: "ruby")
    assert_equal :failed, again.state
    assert_equal 2, spawned.size, "no second start inside a minute"
    assert_equal :failed, Health.ensure_ollama(base: "http://far.example:11434", up: ->(_) { false }, spawn: ->(*) { raise "no" }).state
  ensure
    Health.instance_variable_set(:@failed_at, nil)
    Health.clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  end

  # Tier-D probe-on warm: the up daemon gets a one-token generation on the
  # configured probe model, interval-gated, and the outcome lands in the lane
  # quota state.
  def test_warm_probe_answers_once_per_interval_and_records_the_lane
    posts = []
    Health.stub(:warm_probe_post, ->(base, model, num_predict, num_ctx) { posts << [base, model, num_predict, num_ctx]; 1.2 }) do
      assert_equal :answered, warm(Time.utc(2026, 10, 11, 12, 0, 0))
      assert_equal :fresh, warm(Time.utc(2026, 10, 11, 12, 5, 0)), "inside the interval the reading stands"
      assert_equal :answered, warm(Time.utc(2026, 10, 11, 12, 20, 0)), "past the interval it probes again"
    end

    assert_equal 2, posts.size
    model = posts.first[1]
    assert_equal "gemma3:4b", model
    assert_equal 1, posts.first[2], "one token"
    assert_equal 4096, posts.first[3], "the 8 GB host's request window"
    refute Quota.dead?("ollama:#{model}"), "a live probe revives the lane"
  ensure
    Health.instance_variable_set(:@warm_probed_at, nil)
    Health.instance_variable_set(:@warm_probe_ok_at, nil)
  end

  def test_a_silent_warm_model_is_dropped_for_the_run_only
    Health.instance_variable_set(:@warm_probed_at, nil)
    Health.stub(:warm_probe_post, ->(_base, _model, _num, _ctx) { nil }) do
      assert_equal :silent, warm(Time.utc(2026, 10, 11, 12, 0, 0))
    end

    assert Quota.run_drops.values.any? { |reason| reason.include?("warm probe") },
           "the drop names its reason: #{Quota.run_drops.inspect}"
  ensure
    Health.remove_instance_variable(:@warm_probed_at) if Health.instance_variable_defined?(:@warm_probed_at)
    Quota.clear_run_drops!
  end

  def test_failed_warm_probe_does_not_suppress_recovery_for_the_full_interval
    Health.instance_variable_set(:@warm_probed_at, nil)
    Health.instance_variable_set(:@warm_probe_ok_at, nil)
    now = Time.utc(2026, 10, 11, 12, 0, 0)
    Health.stub(:warm_probe_post, ->(*) { nil }) do
      assert_equal :silent, Health.warm_probe(config: warm_config, now:)
      assert_equal :cooldown, warm(now + 10)
      assert_equal :silent, warm(now + 31)
    end
  ensure
    Health.instance_variable_set(:@warm_probed_at, nil)
    Health.instance_variable_set(:@warm_probe_ok_at, nil)
    Quota.clear_run_drops!
  end

  def test_warm_probe_is_unconfigured_without_the_policy_block
    cfg = { "ollama" => { "enabled" => true } }
    assert_equal :unconfigured, Health.warm_probe(config: cfg)
  end

  def test_local_model_runner_crash_quarantines_the_whole_ollama_lane
    door = Master::Review::LLMDispatcher.allocate
    door.instance_variable_set(:@bus, nil)
    error = Master::Result.err(
      "ollama 500: llama-server process has terminated: error: failed to create library",
      category: :provider_error,
    )

    door.send(:note_lane_silence, error, "ollama:gemma3:4b")

    assert Silence.refuses?("ollama:qwen2.5-coder:3b")
    assert Silence.refuses?("ollama:granite4.2:3b")
  ensure
    Silence.record(true, "ollama")
  end

  # A model that refuses the request for good (decision-only model asked to
  # chat) is not a lane fault: three of those must not silence its siblings.
  # ollama_cloud:clef:27b sank the whole lane this way on 2026-11-23.
  def test_permanent_model_refusals_are_not_lane_strikes
    door = Master::Review::LLMDispatcher.allocate
    door.instance_variable_set(:@bus, nil)
    %i[invalid_request model_missing].each do |category|
      (Silence::SILENT_AFTER + 2).times do
        door.send(:note_lane_silence, Master::Result.err("400 decision model", category:), "ollama_cloud:clef:27b")
      end
      refute Silence.refuses?("ollama_cloud:healthy-sibling"), "#{category} silenced the lane"
    end
  ensure
    Silence.record(true, "ollama_cloud")
  end

  def test_ordinary_provider_failures_still_silence_the_lane
    door = Master::Review::LLMDispatcher.allocate
    door.instance_variable_set(:@bus, nil)
    Silence::SILENT_AFTER.times do
      door.send(:note_lane_silence, Master::Result.err("upstream exploded", category: :provider_error), "ollama_cloud:clef:27b")
    end
    assert Silence.refuses?("ollama_cloud:healthy-sibling")
  ensure
    Silence.record(true, "ollama_cloud")
  end

  def test_single_call_failover_skips_a_recently_failed_model
    skip_cache = Master::Io::ModelSkipCache
    skip_cache.clear!
    skip_cache.skip!("openrouter/dead", reason: "recent timeout", category: :timeout)
    calls = []
    agent = Master::Review::Agent.allocate
    agent.instance_variable_set(:@dispatcher, Object.new.tap do |door|
      door.define_singleton_method(:send_with_cache) do |model, *_args, **_kwargs|
        calls << model
        Master::Result.ok("answer")
      end
    end)
    agent.instance_variable_set(:@bus, nil)
    agent.define_singleton_method(:single_call_fallback_models) { %w[openrouter/dead grok-cli:live] }
    agent.define_singleton_method(:record_single_call_substitution) { |_from, _to, result, **| result }

    result = agent.send(:retry_on_broke_lane,
      Master::Result.err("primary failed", category: :provider_error),
      "primary", [{ role: "user", content: "hi" }])

    assert result.ok?
    assert_equal ["grok-cli:live"], calls
  ensure
    skip_cache&.clear!
  end

  def test_failed_one_shot_model_is_parked_for_the_next_request
    skip_cache = Master::Io::ModelSkipCache
    skip_cache.clear!
    calls = []
    agent = Master::Review::Agent.allocate
    agent.instance_variable_set(:@dispatcher, Object.new.tap do |door|
      door.define_singleton_method(:send_with_cache) do |model, *_args, **_kwargs|
        calls << model
        model == "openrouter/flaky" ?
          Master::Result.err("upstream unavailable", category: :provider_error) :
          Master::Result.ok("answer")
      end
    end)
    agent.instance_variable_set(:@bus, nil)
    agent.define_singleton_method(:single_call_fallback_models) { %w[openrouter/flaky grok-cli:live] }
    agent.define_singleton_method(:record_single_call_substitution) { |_from, _to, result, **| result }

    first = agent.send(:retry_on_broke_lane,
      Master::Result.err("primary failed", category: :provider_error),
      "primary", [{ role: "user", content: "first" }])
    second = agent.send(:retry_on_broke_lane,
      Master::Result.err("primary failed again", category: :provider_error),
      "primary2", [{ role: "user", content: "second" }])

    assert first.ok?
    assert second.ok?
    assert skip_cache.skipped?("openrouter/flaky")
    assert_equal ["openrouter/flaky", "grok-cli:live", "grok-cli:live"], calls
  ensure
    skip_cache&.clear!
  end

  def test_failover_preserves_full_task_context_across_multiple_provider_hops
    skip_cache = Master::Io::ModelSkipCache
    skip_cache.clear!
    context = [
      { role: "system", content: "Keep the established system context." },
      { role: "user", content: "What did we establish earlier?" },
      { role: "assistant", content: "The earlier finding and its evidence." },
    ]
    expected_context = context.map do |message|
      message.each_with_object({}) do |(key, value), copy|
        copy[key] = value.is_a?(String) ? value.dup : value
      end
    end
    expected_messages = expected_context + [
      { role: "user", content: "Continue the existing task with its prior findings." },
    ]
    image = Object.new
    temperature = 0.25
    calls = []

    door = Object.new
    door.define_singleton_method(:send_with_cache) do |model, passed_messages, **options|
      system = options[:system]
      stream = options.fetch(:stream, false)
      image = options[:image]
      temperature = options[:temperature]
      observed_messages = passed_messages.map do |message|
        message.each_with_object({}) do |(key, value), copy|
          copy[key] = value.is_a?(String) ? value.dup : value
        end
      end
      calls << {
        model:, messages: observed_messages, system:, stream:, image:, temperature:
      }
      if %w[primary:model openrouter/flaky].include?(model)
        # Simulate adapters that append partial output and rewrite their input.
        passed_messages.last[:content] << " provider-specific mutation"
        passed_messages << { role: "assistant", content: "partial provider output" }
        Master::Result.err("upstream unavailable", category: :provider_error)
      else
        Master::Result.ok("answer from #{model}")
      end
    end

    agent = Master::Review::Agent.allocate
    agent.instance_variable_set(:@dispatcher, door)
    agent.instance_variable_set(:@bus, nil)
    agent.define_singleton_method(:routed_models) { ["primary:model"] }
    agent.define_singleton_method(:apply_reasoning_mode) { |prompt| prompt }
    agent.define_singleton_method(:single_call_fallback_models) do
      %w[openrouter/flaky grok-cli:live]
    end
    agent.define_singleton_method(:record_single_call_substitution) do |_from, _to, result, **|
      result
    end
    agent.define_singleton_method(:record_causal_model_turn) { |**| }

    answer = Master::Io::LaneState.stub(:usable?, true) do
      agent.ask(
        "Continue the existing task with its prior findings.",
        context:,
        image:,
        temperature:,
      )
    end

    assert_equal "answer from grok-cli:live", answer
    assert_equal %w[primary:model openrouter/flaky grok-cli:live], calls.map { |call| call.fetch(:model) }
    calls.each do |call|
      assert_equal expected_messages, call.fetch(:messages), "every hop receives the original conversation"
      assert_nil call.fetch(:system)
      assert_equal false, call.fetch(:stream)
      assert_same image, call.fetch(:image)
      assert_equal temperature, call.fetch(:temperature)
    end
    assert_equal expected_context, context, "the caller's conversation remains unchanged"
  ensure
    skip_cache&.clear!
  end
end

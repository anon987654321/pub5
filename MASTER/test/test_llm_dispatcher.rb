# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/review/llm_dispatcher"
require "tmpdir"
require "digest"
require "json"
require "socket"

class TestLLMDispatcher < Minitest::Test
  def test_cli_lane_timeout_allows_failover_after_one_minute
    assert_equal 60, Master::Review::LLMDispatcher::CLI_LANE_TIMEOUT_S
  end

  # models.yml#tool_capable_prefixes answers what each adapter can carry, not
  # what each model can do. A lane outside it still gets tools, through the
  # emulated <tool_call> protocol in ReactLoop, which costs a round trip and
  # can be malformed. Six of the seven lanes at the head of the `primary` tier
  # sit there, the promoted session primary among them. Pin the partition so a
  # promotion moves a lane's protocol deliberately rather than by accident.
  def test_the_promoted_primary_runs_the_emulated_tool_protocol
    gate = Master::Review::LLMDispatcher::TOOL_CAPABLE_RE

    assert gate.match?("deepseek-flash"), "a direct API lane sends native tools"
    refute gate.match?("glm-5.3-flash"),
           "the session primary is emulated; add a prefix only when its adapter carries tools"
  end

  class FakeBus
    attr_reader :events

    def initialize
      @events = []
    end

    def publish(name, payload = nil, **kwargs)
      @events << [name, payload || kwargs]
    end
  end

  class FakeSession
    attr_accessor :topic, :messages
    attr_reader :costs

    def initialize
      @costs = []
      @messages = []
    end

    def record_cost(amount, model:, tokens:, approximate: false)
      @costs << { amount:, model:, tokens:, approximate: }
    end
  end

  # RubyLLM 2.1 separates regular input from cache reads and writes.
  Usage = Struct.new(:input, :output, :cache_read, :cache_write)
  UsageWithDetails = Struct.new(
    :input, :output, :cache_read, :cache_write, :cache_write_by_ttl, :server_tool_use, :reported_cost
  )
  CacheWriteCost = Struct.new(:cache_write)
  ReplyWithUsage = Struct.new(:tokens)
  ReplyWithContent = Struct.new(:content)
  ReplyWithCost = Struct.new(:tokens, :cost, :content)

  # A lane that keeps failing — quota out, a hung binary, a local model timing
  # out — must stop being asked rather than walked again for every rule.
  def test_the_door_stops_asking_once_a_lane_stops_answering
    dispatcher, = build_dispatcher
    door = Master::Io::LaneSilence
    door.record(true, "any-model")

    refute door.silent?("any-model"), "silent before anything failed"
    (door::SILENT_AFTER - 1).times { door.record(false, "any-model", reason: "agy: quota reached") }
    refute door.silent?("any-model"), "tripped early"
    assert door.record(false, "any-model", reason: "agy: quota reached"), "the last failure must report the trip"
    assert door.silent?("any-model")

    refused = dispatcher.send(:refusal_before_send, "any-model:x")
    assert_predicate refused, :err?
    assert_equal :no_api_key, refused.category
    assert_match(/no any-model answer.*last: agy: quota reached/, refused.message)

    door.record(true, "any-model")
    refute door.silent?("any-model"), "one answer must clear it without a restart"
  ensure
    Master::Io::LaneSilence.record(true, "any-model")
  end

  # One lane's spent quota must not make the shared door refuse another lane
  # that still answers.
  def test_a_spent_lane_does_not_silence_the_others
    door = Master::Io::LaneSilence
    door::SILENT_AFTER.times { door.record(false, "agy", reason: "Individual quota reached") }

    assert door.silent?("agy")
    refute door.silent?("grok-cli"), "one lane's quota must not silence another"
    assert_equal "grok-cli", door.lane_of("grok-cli:auto")
  ensure
    door.record(true, "agy")
  end
  def test_preflight_error_event_redacts_raw_exception_text
    dispatcher, _session, bus = build_dispatcher
    private_error = "preflight failed at https://private.example/?token=preflight-secret"
    router = Object.new
    router.define_singleton_method(:unreachable_reason) { |_model, wait: false| raise IOError, private_error }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:forced_lane_unavailable, "ollama:qwen3:8b")

    assert_nil result, "the preflight fallback policy remains unchanged"
    _name, payload = bus.events.find { |name, _| name == "llm:preflight_error" }
    assert_equal "ollama:qwen3:8b", payload[:model]
    assert_equal "IOError", payload[:error_class]
    assert_equal Digest::SHA256.hexdigest(private_error), payload[:error_digest]
    assert_equal private_error.bytesize, payload[:error_bytes]
    refute payload.key?(:error)
    refute_includes bus.events.inspect, private_error
  end

  def test_provider_outcome_event_redacts_raw_error_text
    dispatcher, _session, bus = build_dispatcher
    private_error = "auth failed at https://private.example/?token=not-for-logs"

    dispatcher.send(
      :record_provider_outcome, "provider-a", :provider_error, error: private_error
    )

    _name, payload = bus.events.find { |name, _| name == "llm:provider_outcome" }
    assert_equal Digest::SHA256.hexdigest(private_error), payload[:error_digest]
    assert_equal private_error.bytesize, payload[:error_bytes]
    refute payload.key?(:error)
    refute_includes bus.events.inspect, private_error
  end

  def test_record_usage_publishes_cost_transparency_line
    dispatcher, session, bus = build_dispatcher
    reply = ReplyWithUsage.new(Usage.new(100, 50, 20, 10))

    dispatcher.send(:record_usage, reply, "test-model")

    event = bus.events.find { |name, _payload| name == "llm:cost" }
    assert_equal "test-model", event.last[:model]
    assert_equal 180, event.last[:tokens]
    assert_equal 0.002468, event.last[:cost]
    assert_match(/\A\[~\$0\.0025, 180 tokens\]\z/, event.last[:line])
    assert_equal event.last[:line], bus.events.find { |name, _| name == "llm:transparency" }.last[:line]
    complete = bus.events.find { |name, _payload| name == "llm:call_complete" }
    assert_equal 130, complete.last[:tokens_in]
    assert_equal 50, complete.last[:tokens_out]
    assert_equal true, complete.last[:cache_hit]
    assert_equal event.last[:cost], complete.last[:cost_usd]
    assert_equal 1, session.costs.size
  end

  def test_provider_reported_cost_overrides_estimate_and_preserves_reported_zero
    [0.001234, 0.0].each do |reported_cost|
      dispatcher, session, bus = build_dispatcher
      usage = UsageWithDetails.new(100, 50, 20, 10, nil, nil, reported_cost)

      dispatcher.send(:record_usage, ReplyWithUsage.new(usage), "test-model")

      event = bus.events.find { |name, _payload| name == "llm:cost" }
      assert_equal reported_cost, event.last[:cost]
      assert_equal 180, event.last[:tokens]
      refute event.last[:approximate]
      assert_equal reported_cost, session.costs.last[:amount]
    end
  end

  def test_cache_write_lifetime_uses_ruby_llm_priced_component
    dispatcher, session, bus = build_dispatcher
    usage = UsageWithDetails.new(100, 50, 0, 10, { "5m" => 10 }, nil, nil)
    reply = ReplyWithCost.new(usage, CacheWriteCost.new(0.000099), "reply")

    dispatcher.send(:record_usage, reply, "test-model")

    event = bus.events.find { |name, _payload| name == "llm:cost" }
    assert_equal 160, event.last[:tokens]
    assert_equal 0.002349, event.last[:cost]
    assert_equal true, event.last[:approximate], "unknown model pricing remains approximate"
    assert_equal 160, session.costs.last[:tokens]
  end

  def test_record_usage_estimates_cost_when_provider_omits_usage
    dispatcher, _session, bus = build_dispatcher
    reply = ReplyWithContent.new("abcd" * 250)

    dispatcher.send(:record_usage, reply, "fallback-model")

    event = bus.events.find { |name, _payload| name == "llm:cost" }
    assert_equal true, event.last[:estimated]
    assert_equal 250, event.last[:tokens]
    assert_equal "[~$0.0038, 250 tokens]", event.last[:line]
    complete = bus.events.find { |name, _payload| name == "llm:call_complete" }
    assert_equal 250, complete.last[:tokens_in]
    assert_equal 0, complete.last[:tokens_out]
    assert_equal false, complete.last[:cache_hit]
  end

  def test_estimated_cli_usage_reports_input_and_output_tokens_separately
    dispatcher, session, bus = build_dispatcher
    prompt = "p" * 400
    reply = "r" * 80

    dispatcher.send(:record_estimated_cli_usage, model: "grok-cli:auto", prompt:, reply:)

    cost = bus.events.find { |name, _payload| name == "llm:cost" }.last
    complete = bus.events.find { |name, _payload| name == "llm:call_complete" }.last
    assert_equal 120, cost[:tokens]
    assert_equal 100, complete[:tokens_in]
    assert_equal 20, complete[:tokens_out]
    assert_equal true, complete[:estimated]
    assert_equal 120, session.costs.last[:tokens]
  end

  def test_active_file_types_collects_extensions_from_session_context
    dispatcher, session, _bus = build_dispatcher
    session.topic = "editing MASTER/law/javascript.rb and config/routes.json"
    session.messages << { content: "also touch RAILS/brgen/app/jobs/postpro_job.rb" }

    assert_equal [".json", ".rb"], dispatcher.send(:active_file_types).sort
  end

  def test_tool_availability_respects_file_types_metadata
    dispatcher, session, _bus = build_dispatcher
    session.topic = "editing config/routes.json"

    assert dispatcher.send(:tool_available_for_context?, {})
    assert dispatcher.send(:tool_available_for_context?, { "file_types" => [".json"] })
    refute dispatcher.send(:tool_available_for_context?, { "file_types" => [".rb"] })
  end

  def test_cache_key_differs_by_system_prompt
    dispatcher, = build_dispatcher

    # Enhance#enhance calls ask_once(msg, system: ENHANCE_SYSTEM) with the raw
    # user message; the real turn sends the same text under the persona system
    # prompt. A key built without the system prompt would serve one the other's
    # cached completion.
    key_enhance = dispatcher.send(:cache_key_for, "tell me a short joke", [], "some-model", "you are a message clarity editor")
    key_turn    = dispatcher.send(:cache_key_for, "tell me a short joke", [], "some-model", "you are MASTER, a constitutional coding agent")

    refute_equal key_enhance, key_turn, "different system prompts must not collide on the same cache key"
  end

  def test_cache_key_stable_without_system_prompt
    dispatcher, = build_dispatcher

    k1 = dispatcher.send(:cache_key_for, "hello", [], "some-model")
    k2 = dispatcher.send(:cache_key_for, "hello", [], "some-model")

    assert_equal k1, k2, "identical inputs must still produce a deterministic key"
    assert_equal 64, k1.length, "SHA256 hex is 64 chars"
  end

  # A billing or rate-limit refusal cannot succeed on an in-place retry, and
  # :llm_call_failure is not in fallback_policy.on, so these must classify as
  # :budget and :rate_limit to make the chain walk on.
  def test_billing_and_rate_errors_classify_as_failover_categories
    dispatcher, = build_dispatcher

    assert dispatcher.send(:billing_error?, StandardError.new("Insufficient credits. Add more using https://openrouter.ai"))
    assert dispatcher.send(:billing_error?, StandardError.new("402 Payment Required"))
    past_due = StandardError.new("payment is past due")
    assert dispatcher.send(:billing_error?, past_due)
    assert_equal :budget, dispatcher.send(:classified_call_failure, past_due).category
    refute dispatcher.send(:billing_error?, StandardError.new("connection reset"))

    assert dispatcher.send(:rate_limit_error?, StandardError.new("Rate limit exceeded: free-models-per-min"))
    assert dispatcher.send(:rate_limit_error?, StandardError.new("HTTP 429 Too Many Requests"))
    refute dispatcher.send(:rate_limit_error?, StandardError.new("connection reset"))
  end

  # The breaker turns a resolver failure into :provider_error; an unreachable
  # lane (no network, a refused connection, a local daemon that is down) is
  # :offline, and the failover chain decides whether another lane answers.
  def test_a_network_failure_classifies_as_offline
    dispatcher, = build_dispatcher
    dns = Master::Result.err("Failed to open TCP connection to openrouter.ai:443 (getaddrinfo: nodename nor servname provided, or not known)",
                             category: :provider_error)
    refused = Master::Result.err("Failed to open TCP connection to openrouter.ai:443 (Connection refused)", category: :provider_error)
    local = Master::Result.err("ollama unreachable at http://gpu.lan:11434: getaddrinfo failed", category: :provider_error)

    assert_equal :offline, dispatcher.send(:reclassify_provider_error, dns).category
    assert_equal :offline, dispatcher.send(:reclassify_provider_error, refused).category
    assert_equal :offline, dispatcher.send(:reclassify_provider_error, local).category
    assert_equal :offline, dispatcher.send(:classified_call_failure, SocketError.new("Network is unreachable")).category
  end

  def test_a_provider_login_refusal_is_permanent_and_does_not_read_like_a_transient_5xx
    dispatcher, = build_dispatcher
    result = Master::Result.err("google: User not found.", category: :provider_error)

    classified = dispatcher.send(:reclassify_provider_error, result)

    assert_equal :auth_error, classified.category
    assert classified.permanent?
    refute classified.retriable?
  end

  def test_provider_quota_vocabulary_is_a_budget_not_a_retriable_call_failure
    dispatcher, = build_dispatcher
    messages = [
      "RESOURCE_EXHAUSTED",
      "provider quota exhausted",
      "out of quota for this model",
    ]

    messages.each do |message|
      rescued = dispatcher.send(:classified_call_failure, StandardError.new(message))
      breaker = dispatcher.send(
        :reclassify_provider_error,
        Master::Result.err(message, category: :provider_error),
      )

      assert_equal :budget, rescued.category, message
      assert_equal :budget, breaker.category, message
      assert rescued.permanent?, message
      assert breaker.permanent?, message
    end
  end

  def test_empty_successes_become_llm_failures_unless_stream_bytes_were_delivered
    dispatcher, = build_dispatcher
    empty = dispatcher.send(:classify_empty_reply, Master::Result.ok(" \n"), streamed_bytes: 0)
    assert_equal :llm_failure, empty.category
    assert_includes empty.message, "empty reply"

    streamed = dispatcher.send(:classify_empty_reply, Master::Result.ok(""), streamed_bytes: 12)
    assert streamed.ok?
  end

  def test_react_protocol_failures_record_provider_answers_without_hiding_them
    dispatcher, = build_dispatcher
    lane_results = []
    provider_results = []
    dispatcher.define_singleton_method(:note_lane_silence) do |result, _model|
      lane_results << result
    end
    dispatcher.define_singleton_method(:record_provider_result) do |model:, result:, started:|
      provider_results << { model:, result:, started: }
    end

    failure = Master::Result.err(
      "react: malformed tool-call response; no tool was executed",
      category: :llm_failure
    )
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    settled = dispatcher.send(:settle, failure, "gateway:glm-5.3", started)

    assert_same failure, settled, "the protocol failure must still reach the caller"
    assert_equal 1, lane_results.size
    assert_predicate lane_results.first, :ok?, "the answering provider must clear lane silence"
    assert_equal 1, provider_results.size
    assert_equal "gateway:glm-5.3", provider_results.first.fetch(:model)
    assert_predicate provider_results.first.fetch(:result),
                     :ok?, "provider quota, latency and router accounting must see the answered call"
  end

  def test_ruby_llm_typed_errors_map_to_master_failover_categories
    dispatcher, = build_dispatcher
    cases = [
      [RubyLLM::PaymentRequiredError.new("payment required"), :budget],
      [RubyLLM::RateLimitError.new("provider rejected the request"), :rate_limit],
      [RubyLLM::OverloadedError.new("capacity reached"), :rate_limit],
      [RubyLLM::BadRequestError.new("invalid payload"), :invalid_request],
      [RubyLLM::ContextLengthExceededError.new("context too long"), :invalid_request],
      [RubyLLM::UnsupportedAttachmentError.new("unsupported media"), :invalid_request],
      [RubyLLM::ModelNotFoundError.new("unknown model"), :model_missing],
      [RubyLLM::ServerError.new("upstream failure"), :provider_error],
      [RubyLLM::ServiceUnavailableError.new("temporarily unavailable"), :provider_error],
    ]

    cases.each do |error, expected|
      result = dispatcher.send(:classified_call_failure, error)
      assert_equal expected, result.category, error.class.name
    end
  end

  def test_ruby_llm_auth_errors_distinguish_missing_keys_from_rejected_keys
    dispatcher, = build_dispatcher
    error = RubyLLM::UnauthorizedError.new("credentials rejected")

    with_key = Master.stub(:any_api_key_present?, true) do
      dispatcher.send(:classified_call_failure, error)
    end
    without_key = Master.stub(:any_api_key_present?, false) do
      dispatcher.send(:classified_call_failure, error)
    end

    assert_equal :auth_error, with_key.category
    assert_equal :no_api_key, without_key.category
  end

  def test_invalid_request_uses_a_declared_non_retriable_category
    dispatcher, = build_dispatcher

    result = dispatcher.send(:classified_call_failure, StandardError.new("invalid request: unsupported parameter"))

    assert_equal :invalid_request, result.category
    assert result.permanent?
    refute result.retriable?
  end

  def test_ollama_decision_only_models_are_skipped_without_chat_retries
    dispatcher, = build_dispatcher
    provider_error = Master::Result.err(
      "clef:27b is a decision model and only supports /v1/systemone",
      category: :provider_error,
    )

    result = dispatcher.send(
      :reclassify_provider_error,
      provider_error,
      model: "ollama_cloud:clef:27b",
    )

    assert_equal :invalid_request, result.category
    assert result.permanent?
    refute result.retriable?
  end

  def test_a_crashed_local_runner_is_classified_for_immediate_failover
    dispatcher, = build_dispatcher
    error = Master::Result.err(
      'ollama 500: {"error":"llama-server process has terminated: failed to create library"}',
      category: :provider_error,
    )

    assert_equal :provider_error, dispatcher.send(:reclassify_provider_error, error).category
    assert_equal :offline, dispatcher.send(
      :reclassify_provider_error, error, model: "ollama:gemma3:4b"
    ).category
  end

  def test_timeout_pipe_readers_are_silent_when_the_child_closes_first
    dispatcher, = build_dispatcher

    assert_raises(Timeout::Error) do
      _out, _err = capture_io do
        dispatcher.send(
          :capture3_with_timeout,
          0.05,
          RbConfig.ruby,
          "-e",
          "trap('TERM') { exit! }; sleep 2",
        )
      end
    end
  end

  def test_master_fault_still_closes_the_run_pulse_call
    dispatcher, _session, bus = build_dispatcher
    cache = Object.new
    cache.define_singleton_method(:fetch) { |*_args, &block| block.call }
    breaker = Object.new
    breaker.define_singleton_method(:call) { |_cost, &block| block.call }
    dispatcher.instance_variable_set(:@cache, cache)
    dispatcher.instance_variable_set(:@circuit_breaker, breaker)
    dispatcher.instance_variable_set(:@tools, [])
    dispatcher.define_singleton_method(:breaker_for) { |_model| breaker }
    dispatcher.define_singleton_method(:answering_model) { |model, _image| model }
    dispatcher.define_singleton_method(:local_only_refusal) { |_model, required: false| nil }
    dispatcher.define_singleton_method(:refusal_before_send) { |_model| nil }
    dispatcher.define_singleton_method(:estimate_cost) { |_prompt, _model| 0.0 }
    dispatcher.define_singleton_method(:send_llm_request) do |*_args, **_kwargs|
      Master::Result.err("MASTER fault", category: :crash)
    end

    result = dispatcher.send_with_cache(
      "test-provider:model", [{ role: "user", content: "hi" }], system: ""
    )

    assert_equal :crash, result.category
    assert bus.events.any? { |name, payload| name == "llm:send" && payload[:model] == "test-provider:model" }
    finished = bus.events.find { |name, payload| name == "llm:call_finished" && payload[:model] == "test-provider:model" }
    assert_equal :crash, finished.last[:status]
    assert_equal Digest::SHA256.hexdigest("MASTER fault"), finished.last[:error_digest]
    assert_equal "MASTER fault".bytesize, finished.last[:error_bytes]
    refute finished.last.key?(:error), "the completion event carries no raw exception text"
    refute bus.events.any? { |name, _payload| name == "llm:provider_outcome" },
           "MASTER faults must close the in-flight UI without penalizing provider health"
  end

  def test_dispatcher_setup_fault_does_not_penalize_selected_provider
    dispatcher, _session, bus = build_dispatcher
    dispatcher.define_singleton_method(:answering_model) { |model, _image| model }
    dispatcher.define_singleton_method(:local_only_refusal) { |_model, required: false| nil }
    dispatcher.define_singleton_method(:refusal_before_send) { |_model| nil }
    dispatcher.define_singleton_method(:breaker_for) { |_model| raise IOError, "cache plumbing failed" }

    result = dispatcher.send_with_cache(
      "test-provider:model", [{ role: "user", content: "hi" }], system: ""
    )

    assert_equal :crash, result.category
    assert_match(/MASTER fault: IOError: cache plumbing failed/, result.message)
    refute bus.events.any? { |name, _payload| name == "llm:provider_outcome" },
           "a dispatcher fault must not mark the selected provider unhealthy"
    finished = bus.events.find { |name, payload| name == "llm:call_finished" && payload[:model] == "test-provider:model" }
    assert_equal :crash, finished.last[:status]
    refute finished.last.key?(:error)
  end

  def test_post_settle_detail_fault_does_not_replace_a_provider_answer
    dispatcher, _session, bus = build_dispatcher
    cache = Object.new
    cache.define_singleton_method(:fetch) { |*_args, &block| block.call }
    breaker = Object.new
    breaker.define_singleton_method(:call) { |_cost, &block| block.call }
    dispatcher.instance_variable_set(:@cache, cache)
    dispatcher.instance_variable_set(:@circuit_breaker, breaker)
    dispatcher.instance_variable_set(:@tools, [])
    dispatcher.define_singleton_method(:breaker_for) { |_model| breaker }
    dispatcher.define_singleton_method(:answering_model) { |model, _image| model }
    dispatcher.define_singleton_method(:local_only_refusal) { |_model, required: false| nil }
    dispatcher.define_singleton_method(:refusal_before_send) { |_model| nil }
    dispatcher.define_singleton_method(:estimate_cost) { |_prompt, _model| 0.0 }
    dispatcher.define_singleton_method(:send_llm_request) { |*_args, **_kwargs| Master::Result.ok("answer") }
    dispatcher.define_singleton_method(:settle) do |result, model, _started, streamed_bytes:|
      bus.publish("llm:provider_outcome", model:, status: :success, latency_ms: 10)
      result
    end

    result = nil
    Master::Trace::Dmesg.stub(:detail_enabled?, true) do
      Master::Trace::Dmesg.stub(:detail, ->(*) { raise IOError, "detail write failed" }) do
        Master::Ground::Swallow.stub(:log, ->(*) {}) do
          result = dispatcher.send_with_cache(
            "test-provider:model", [{ role: "user", content: "hi" }], system: ""
          )
        end
      end
    end

    assert_equal "answer", result.value!
    assert bus.events.any? { |name, payload| name == "llm:provider_outcome" && payload[:status] == :success }
    finished = bus.events.find { |name, payload| name == "llm:call_finished" && payload[:model] == "test-provider:model" }
    refute finished.last.key?(:status), "a settled provider answer is not rewritten as a MASTER crash"
  end

  # Every LLM call in the tree passes through send_with_cache. With no provider
  # key every caller would fail slowly somewhere below it, one persona at a time,
  # so the refusal belongs at the door, before the breaker, the cache or the request.
  def test_no_provider_key_refuses_at_the_door
    dispatcher = Master::Review::LLMDispatcher.allocate
    result = Master.stub(:llm_reachable?, false) do
      dispatcher.send(:refusal_before_send, "any-model")
    end

    assert_predicate result, :err?
    assert_equal :no_api_key, result.category
  end

  def test_local_only_rejects_a_remote_model_before_send
    dispatcher = Master::Review::LLMDispatcher.allocate
    previous = ENV["MASTER_LOCAL_ONLY"]
    ENV["MASTER_LOCAL_ONLY"] = "1"

    result = dispatcher.send(:local_only_refusal, "anthropic/claude-sonnet-4")

    assert_instance_of Master::Result::Err, result
    assert_equal :offline, result.category
  ensure
    ENV["MASTER_LOCAL_ONLY"] = previous
  end

  # The CLI lanes' own words for a spent plan (2026-11-30 logs): unrecognised, a
  # /fix run kept retrying a spent claude-cli lane for four hours.
  def test_cli_lane_plan_limits_classify_as_billing
    dispatcher = Master::Review::LLMDispatcher.allocate
    spent = ["claude-cli: You've hit your 5-hour limit · resets 12:40am",
             "grok-cli: You've reached your free Grok Build usage limit"]

    spent.each { |said| assert dispatcher.send(:billing_error?, StandardError.new(said)), said }
  end

  # claude bills ANTHROPIC_API_KEY instead of the subscription when it inherits one,
  # which failed every /fix call on claude-cli (2026-11-30). The lane strips it.
  def test_a_cli_lane_strips_the_variables_it_declares_and_runs_from_a_neutral_directory
    dispatcher = Master::Review::LLMDispatcher.allocate
    lane = Master::Io::LaneSelection.config.dig("cli_lanes", "claude-cli")

    options = dispatcher.send(:cli_lane_options, lane)

    assert_equal Dir.tmpdir, options[:chdir]
    assert_nil options[:env].fetch("ANTHROPIC_API_KEY", :absent)
    assert_empty dispatcher.send(:cli_lane_options, { "binary" => "grok" })
  end

  def test_fix_lane_allowlist_rejects_an_unlisted_remote_model_before_send
    dispatcher = Master::Review::LLMDispatcher.allocate
    previous = ENV["MASTER_FIX_LANES"]
    ENV["MASTER_FIX_LANES"] = "codex-cli,grok-cli,claude,gateway"

    assert_nil dispatcher.send(:fix_lane_refusal, "codex-cli:auto")
    result = dispatcher.send(:fix_lane_refusal, "openrouter/x-ai/grok-4.3")

    assert_instance_of Master::Result::Err, result
    assert_equal :offline, result.category
  ensure
    previous.nil? ? ENV.delete("MASTER_FIX_LANES") : ENV["MASTER_FIX_LANES"] = previous
  end

  def test_private_dispatch_rejects_hosted_and_cloud_tagged_models
    dispatcher = Master::Review::LLMDispatcher.allocate
    dispatcher.define_singleton_method(:answering_model) { |*| flunk "private dispatch consulted the global pin" }
    messages = [{ role: "user", content: "source evidence" }]

    ["anthropic/claude-sonnet-4", "ollama:example:cloud", "local:example-cloud"].each do |model|
      result = dispatcher.send_with_cache(model, messages, local_only: true)

      assert result.err?
      assert_equal :offline, result.category
    end
  end

  def test_local_server_requires_a_loopback_url_before_constructing_the_request
    dispatcher = Master::Review::LLMDispatcher.allocate
    router = Object.new
    router.define_singleton_method(:local_server_for) { |*| "https://example.com/v1" }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:send_local_server, "local:model", [], sys: "source evidence")

    assert result.err?
    assert_equal :policy, result.category
  end

  # Two claude subprocesses at once, process-wide: four-way contention doubles
  # per-call latency and CLI calls die empty-stderr under it.
  def test_agy_model_predicate
    dispatcher, = build_dispatcher
    assert dispatcher.agy_model?("agy:auto")
    assert dispatcher.agy_model?("agy:gemini-2.5-pro")
    assert dispatcher.agy_model?("agy")
    refute dispatcher.agy_model?("grok-cli:auto")
    refute dispatcher.agy_model?("openai/gpt-4o")
  end

  def test_send_agy_cli_returns_timeout_error
    dispatcher, = build_dispatcher
    # Same as the claude timeout test: probe presence, measure the contract.
    dispatcher.define_singleton_method(:find_agy_bin) { "/usr/local/bin/agy" }
    def dispatcher.capture3_with_timeout(_timeout_s, *_args, **)
      raise Timeout::Error
    end
    result = dispatcher.send(:send_agy_cli, "auto", [{ role: "user", content: "hi" }], sys: nil)
    assert_instance_of Master::Result::Err, result
    assert_equal :timeout, result.category
    expected = Master::Review::LLMDispatcher.const_get(:AGY_CLI_TIMEOUT_S)
    assert_match(/timed out after #{expected}s/, result.message)
  end

  def test_send_agy_cli_rejects_empty_stdout_after_successful_exit
    dispatcher, = build_dispatcher
    dispatcher.define_singleton_method(:find_agy_bin) { "/usr/local/bin/agy" }
    ok_status = Struct.new(:success?).new(true)
    dispatcher.define_singleton_method(:capture3_with_timeout) { |*_args, **_kwargs| [" \n", "", ok_status] }

    result = dispatcher.send(:send_agy_cli, "auto", [{ role: "user", content: "hello" }], sys: nil)

    assert_instance_of Master::Result::Err, result
    assert_equal :provider_error, result.category
    assert_match(/without a reply/, result.message)
  end

  def test_send_agy_cli_success
    dispatcher, = build_dispatcher
    dispatcher.define_singleton_method(:find_agy_bin) { "/usr/local/bin/agy" }
    ok_status = Struct.new(:success?).new(true)
    captured_args = nil
    dispatcher.define_singleton_method(:capture3_with_timeout) do |_t, *args, **|
      captured_args = args
      ["AGY OUTPUT", "", ok_status]
    end
    result = dispatcher.send(:send_agy_cli, "gemini-2.5-pro", [{ role: "user", content: "hello" }], sys: "be helpful")
    assert_instance_of Master::Result::Ok, result
    assert_equal "AGY OUTPUT", result.value!
    assert_includes captured_args, "-p"
    assert_includes captured_args, "--model"
    assert_includes captured_args, "gemini-2.5-pro"
  end
  def test_agy_cli_timeout_reads_env_override
    dispatcher, = build_dispatcher
    old = ENV["MASTER_AGY_CLI_TIMEOUT"]
    ENV["MASTER_AGY_CLI_TIMEOUT"] = "15"
    assert_equal 15, dispatcher.send(:agy_cli_timeout_s)
  ensure
    old.nil? ? ENV.delete("MASTER_AGY_CLI_TIMEOUT") : ENV["MASTER_AGY_CLI_TIMEOUT"] = old
  end

  # The gem answers each tool call by asking again with no limit of its own.
  class FakeChat
    def after_message(&block) = @on_end = block
    def end_message(message) = @on_end.call(message)
  end

  ToolCallMessage = Struct.new(:tool_call?)

  def test_native_tool_calling_stops_after_react_max_steps_rounds
    dispatcher, = build_dispatcher
    chat = FakeChat.new
    dispatcher.send(:cap_tool_rounds, chat)
    limit = Master::Review::LLMDispatcher::REACT_MAX_STEPS

    limit.times { chat.end_message(ToolCallMessage.new(true)) }
    chat.end_message(ToolCallMessage.new(false))
    assert_raises(Master::Review::LLMDispatcher::RubyLLMSender::ToolRoundLimit) do
      chat.end_message(ToolCallMessage.new(true))
    end
  end
  def test_react_tool_metadata_uses_ruby_llm_declared_parameters
    dispatcher, = build_dispatcher

    signature = dispatcher.send(:param_signature, Master::Io::BrowserAgent.allocate)
    assert_equal "(action*, session, url, operation, selector, value, wait, links, max_pages)", signature

    wrapper = Master::Io::LLM::SearchKnowledge.new(Object.new)
    assert_equal({ query: "NRK" }, dispatcher.send(:heal_args, wrapper, { q: "NRK" }))
  end

  def test_react_wrappers_receive_keyword_arguments
    dispatcher, = build_dispatcher
    observed = {}
    cases = {
      Master::Io::WebFetch => { url: "https://nrk.no" },
      Master::Io::WebBrowse => { url: "https://nrk.no" },
      Master::Io::Shell => { command: "printf ok" },
    }

    cases.each do |tool_class, args|
      tool = tool_class.allocate
      tool.define_singleton_method(:call) do |**received|
        observed[tool_class] = received
        Master::Result.ok("called")
      end

      assert_equal "called", dispatcher.send(:invoke_react_tool, tool, args)
    end

    assert_equal "https://nrk.no", observed.fetch(Master::Io::WebFetch).fetch(:url)
    assert_equal "https://nrk.no", observed.fetch(Master::Io::WebBrowse).fetch(:url)
    assert_equal "printf ok", observed.fetch(Master::Io::Shell).fetch(:command)
  end

  # A :free id is absent from the registry, so it is zero only where the
  # provider catalog row itself says zero both ways.
  def test_a_free_model_costs_nothing_only_when_the_catalog_says_so
    dispatcher, = build_dispatcher
    flat = Master::Review::LLMDispatcher::COST_PER_TOKEN
    require "io/catalog_index"

    Master::Io::CatalogIndex.stub(:verified_free?, true) do
      assert_equal 0.0, dispatcher.send(:price_per_token, "vendor/unlisted-model:free", :output)
      assert_equal flat, dispatcher.send(:price_per_token, "vendor/unlisted-model", :output), "zero off the suffix alone"
    end
    Master::Io::CatalogIndex.stub(:verified_free?, false) do
      assert_equal flat, dispatcher.send(:price_per_token, "vendor/unlisted-model:free", :output)
    end
  end

  # The flat rate is a ceiling for a model the registry cannot price, and a
  # row billed at it says so; a priced model's row does not.
  def test_a_flat_rate_charge_is_marked_approximate_and_a_priced_one_is_not
    priced = Struct.new(:input, :output) { def price(direction) = public_send(direction) }.new(3.0, 15.0)
    unpriced, unpriced_session, unpriced_bus = build_dispatcher
    Master::Review::LLMDispatcher.stub(:model_info, nil) do
      unpriced.send(:record_usage, ReplyWithUsage.new(Usage.new(100, 50, 0, 0)), "vendor/unlisted-model")
    end
    billed, billed_session, billed_bus = build_dispatcher
    Master::Review::LLMDispatcher.stub(:model_info, priced) do
      billed.send(:record_usage, ReplyWithUsage.new(Usage.new(100, 50, 0, 0)), "anthropic/claude-sonnet")
    end

    assert unpriced_session.costs.last[:approximate]
    assert unpriced_bus.events.find { |name, _| name == "llm:cost" }.last[:approximate]
    refute billed_session.costs.last[:approximate]
    assert_match(/\A\[\$0\.00\d\d, 150 tokens\]\z/, billed_bus.events.find { |name, _| name == "llm:cost" }.last[:line])
  end

  # MASTER_MODEL rewrites the model at the door, so the answer carries the
  # model that was asked, not the one the caller named.
  def test_an_answer_names_the_model_the_door_actually_asked
    dispatcher, asked = recording_dispatcher
    saved = ENV["MASTER_MODEL"]
    ENV["MASTER_MODEL"] = "anthropic/claude-opus-5-5"
    assert_equal "anthropic/claude-opus-5-5", dispatcher.send(:answering_model, "routed-model", nil)
    if ENV["MASTER_LOCAL_ONLY"] == "1"
      result = dispatcher.send_with_cache("routed-model", [{ role: "user", content: "hi" }])
      assert_equal :offline, result.category
      assert_empty asked
      return
    end
    result = Master.stub(:llm_reachable?, true) do
      dispatcher.send_with_cache("routed-model", [{ role: "user", content: "hi" }])
    end

    assert_equal "hi", result.value!
    assert_equal ["anthropic/claude-opus-5-5"], asked
    assert_equal "anthropic/claude-opus-5-5", result.model
  ensure
    ENV["MASTER_MODEL"] = saved
  end

  # A pin is asked even when its lane is parked; only MASTER_MODEL_STRICT=0 lets it yield to the router.
  def test_a_pin_is_asked_even_when_its_lane_is_parked_unless_failover_is_asked_for
    dispatcher, asked = recording_dispatcher
    saved = %w[MASTER_MODEL MASTER_MODEL_STRICT].to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV["MASTER_MODEL"] = "anthropic/claude-opus-5-5"
    if ENV["MASTER_LOCAL_ONLY"] == "1"
      Master::Io::LaneState.stub(:usable?, false) do
        assert_equal "anthropic/claude-opus-5-5", dispatcher.send(:answering_model, "routed-model", nil)
        ENV["MASTER_MODEL_STRICT"] = "0"
        assert_equal "routed-model", dispatcher.send(:answering_model, "routed-model", nil)
      end
      assert_empty asked
      return
    end
    ask = -> { dispatcher.send_with_cache("routed-model", [{ role: "user", content: "hi" }]) }

    Master.stub(:llm_reachable?, true) do
      Master::Io::LaneState.stub(:usable?, false) do
        ask.call
        ENV["MASTER_MODEL_STRICT"] = "0"
        ask.call
      end
    end

    assert_equal ["anthropic/claude-opus-5-5", "routed-model"], asked
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  # A dispatcher whose network is a list of the models it was asked for.
  def recording_dispatcher
    dispatcher, = build_dispatcher
    asked = []
    breaker = Object.new
    breaker.define_singleton_method(:call) { |_cost, &blk| blk.call }
    cache = Object.new
    cache.define_singleton_method(:fetch) { |_key, _model, &blk| blk.call }

    dispatcher.instance_variable_set(:@cache, cache)
    dispatcher.define_singleton_method(:breaker_for) { |_model| breaker }
    dispatcher.define_singleton_method(:record_provider_result) { |**| nil }
    dispatcher.define_singleton_method(:send_llm_request) { |model, *, **| (asked << model) && Master::Result.ok("hi") }
    [dispatcher, asked]
  end

  def test_streaming_status_starts_on_the_first_nonempty_response_chunk
    dispatcher, = recording_dispatcher
    bus = dispatcher.instance_variable_get(:@bus)
    chunks = []
    first_tokens = []
    router = Object.new
    router.define_singleton_method(:record_first_token) do |model:, latency_ms:|
      first_tokens << [model, latency_ms]
    end
    dispatcher.instance_variable_set(:@model_router, router)
    dispatcher.define_singleton_method(:send_llm_request) do |_model, *_args, **_kwargs, &on_chunk|
      on_chunk.call("")
      on_chunk.call("hello")
      on_chunk.call(" world")
      Master::Result.ok("hello world")
    end

    result = Master.stub(:any_api_key_present?, true) do
      dispatcher.send_with_cache(
        "local:fixture-model", [{ role: "user", content: "hi" }], stream: true
      ) { |chunk| chunks << chunk }
    end

    assert_equal "hello world", result.value!
    assert_equal ["", "hello", " world"], chunks
    starts = bus.events.select { |name, _payload| name == "llm:stream_started" }
    assert_equal 1, starts.size
    assert_equal "local:fixture-model", starts.first.last[:model]
    assert_equal 1, first_tokens.size
    assert_equal "local:fixture-model", first_tokens.first.first
    assert_operator first_tokens.first.last, :>=, 0
  end

  def test_stream_progress_extends_the_idle_deadline_without_extending_a_silent_call
    dispatcher, = build_dispatcher
    dispatcher.instance_variable_set(:@availability, Struct.new(:dispatch_deadline_s).new(1))
    last_progress = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    result = dispatcher.send(
      :with_progress_deadline, "routed-model", stream: true, progress: -> { last_progress }
    ) do
      3.times do
        sleep 0.45
        last_progress = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      :completed
    end

    assert_equal :completed, result
  end

  def test_failed_stream_does_not_record_a_successful_first_token_sample
    dispatcher, = recording_dispatcher
    first_tokens = []
    router = Object.new
    router.define_singleton_method(:record_first_token) do |model:, latency_ms:|
      first_tokens << [model, latency_ms]
    end
    dispatcher.instance_variable_set(:@model_router, router)
    dispatcher.define_singleton_method(:send_llm_request) do |_model, *_args, **_kwargs, &on_chunk|
      on_chunk.call("partial")
      Master::Result.err("provider failed after partial output", category: :provider_error)
    end

    result = Master.stub(:any_api_key_present?, true) do
      dispatcher.send_with_cache(
        "local:fixture-model", [{ role: "user", content: "hi" }], stream: true
      ) { |_chunk| nil }
    end

    assert result.err?
    assert_empty first_tokens
  end

  def test_the_catalog_verifies_zero_from_the_providers_row_not_the_price_column
    require "io/catalog_index"
    Dir.mktmpdir do |dir|
      db = File.join(dir, "catalog.sqlite3")
      rows = [
        { id: "a/zero:free", price_prompt: 0.0, price_completion: 0.0, raw: { "pricing" => { "prompt" => "0", "completion" => "0" } } },
        { id: "b/unpriced:free", price_prompt: 0.0, price_completion: 0.0, raw: { "id" => "b/unpriced:free" } },
        { id: "c/paid:free", price_prompt: 0.000001, price_completion: 0.0, raw: { "pricing" => { "prompt" => "0.000001", "completion" => "0" } } },
      ]
      Master::Io::CatalogIndex.new(db_path: db).send(:replace_models, "openrouter", rows)

      assert Master::Io::CatalogIndex.verified_free?("a/zero:free", db_path: db)
      refute Master::Io::CatalogIndex.verified_free?("b/unpriced:free", db_path: db), "a missing price read as free"
      refute Master::Io::CatalogIndex.verified_free?("c/paid:free", db_path: db)
      refute Master::Io::CatalogIndex.verified_free?("a/zero:free", db_path: File.join(dir, "absent.sqlite3"))
      refute File.exist?(File.join(dir, "absent.sqlite3")), "a cost lookup created the catalog"
    end
  end

  # KeyRotator swaps the global key while rule groups run in threads; a chat
  # built before the swap keeps sending the key it started with.
  def test_a_chat_keeps_its_key_when_the_global_key_rotates
    dispatcher, = build_dispatcher
    saved = RubyLLM.config.openrouter_api_key
    openrouter_model = RubyLLM.models.all.find { |model| model.provider == "openrouter" }.id
    RubyLLM.config.openrouter_api_key = "key-before"
    chat = dispatcher.stub(:llm_tools, []) do
      dispatcher.stub(:build_final_system, []) do
        dispatcher.send(:build_chat_session, openrouter_model, [{ role: "user", content: "hi" }], sys: nil, image: nil)
      end
    end
    RubyLLM.config.openrouter_api_key = "key-after"

    assert_equal "key-before", chat.instance_variable_get(:@config).openrouter_api_key
  ensure
    RubyLLM.config.openrouter_api_key = saved
  end

  # A Claude lane splits the persona prompt so its static half is cached. The
  # split reads the persona from the proc, so it applies only when the prompt it
  # was handed is that persona; anything else, such as a swarm reviewer's JSON
  # verdict contract, goes to the model as given.
  def test_a_claude_lane_sends_the_system_prompt_it_was_handed
    dispatcher, = build_dispatcher
    dispatcher.instance_variable_set(:@system_prompt_proc, -> { { static: "PERSONA", dynamic: "TURN" } })

    role = dispatcher.send(:build_final_system, "anthropic/claude-sonnet-4", "LAW\n\nanswer in JSON")
    persona = dispatcher.send(:build_final_system, "anthropic/claude-sonnet-4", "PERSONA\n\nTURN")

    assert_equal ["LAW\n\nanswer in JSON"], role.map { |block| block[:text] }
    assert_equal %w[PERSONA TURN], persona.map { |block| block[:text] }
  end

  # A CLI lane without its binary must refuse permanently: a retriable ENOENT
  # would make a chain sleep through backoff on it once per file of a scan.
  def test_a_reasoning_replys_working_stays_out_of_its_answer
    dispatcher, = build_dispatcher
    thinking = Struct.new(:text).new("the user asked who I am, so I introduce myself")
    reply = Struct.new(:content, :thinking).new("Hei! Jeg er MASTER.", thinking)

    assert_equal "Hei! Jeg er MASTER.", dispatcher.send(:extract_response, reply)
  end

  # With nothing else to say, the working is the only answer there is.
  def test_a_reply_that_is_only_working_answers_with_it
    dispatcher, = build_dispatcher
    thinking = Struct.new(:text).new("still deciding")
    reply = Struct.new(:content, :thinking).new("", thinking)

    assert_equal "still deciding", dispatcher.send(:extract_response, reply)
  end

  # A schema-bound reply arrives parsed, and Hash#to_s is Ruby's inspect, which
  # the fold's parser cannot read as a JSON object.
  def test_a_parsed_schema_reply_goes_back_out_as_json
    dispatcher, = build_dispatcher
    reply = Struct.new(:content).new({ "verb" => "note", "why" => "look first", "args" => {} })

    text = dispatcher.send(:extract_response, reply)

    assert_equal "note", JSON.parse(text)["verb"]
  end

  # codex takes its prompt on stdin and writes the answer to a file; a lane
  # whose model is auto passes no model flag, so the CLI keeps its own default.
  def test_a_cli_lane_asks_on_stdin_and_reads_the_reply_file
    dispatcher, = build_dispatcher
    seen = {}
    dispatcher.define_singleton_method(:capture3_with_timeout) do |_t, *args, stdin_data: nil, on_stdout:|
      seen.replace(args:, stdin: stdin_data)
      on_stdout.call("progress chatter")
      File.write(args[args.index("--output-last-message") + 1], "pong\n")
      ["progress chatter", "", Struct.new(:success?).new(true)]
    end

    result = dispatcher.send(:send_cli_lane, cli_input(sys: "LAW"))

    assert_equal "pong", result.value!
    assert_includes seen[:stdin], "LAW\n\n---\n\nping"
    refute_includes seen[:args], "--model"
  end

  def test_a_cli_output_handler_emits_one_liveness_event
    dispatcher, _session, bus = build_dispatcher

    request = cli_request
    handler = dispatcher.send(:cli_output_handler, request)
    handler.call("first")
    handler.call("second")

    events = bus.events.to_h
    assert_equal "codex-cli", events.fetch("llm:cli_output")[:lane]
    assert_equal "first".bytesize, events.fetch("llm:cli_output")[:bytes]
  end

  def test_a_cli_json_stream_releases_completed_assistant_messages
    stream = Master::Review::LLMDispatcher::CliSender::CliJsonStream.new
    event = { "type" => "item.completed", "item" => { "type" => "agent_message", "text" => "ready" } }.to_json

    assert_empty stream.feed(event[0, 20])
    assert_equal ["ready"], stream.feed(event[20..] + "\n")
    assert_empty stream.feed('{"type":"item.completed","item":{"type":"command_execution"}}' + "\n")
  end

  def test_a_cli_output_handler_streams_completed_codex_messages
    dispatcher, = build_dispatcher
    received = []
    request = cli_request(stream: true, on_text: ->(text) { received << text })
    handler = dispatcher.send(:cli_output_handler, request)
    event = { "type" => "item.completed", "item" => { "type" => "agent_message", "text" => "live" } }.to_json

    handler.call(event + "\n")

    assert_equal ["live"], received
  end

  # A lane declares its own cap in models.yml; one that declares none keeps the 60s
  # that bounds a silent CLI, so codex still fails over promptly and grok gets room.
  def test_a_cli_lane_declares_its_own_timeout
    dispatcher, = build_dispatcher
    seen = {}
    dispatcher.define_singleton_method(:capture3_with_timeout) do |timeout_s, *_args, **_k|
      seen[File.basename(_args.first)] = timeout_s
      ["pong", "", Struct.new(:success?).new(true)]
    end

    %w[grok-cli:auto codex-cli:auto].each do |lane|
      dispatcher.send(:send_cli_lane, cli_input(model: lane))
    end

    assert_equal 180, seen.fetch("grok")
    assert_equal Master::Review::LLMDispatcher::CLI_LANE_TIMEOUT_S, seen.fetch("codex")
  end

  # A spent plan is a spent balance to the chain: it walks on rather than
  # retrying codex until tomorrow.
  def test_a_spent_cli_plan_reads_as_budget
    dispatcher, = build_dispatcher
    failed = Struct.new(:success?, :exitstatus).new(false, 1)
    dispatcher.define_singleton_method(:capture3_with_timeout) do |*_a, **_k|
      ["", "ERROR: You've hit your usage limit. Upgrade to Plus to continue using Codex", failed]
    end

    result = dispatcher.send(:send_cli_lane, cli_input)

    assert_equal :budget, dispatcher.send(:reclassify_provider_error, result).category
    assert_match(/usage limit/, result.message)
    assert dispatcher.send(:rate_limit_error?, StandardError.new("Upstream error from Nvidia: Service temporarily overloaded"))
  end

  def test_a_local_server_answers_through_the_openai_chat_call
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      length = 0
      while (line = socket.gets.to_s.strip) != ""
        length = line.split(":").last.to_i if line.downcase.start_with?("content-length")
      end
      request = JSON.parse(socket.read(length))
      body = JSON.generate("choices" => [{ "message" => { "content" => "hello from #{request['model']}" } }])
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    dispatcher, = build_dispatcher
    base = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = Object.new
    router.define_singleton_method(:local_server_for) { |_id| base }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:send_local_server, "local:Qwen/Qwen3-4B", [{ role: "user", content: "hi" }], sys: nil)

    assert_equal "hello from Qwen/Qwen3-4B", result.value!
  ensure
    thread&.kill
    server&.close
  end

  # A hosted endpoint is asked for the model without its lane prefix, with its
  # key as a Bearer token; a keyless endpoint sends no Authorization at all.
  def test_a_hosted_endpoint_answers_with_its_key_and_the_bare_model_name
    seen = {}
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      length = 0
      while (line = socket.gets.to_s.strip) != ""
        length = line.split(":").last.to_i if line.downcase.start_with?("content-length")
        seen[:auth] = line if line.downcase.start_with?("authorization")
      end
      request = JSON.parse(socket.read(length))
      body = JSON.generate("choices" => [{ "message" => { "content" => "hello from #{request['model']}" } }])
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    dispatcher, = build_dispatcher
    endpoint = { base: "http://127.0.0.1:#{server.addr[1]}/v1", key: "sk-free", max_concurrency: 1, quota_bucket: "dispatcher-hosted-test" }
    router = Object.new
    router.define_singleton_method(:hosted_endpoint_for) { |id| endpoint if id.start_with?("freehost:") }
    dispatcher.instance_variable_set(:@model_router, router)

    assert dispatcher.send(:hosted_lane?, "freehost:GLM-5.3-Flash")
    refute dispatcher.send(:hosted_lane?, "gpt-4o")
    result = dispatcher.send(:send_hosted, "freehost:GLM-5.3-Flash", [{ role: "user", content: "hi" }], sys: nil)

    assert_equal "hello from GLM-5.3-Flash", result.value!
    assert_equal "Authorization: Bearer sk-free", seen[:auth]
  ensure
    thread&.kill
    server&.close
  end

  def test_an_http_lane_names_auth_budget_and_rate_limit_categories
    dispatcher, = build_dispatcher
    response_class = Struct.new(:code, :body, :fields) do
      def get_fields(name)
        fields[name]
      end
    end
    response = ->(code, fields = {}) { response_class.new(code, "no", fields) }

    assert_equal :no_api_key, dispatcher.send(:http_lane_error, "replicate", response.call("401")).category
    assert_equal :budget, dispatcher.send(:http_lane_error, "replicate", response.call("402")).category
    assert_equal :provider_error, dispatcher.send(:http_lane_error, "replicate", response.call("503")).category

    limited = dispatcher.send(:http_lane_error, "freehost", response.call("429", "Retry-After" => ["30"]))
    assert_equal :rate_limit, limited.category
    assert_match(/Retry-After: 30/, limited.message)
  end

  def test_web_chat_process_timeout_reaches_dispatcher_as_timeout
    dispatcher, = build_dispatcher
    error_class = Class.new(StandardError)
    error_class.define_singleton_method(:name) { "Ferrum::ProcessTimeoutError" }
    error = error_class.new("Browser did not produce websocket url within 45 seconds")
    messages = [{ role: "user", content: "hello" }]

    Master::Io::WebChat.stub(:call, ->(**_kwargs) { raise error }) do
      result = dispatcher.send(:send_web_chat, "chatgpt", messages, sys: nil)
      assert_equal :timeout, result.category
    end
  end

  def test_web_chat_dispatch_preserves_non_retryable_profile_failures
    dispatcher, = build_dispatcher
    messages = [{ role: "user", content: "hello" }]

    Master::Io::WebChat.stub(
      :call, ->(**_kwargs) { raise Master::Io::WebChat::ProviderError, "grok: input not found (login required)" }
    ) do
      result = dispatcher.send(:send_web_chat, "grok", messages, sys: nil)
      assert_equal :auth_error, result.category
    end

    Master::Io::WebChat.stub(:call, ->(**_kwargs) { raise StandardError, "temporary upstream 503" }) do
      result = dispatcher.send(:send_web_chat, "grok", messages, sys: nil)
      assert_equal :provider_error, result.category
    end
  end

  private

  def cli_request(stream: false, on_text: nil)
    Master::Review::LLMDispatcher::CliSender::CliRequest.new(
      name: "codex-cli", model: "auto", prompt: "ping", reply_path: "/tmp/reply", timeout_s: 60, stream:, on_text:
    )
  end

  def cli_input(model: "codex-cli:auto", sys: nil, stream: false, on_text: nil)
    Master::Review::LLMDispatcher::CliSender::CliInput.new(
      selected_model: model, messages: [{ role: "user", content: "ping" }], sys:, stream:, on_text:
    )
  end

  # Reads a whole HTTP request, body included: a fake server that closes with
  # unread bytes queued makes the kernel reset the connection (ECONNRESET).
  def read_request(socket)
    length = 0
    while (line = socket.gets.to_s.strip) != ""
      length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
    end
    socket.read(length) if length.positive?
  end

  def build_dispatcher
    dispatcher = Master::Review::LLMDispatcher.allocate
    session = FakeSession.new
    bus = FakeBus.new
    dispatcher.instance_variable_set(:@session, session)
    dispatcher.instance_variable_set(:@bus, bus)
    dispatcher.instance_variable_set(:@availability, Master::CLI::Routing::AvailabilityPolicy.new(config: {}))
    [dispatcher, session, bus]
  end

  public

  def test_free_only_never_attaches_a_hosted_provider_key_at_send_time
    old = ENV["MASTER_FREE_ONLY"]
    dispatcher, = build_dispatcher
    sent = []
    router = Object.new
    router.define_singleton_method(:hosted_endpoint_for) do |_model|
      { base: "https://provider.example/v1", key: "endpoint-secret", posture: :unknown }
    end
    dispatcher.instance_variable_set(:@model_router, router)
    dispatcher.define_singleton_method(:refuses_sensitive?) { |_endpoint, _sensitivity| false }
    dispatcher.define_singleton_method(:fit_to_window) { |_model, messages| messages }
    dispatcher.define_singleton_method(:openai_chat) do |base, model, messages, **kwargs|
      sent << { base:, model:, headers: kwargs.fetch(:headers) }
      Master::Result.ok("ok")
    end

    ENV["MASTER_FREE_ONLY"] = "1"
    rotator = Master::Io::KeyRotator
    rotator.stub(:active_key_for, "rotated-secret") do
      dispatcher.send(:send_hosted, "test-provider:model-a", [{ role: "user", content: "hi" }], sys: nil)
    end

    assert_equal "https://provider.example/v1", sent.fetch(0).fetch(:base)
    assert_equal "model-a", sent.fetch(0).fetch(:model)
    assert_empty sent.fetch(0).fetch(:headers)
  ensure
    old.nil? ? ENV.delete("MASTER_FREE_ONLY") : ENV["MASTER_FREE_ONLY"] = old
  end

  def test_oxllm_affinity_header_is_stable_and_gateway_only
    old = ENV.values_at("MASTER_GATEWAY_MODE", "MASTER_FREE_ONLY")
    ENV["MASTER_GATEWAY_MODE"] = "oxllm"
    ENV["MASTER_FREE_ONLY"] = "1"
    Dir.mktmpdir do |dir|
      dispatcher, = build_dispatcher
      session = Master::Trace::Session.new(root: dir)
      dispatcher.instance_variable_set(:@session, session)
      router = Object.new
      router.define_singleton_method(:hosted_endpoint_for) do |model|
        base = model.start_with?("gateway:") ? "http://127.0.0.1:8080/v1" : "https://provider.example/v1"
        { base:, key: nil, posture: :unknown }
      end
      dispatcher.instance_variable_set(:@model_router, router)
      dispatcher.define_singleton_method(:fit_to_window) { |_model, messages| messages }
      sent = []
      dispatcher.define_singleton_method(:openai_chat) do |*args, **kwargs|
        sent << kwargs.fetch(:headers)
        Master::Result.ok("ok")
      end
      %w[gateway:basic gateway:strong other:model].each do |model|
        dispatcher.send(:send_hosted, model, [], sys: nil)
      end
      assert_equal({ "X-Session-Id" => session.gateway_affinity_id }, sent.fetch(0))
      assert_equal sent.fetch(0), sent.fetch(1)
      assert_empty sent.fetch(2)
    end
  ensure
    %w[MASTER_GATEWAY_MODE MASTER_FREE_ONLY].zip(old).each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
  end

  def test_false_free_only_value_keeps_the_hosted_key_at_send_time
    old = ENV["MASTER_FREE_ONLY"]
    ENV["MASTER_FREE_ONLY"] = "0"
    dispatcher, = build_dispatcher
    sent = []
    router = Object.new
    router.define_singleton_method(:hosted_endpoint_for) do |_model|
      { base: "https://provider.example/v1", key: "endpoint-secret", posture: :unknown }
    end
    dispatcher.instance_variable_set(:@model_router, router)
    dispatcher.define_singleton_method(:refuses_sensitive?) { |_endpoint, _sensitivity| false }
    dispatcher.define_singleton_method(:fit_to_window) { |_model, messages| messages }
    dispatcher.define_singleton_method(:openai_chat) do |base, model, messages, **kwargs|
      sent << { base:, model:, headers: kwargs.fetch(:headers) }
      Master::Result.ok("ok")
    end

    Master::Io::KeyRotator.stub(:active_key_for, "rotated-secret") do
      dispatcher.send(:send_hosted, "test-provider:model-a", [{ role: "user", content: "hi" }], sys: nil)
    end

    assert_equal "Bearer rotated-secret", sent.fetch(0).fetch(:headers).fetch("Authorization")
  ensure
    old.nil? ? ENV.delete("MASTER_FREE_ONLY") : ENV["MASTER_FREE_ONLY"] = old
  end

  # A hosted lane answers as a stream: deltas arrive as SSE events and the
  # reader assembles them into one answer, skipping role-only and framing
  # events on the way.
  def test_the_lane_assembles_an_event_stream_into_one_answer
    server = TCPServer.new("127.0.0.1", 0)
    first_delta = Queue.new
    deltas = []
    thread = Thread.new do
      socket = server.accept
      read_request(socket)
      events = [
        'data: {"choices":[{"delta":{"content":"hello "}}]}', "",
        'data: {"choices":[{"delta":{"role":"assistant"}}]}', "",
        'data: {"choices":[{"delta":{"content":"world"}}]}', "",
        "data: [DONE]", "", "event: ping", 'data: {"choices":[{"delta":{"content":" ignored"}}]}', "",
      ]
      socket.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
      socket.print(events.take(2).join("\n") + "\n")
      Timeout.timeout(2) { first_delta.pop }
      socket.print(events.drop(2).join("\n") + "\n")
      socket.close
    end
    dispatcher, = build_dispatcher
    base = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = Object.new
    router.define_singleton_method(:local_server_for) { |_id| base }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:send_local_server, "local:Qwen/Qwen3-4B", [{ role: "user", content: "hi" }], sys: nil) do |delta|
      first_delta << true if deltas.empty?
      deltas << delta
    end

    assert_equal "hello world", result.value!
    assert_equal ["hello ", "world"], deltas
  ensure
    thread&.kill
    server&.close
  end

  # A lane that answers with a stream, then a keepalive ping carrying a
  # delta-shaped payload, must read its body exactly once. net/http rejects a
  # second read with "read_body called twice", and every streaming provider
  # answered that way, so the whole event-stream path failed as a provider
  # error. The ping's payload is not an answer either: SSE names it `ping`.
  def test_a_streamed_answer_is_read_once_and_a_ping_is_not_content
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      read_request(socket)
      events = [
        'data: {"choices":[{"delta":{"content":"real "}}]}', "",
        "event: ping", 'data: {"choices":[{"delta":{"content":"ignored"}}]}', "",
        'data: {"choices":[{"delta":{"content":"answer"}}]}', "",
        "data: [DONE]", "",
      ]
      socket.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
      socket.print(events.join("\n") + "\n")
      socket.close
    end
    dispatcher, = build_dispatcher
    base = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = Object.new
    router.define_singleton_method(:local_server_for) { |_id| base }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:send_local_server, "local:Qwen/Qwen3-4B", [{ role: "user", content: "hi" }], sys: nil)

    assert_equal "real answer", result.value!
  ensure
    thread&.kill
    server&.close
  end

  # A lane whose socket goes silent dies at the read-idle budget, not the
  # old total read budget: the failure names the silence, so the chain
  # parks that lane and moves on.
  def test_a_lane_that_goes_silent_dies_at_the_idle_budget
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      socket = server.accept
      socket.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n")
      socket.flush
      sleep 10 # never the rest: no terminator, no body, no close
    end
    dispatcher, = build_dispatcher
    dispatcher.define_singleton_method(:read_idle_timeout_s) { 0.2 }
    base = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = Object.new
    router.define_singleton_method(:local_server_for) { |_id| base }
    dispatcher.instance_variable_set(:@model_router, router)

    result = dispatcher.send(:send_local_server, "local:Qwen/Qwen3-4B", [{ role: "user", content: "hi" }], sys: nil)

    assert_equal :timeout, result.category
    assert_match(/went silent longer than/, result.message)
  ensure
    thread&.kill
    server&.close
  end

  # A dead handshake is the one lane failure that stays an exception: it
  # reaches the circuit breaker's accounting instead of coming back as an
  # answer-shaped error the breaker never penalizes.
  def test_a_dead_handshake_rises_to_the_circuit_breaker_not_the_lane
    dispatcher, = build_dispatcher
    http = Object.new
    %i[open_timeout= read_timeout= write_timeout=].each { |name| http.define_singleton_method(name) { |_seconds| nil } }
    http.define_singleton_method(:start) { raise Net::OpenTimeout, "execution expired" }
    http.define_singleton_method(:started?) { false }
    router = Object.new
    router.define_singleton_method(:local_server_for) { |_id| "http://127.0.0.1:9/v1" }
    dispatcher.instance_variable_set(:@model_router, router)

    Net::HTTP.stub(:new, http) do
      assert_raises(Net::OpenTimeout) do
        dispatcher.send(:send_local_server, "local:m", [{ role: "user", content: "hi" }], sys: nil)
      end
    end
  end

  # A hosted lane carries a vision ask as one trailing typed-part user row:
  # the primary image first, then its :extra list, matching the attachment
  # order RubyLLMSender and the CLI lane send.
  def test_send_hosted_threads_the_image_into_openai_chat
    dispatcher, = build_dispatcher
    router = Object.new
    router.define_singleton_method(:hosted_endpoint_for) do |_model|
      { base: "https://provider.example/v1", key: nil, posture: :unknown }
    end
    dispatcher.instance_variable_set(:@model_router, router)
    dispatcher.define_singleton_method(:refuses_sensitive?) { |_endpoint, _sensitivity| false }
    dispatcher.define_singleton_method(:fit_to_window) { |_model, messages| messages }
    seen = {}
    dispatcher.define_singleton_method(:openai_chat) do |_base, _model, _messages, **kwargs|
      seen[:image] = kwargs[:image]
      Master::Result.ok("ok")
    end

    image = { path: "/tmp/never-read.png", mime: "image/png", data: "ZmFrZQ==" }
    dispatcher.send(:send_hosted, "test-provider:model-a", [{ role: "user", content: "hi" }],
                    sys: nil, image:)

    assert_equal image, seen.fetch(:image)
  end

  def test_hosted_image_rows_replace_the_trailing_user_row_with_typed_parts
    dispatcher, = build_dispatcher
    Dir.mktmpdir do |dir|
      png = File.join(dir, "shot.png")
      File.binwrite(png, "PNGBYTES")
      rows = dispatcher.send(:with_hosted_image_rows,
                             [{ role: "system", content: "s" }, { role: "user", content: "look" }],
                             { path: png, mime: "image/png" })

      assert_equal 2, rows.size
      row = rows.last
      assert_equal "user", row.fetch(:role)
      parts = row.fetch(:content)
      assert_equal 2, parts.size
      assert_equal "image_url", parts.last.fetch(:type)
      url = parts.last.fetch(:image_url).fetch(:url)
      assert_equal "data:image/png;base64,#{[ "PNGBYTES" ].pack("m0")}", url
      assert_equal({ type: "text" }, { type: parts.first.fetch(:type) })
      assert_includes parts.first.fetch(:text), "look"
    end
  end

  def test_hosted_image_rows_append_when_history_ends_non_user
    dispatcher, = build_dispatcher
    rows = dispatcher.send(:with_hosted_image_rows,
                           [{ role: "user", content: "one" }, { role: "assistant", content: "two" }],
                           { data: "ZmFrZQ==", mime: "image/jpeg" })

    assert_equal 3, rows.size
    parts = rows.last.fetch(:content)
    url = parts.last.fetch(:image_url).fetch(:url)
    assert_equal "data:image/jpeg;base64,ZmFrZQ==", url
  end
end

class TestCliLaneComplaint < Minitest::Test
  # Signed-in CLI tools can emit structured JSON events; extract the error text, not the JSON fragment.
  def self.dispatcher
    Master::Review::LLMDispatcher.allocate
  end

  def test_a_json_stdout_event_yields_its_error_text_not_a_fragment
    out = <<~JSON
      {"type":"system","subtype":"init"}
      {"type":"assistant","message":{"diagnostics":null,"content":[]}}
    JSON
    event = '{"type":"result","is_error":true,"result":"Invalid API key · Please run /login"}'

    said = self.class.dispatcher.send(:cli_lane_complaint, "#{out}#{event}", "")
    assert_equal "Invalid API key · Please run /login", said
    refute_match(/\A\{/, said)
  end

  # stderr is the program's own complaint and outranks anything stdout holds.
  def test_stderr_outranks_stdout
    out = '{"type":"result","is_error":true,"result":"from stdout"}'

    assert_equal "boom: no such model", self.class.dispatcher.send(:cli_lane_complaint, out, "boom: no such model\n")
  end

  # stdout that is not json is prose, and stays the answer it already was.
  def test_plain_prose_stdout_is_still_the_complaint
    assert_equal "unknown option --nope", self.class.dispatcher.send(:cli_lane_complaint, "unknown option --nope\n", "")
  end

  # A json stream that names no error is not quoted back as if it were one: the
  # lane says it exited and named nothing, which is the truth the operator can act on.
  def test_a_json_stream_that_names_nothing_is_not_quoted_as_the_reason
    out = %({"type":"assistant","message":{"diagnostics":null,"content":[]}}\n)

    assert_nil self.class.dispatcher.send(:cli_lane_complaint, out, "")

  end

  # Two empty streams keep the older, plainer wording.
end

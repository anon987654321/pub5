# frozen_string_literal: true

require_relative "test_helper"
require_relative "support_fake_config"
require "json"
require "socket"

class TestKeylessRouting < Minitest::Test
  FakeConfig = Master::TestSupport::FakeConfig

  def setup
    Master::Io::LaneSelection.reset_hosted_resolver!
    @saved_env = %w[
      XAI_API_KEY OPENROUTER_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY
      DEEPSEEK_API_KEY GOOGLE_API_KEY GEMINI_API_KEY MISTRAL_API_KEY LLM7_API_KEY
      ZAI_API_KEY REPLICATE_API_TOKEN REPLICATE_API_KEY MASTER_MODEL
      MASTER_KEYLESS MASTER_WEB_CHAT MASTER_NO_WEB_CHAT MASTER_LOCAL_ONLY MASTER_NO_GROK_CLI MASTER_NO_AGY_CLI MASTER_NO_OLLAMA MASTER_OLLAMA_ENABLED
      MASTER_NO_POOL_PROBES MASTER_NO_KEYLESS MASTER_LOCAL_SERVERS MASTER_LLM_GATEWAY_URL
      MASTER_LLM_GATEWAY_KEY FREELLMPOOL_PROXY_KEY MASTER_GATEWAY_MODE MASTER_FREE_ONLY
    ].to_h { |key| [key, ENV[key]] }
    @saved_env.each_key { |key| ENV.delete(key) }
    # Neutralize both local subscription CLIs so these tests grade keyless and
    # API-key routing in isolation from whichever CLI binary happens to be
    # installed on the machine running them. agy's own routing is covered by
    # test_agy_reachability.
    ENV["MASTER_NO_GROK_CLI"] = "1"
    ENV["MASTER_NO_AGY_CLI"] = "1"
    # The Ollama daemon too: this Mac serves granite and qwen models that no
    # tier names, and they led chains these tests grade. Ollama tests opt in.
    ENV["MASTER_NO_OLLAMA"] = "1"
    @restore_routing = Master::TestSupport::RoutingIsolation.install
  end

  def local_ollama!
    ENV.delete("MASTER_NO_OLLAMA")
    ENV["MASTER_OLLAMA_ENABLED"] = "1"
  end

  def teardown
    @restore_routing&.call
    Master::Io::LaneSelection.reset_hosted_resolver!
    @saved_env.each { |key, val| val.nil? ? ENV.delete(key) : ENV[key] = val }
  end

  def test_ollama_is_disabled_by_default_and_never_enters_the_pool
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    refute router.ollama_enabled?
    assert_empty router.local_models
    refute router.reachable?("ollama:gemma3:4b")
    assert_empty router.pool.grep(/\Aollama[:\/]/)
    assert_empty router.fallback_chain(task_type: :exploration).grep(/\Aollama[:\/]/)
  end

  def test_default_model_prefers_a_discovered_keyless_hosted_lane_before_browser_chat
    resolver = Object.new
    resolver.define_singleton_method(:hosted_models) { ["ovh:gpt-oss-120b"] }
    resolver.define_singleton_method(:hosted_endpoint_for) { |id| id == "ovh:gpt-oss-120b" ? { key: nil } : nil }

    # The tier head is the claude-cli subscription lane; a host that has `claude`
    # installed would win before any keyless hosted lane, so this test turns it off.
    previous = ENV["MASTER_NO_CLAUDE_CLI"]
    ENV["MASTER_NO_CLAUDE_CLI"] = "1"
    Master::CLI::Routing::ModelRouter.stub(:hosted_resolver, resolver) do
      assert_equal "ovh:gpt-oss-120b", Master.default_model
    end
    assert Master.keyless_llm_enabled?
  ensure
    previous.nil? ? ENV.delete("MASTER_NO_CLAUDE_CLI") : ENV["MASTER_NO_CLAUDE_CLI"] = previous
  end

  def test_discovered_keyless_hosted_lane_is_reachable_without_an_api_key
    resolver = Object.new
    resolver.define_singleton_method(:hosted_models) { ["fixture:public-model"] }
    resolver.define_singleton_method(:hosted_model?) { |id| id == "fixture:public-model" }
    resolver.define_singleton_method(:hosted_endpoint_for) do |id|
      id == "fixture:public-model" ? { key: nil } : nil
    end

    Master::CLI::Routing::ModelRouter.stub(:hosted_resolver, resolver) do
      assert Master.keyless_llm_enabled?
      assert Master.llm_reachable?("fixture:public-model")
    end
  end

  def test_other_declared_keyless_hosted_providers_are_reachable_without_an_api_key
    resolver = Object.new
    resolver.define_singleton_method(:hosted_model?) { |id| id.start_with?("ovh:") }
    resolver.define_singleton_method(:hosted_endpoint_for) do |id|
      id == "ovh:gpt-oss-120b" ? { key: nil } : nil
    end

    Master::CLI::Routing::ModelRouter.stub(:hosted_resolver, resolver) do
      assert Master.llm_reachable?("ovh:gpt-oss-120b")
    end
  end

  # With any key present, kilo, llm7 and ovh were refused as "not wired to any
  # LLM" while every keyed lane was spent, and /fix stalled (2026-11-26).
  def test_declared_keyless_hosted_providers_stay_reachable_when_other_keys_exist
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("o" * 64)
    resolver = Object.new
    resolver.define_singleton_method(:hosted_model?) { |id| id.start_with?("ovh:") }
    resolver.define_singleton_method(:hosted_endpoint_for) { |id| id == "ovh:gpt-oss-120b" ? { key: nil } : nil }

    refute Master.keyless_llm_enabled?, "a key is present, so the browser lanes stay opt-in"
    Master::CLI::Routing::ModelRouter.stub(:hosted_resolver, resolver) do
      assert Master.llm_reachable?("ovh:gpt-oss-120b")
    end
  end

  def test_no_keyless_switch_blocks_anonymous_hosted_reachability
    ENV["MASTER_NO_KEYLESS"] = "1"
    resolver = Object.new
    resolver.define_singleton_method(:hosted_model?) { |id| id.start_with?("ovh:") }
    resolver.define_singleton_method(:hosted_endpoint_for) { |_id| { key: nil } }

    Master::CLI::Routing::ModelRouter.stub(:hosted_resolver, resolver) do
      refute Master.llm_reachable?("ovh:gpt-oss-120b")
    end
  end

  def test_model_reachability_requires_its_own_provider_credential
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("o" * 64)

    assert Master.llm_reachable?("openai/gpt-4o")
    refute Master.llm_reachable?("claude-sonnet-5-5")
    refute Master.llm_reachable?("gemini-2.5-flash")
    refute Master.llm_reachable?("glm-5.3-flash")
    refute Master.llm_reachable?("replicate:anthropic/claude-opus-5.5")

    ENV["ANTHROPIC_API_KEY"] = "sk-ant-usr-" + ("a" * 88)
    ENV["GEMINI_API_KEY"] = "g" * 40
    ENV["ZAI_API_KEY"] = "z" * 40
    ENV["REPLICATE_API_KEY"] = "r" * 40

    assert Master.llm_reachable?("claude-sonnet-5-5")
    assert Master.llm_reachable?("gemini-2.5-flash")
    assert Master.llm_reachable?("glm-5.3-flash")
    assert Master.llm_reachable?("replicate:anthropic/claude-opus-5.5")
  end

  def test_openrouter_key_does_not_promote_the_grok_cli_lane
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("o" * 64)
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    assert_equal "nvidia/nemotron-3-ultra-550b-a55b:free", Master.free_primary_model
    assert_empty router.primary_models,
                 "OpenRouter credentials must not be mistaken for direct xAI credentials"
    refute_includes router.fallback_chain(task_type: :code_generation), "grok-cli:auto"
  end

  def test_direct_xai_key_selects_the_direct_api_model_not_the_grok_cli
    ENV["XAI_API_KEY"] = "xai-" + ("x" * 40)
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    assert_equal ["grok-4.3"], router.primary_models
  end

  def test_default_model_prefers_grok_api_with_xai_key
    ENV["XAI_API_KEY"] = "xai-" + ("a" * 32)
    assert_equal "grok-4.3", Master.default_model
    refute Master.keyless_llm_enabled?
  end

  def test_router_injects_web_chat_models_when_keyless
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: "web-chat:grok"), root: Master::ROOT,
    )
    assert router.web_chat_enabled?
    assert router.keyless_mode?
    chain = router.fallback_chain(task_type: :exploration)
    assert_equal chain, router.send(:priority_fallback_order, chain)
    assert_includes chain, "web-chat:grok"
    assert_includes chain, "web-chat:chatgpt"
    refute_includes chain, "web-chat:kimi"
    refute_includes chain, "web-chat:gemini"
  end

  def test_router_prefers_free_chain_when_openrouter_key_present
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("a" * 64)
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    refute router.keyless_mode?
    chain = router.fallback_chain(task_type: :exploration)
    assert_includes chain, "nvidia/nemotron-3-ultra-550b-a55b:free"
    assert_equal chain, router.send(:priority_fallback_order, chain)
  end

  # The local tier is whatever the daemon holds, with or without
  # OLLAMA_BASE_URL, and a pulled model closes an ordinary route's chain. Ollama
  # is off unless MASTER_OLLAMA_ENABLED opts in; once on, a daemon that cannot list
  # its models leaves the configured local chain standing, as it does with the
  # variable set.
  def test_local_tier_is_what_the_daemon_lists_and_closes_the_chain
    local_ollama!
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    ENV.delete("OLLAMA_BASE_URL")
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) { nil }
    assert_includes router.fallback_chain(task_type: :exploration), "ollama:gemma3:4b"

    router.define_singleton_method(:ollama_installed_models) { ["gemma3:4b"] }
    # Ordinary routes run premium/API -> free API -> browser chat -> local, so
    # the pulled model closes the chain.
    assert_equal "ollama:gemma3:4b", router.fallback_chain(task_type: :refactoring).last
    assert_keyless_lanes_precede(router.fallback_chain(task_type: :exploration), "ollama:gemma3:4b")
  ensure
    ENV.delete("OLLAMA_BASE_URL")
  end

  # Free routes (exploration) put keyless lanes first and local compute ahead
  # of keyed remote APIs (73d006b0b): local follows the free and browser lanes.
  def assert_keyless_lanes_precede(chain, local)
    local_at = chain.index(local)
    keyless = chain.each_index.select { |at| chain[at].end_with?(":free") || chain[at].start_with?("web-chat:") }
    refute_empty keyless
    assert_operator keyless.max, :<, local_at, "every keyless lane must precede #{local}"
  end

  def test_local_tier_is_offered_once_ollama_base_url_is_set
    local_ollama!
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    ENV["OLLAMA_BASE_URL"] = "http://localhost:11434/v1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    # A daemon that cannot list its models leaves the configured chain standing.
    router.define_singleton_method(:ollama_installed_models) { nil }

    assert router.ollama_enabled?
    refute_empty router.fallback_chain(task_type: :exploration).grep(/\Aollama[:\/]/)
  ensure
    ENV.delete("OLLAMA_BASE_URL")
  end

  # models.yml names local models the daemon may not hold; an unpulled one answers
  # "no model" and the chain falls through to a paid lane.
  def test_local_tier_offers_only_the_models_the_daemon_holds
    local_ollama!
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    ENV["OLLAMA_BASE_URL"] = "http://localhost:11434"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) { ["llama3.2:3b", "nomic-embed-text:latest"] }

    local = router.fallback_chain(task_type: :exploration).grep(/\Aollama[:\/]/)

    assert_empty local, "only allowlisted local Gemma may enter the fallback tier"
  ensure
    ENV.delete("OLLAMA_BASE_URL")
  end

  # Cloud IDs are rejected outright; only the explicitly allowlisted local Gemma is eligible.
  def test_cloud_models_are_unsupported_and_only_local_gemma_is_allowed
    local_ollama!
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) do
      ["glm-5.3-flash:cloud", "gemma3:4b", "qwen2.5-coder:3b", "granite4.2:3b"]
    end
    router.define_singleton_method(:ollama_size) { |_name| 0 }

    cloud = "ollama:glm-5.3-flash:cloud"
    assert_equal ["ollama:gemma3:4b"], router.local_models
    assert_cloud_rejected(router, cloud)
    refute_includes router.fallback_chain(task_type: :exploration), "ollama:qwen2.5-coder:3b"
    refute_includes router.fallback_chain(task_type: :exploration), "ollama:granite4.2:3b"
    ollama_fallbacks = router.fallback_chain(task_type: :exploration).grep(/\Aollama[:\/]/).uniq
    assert_equal ["ollama:gemma3:4b"], ollama_fallbacks
  end

  CLOUD_UNSUPPORTED = "legacy ollama:cloud ids are not local daemon models"

  # The code rule on its own, then whatever data/lanes.yml hand-kills ahead of
  # it: a dead entry names itself, so the reason follows the list, not a name here.
  def assert_cloud_rejected(router, cloud)
    Master::Io::LaneQuota.stub(:manual_dead, []) do
      assert_equal CLOUD_UNSUPPORTED, router.unreachable_reason(cloud)
    end

    dead = Master::Io::LaneQuota.manual_dead(Master.load_yaml(Master::Io::LaneQuota::DATA))
    hand_killed = dead.find { |lane| cloud.start_with?(lane) }
    expected = hand_killed ? "#{hand_killed}: dead by hand (data/lanes.yml dead:)" : CLOUD_UNSUPPORTED
    assert_equal expected, router.unreachable_reason(cloud)
    refute router.reachable?(cloud)
  end

  def test_ollama_switched_off_offers_no_ollama_lane_while_the_daemon_answers
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) { ["granite4.2:3b", "qwen2.5-coder:3b", "glm-5.3-flash:cloud"] }

    assert_empty router.fallback_chain(task_type: :chitchat).grep(/\Aollama[:\/]/)
    refute router.reachable?("ollama:granite4.2:3b")
  end

  # The hint is a command the operator runs, so it names the Ollama tag, not
  # MASTER's lane id: `ollama pull ollama:qwen3.5:35b` pulls nothing.
  def test_an_unpulled_model_hint_names_the_ollama_tag
    local_ollama!
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) { ["gemma3:4b"] }
    router.define_singleton_method(:ollama_enabled?) { true }

    assert_equal "ollama pull qwen3.5:35b", router.send(:ollama_problem, "ollama:qwen3.5:35b")
  end

  # Only the configured Gemma fallback is eligible; other installed models
  # and remotely executed :cloud models must not enter the local pool.
  def test_local_models_offer_only_what_runs_on_this_machine
    local_ollama!
    config = FakeConfig.new(model: Master.free_primary_model)
    router = Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT)
    router.define_singleton_method(:ollama_installed_models) { %w[glm-5.3-flash:cloud gemma3:4b gemma4:26b llama3:latest] }
    router.instance_variable_set(:@ollama_sizes, { "glm-5.3-flash:cloud" => 317, "gemma3:4b" => 3_338_801_804,
                                                   "gemma4:26b" => 18_604_148_513, "llama3:latest" => 4_661_224_676 })

    # Cloud routing is disabled independently of the local Gemma fallback.
    Master::Io::LaneQuota.stub(:manual_dead, []) do
      Master::Core::Memory.stub(:host_memory_mb, 8192) do
        assert_equal ["ollama:gemma3:4b"], router.local_models
        refute router.reachable?("ollama:gemma4:26b")
        refute router.reachable?("ollama:glm-5.3-flash:cloud")
      end
    end
  end

  def test_local_models_obey_the_allowlist_without_the_env_check
    local_ollama!
    ENV.delete("OLLAMA_BASE_URL")
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.define_singleton_method(:ollama_installed_models) do
      ["mistral:latest", "gemma3:4b", "nomic-embed-text:latest"]
    end

    assert_equal "http://localhost:11434", router.ollama_tags_base_url
    # The explicit allowlist is the local fallback policy, not a ranking hint.
    assert_equal ["ollama:gemma3:4b"], router.local_models

    router.define_singleton_method(:ollama_installed_models) { nil }
    # A silent daemon leaves the allowlisted Gemma fallback standing;
    # MASTER_NO_OLLAMA still disables the whole local lane.
    assert_includes router.local_models, "ollama:gemma3:4b"
    ENV["MASTER_NO_OLLAMA"] = "1"
    assert_empty router.local_models, "a silent daemon offered models while the tier is off"
  end

  # The daemon's own answer, read over a real socket.
  def test_ollama_tags_are_read_from_the_daemon
    local_ollama!
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate("models" => [{ "name" => "phi4:mini" }, { "name" => "qwen2.5-coder:7b" }])
    thread = Thread.new do
      socket = server.accept
      nil until socket.gets.to_s.strip.empty?
      socket.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}")
      socket.close
    end
    ENV["OLLAMA_BASE_URL"] = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    assert_equal ["phi4:mini", "qwen2.5-coder:7b"], router.ollama_installed_models
    assert router.ollama_pulled?("ollama:phi4:mini")
    refute router.ollama_pulled?("ollama:llama3.2:3b")
  ensure
    thread&.kill
    server&.close
    ENV.delete("OLLAMA_BASE_URL")
  end

  # gemini-2.5-flash is Google's own endpoint; with only an OpenRouter key it must
  # leave the pool and name the missing key, not fail every call.
  def test_a_model_whose_key_is_unset_leaves_the_pool_naming_the_key
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    config = FakeConfig.new(model: Master.free_primary_model)
    router = Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT)
    router.define_singleton_method(:ollama_installed_models) { [] }

    # Manual kills in data/lanes.yml are stubbed out; this test grades the missing-key reason.
    Master::Io::LaneQuota.stub(:manual_dead, []) do
      assert_match(/GEMINI_API_KEY/, router.unreachable_reason("gemini-2.5-flash"))
      assert router.reachable?("google/gemini-2.5-flash")
      refute_includes router.fallback_chain(task_type: :exploration), "gemini-2.5-flash"
      assert_match(/GEMINI_API_KEY/, router.pool_growth.first)
    end
  end

  def test_spent_openrouter_credit_keeps_the_free_models_and_drops_the_paid
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    config = FakeConfig.new(model: Master.free_primary_model)
    router = Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT)
    router.define_singleton_method(:probe_value) { |name, wait:| name == "openrouter_credits" ? false : nil }

    assert router.reachable?("nvidia/nemotron-3-ultra-550b-a55b:free")
    assert_match(/credit is spent/, router.unreachable_reason("anthropic/claude-opus-4.1"))
  end

  # The prompt's $N is the credits probe's own measurement, for a paid
  # OpenRouter model only; before a reading, or from a reply missing a number,
  # there is nothing to show.
  def test_prompt_credit_is_the_measured_openrouter_balance_for_paid_models_only
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-#{'a' * 64}"
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    config = FakeConfig.new(model: Master.free_primary_model)
    router = Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT)
    paid = "anthropic/claude-opus-4.1"

    assert_nil router.credit_balance(paid)
    router.define_singleton_method(:get_json) { |*_args, **_opts| '{"data":{"total_credits":10}}' }
    router.send(:probe_openrouter_credits)
    assert_nil router.credit_balance(paid)

    reply = '{"data":{"total_credits":10,"total_usage":5.8}}'
    router.define_singleton_method(:get_json) { |*_args, **_opts| reply }
    assert router.send(:probe_openrouter_credits)
    assert_in_delta 4.2, router.credit_balance(paid)
    assert_nil router.credit_balance("nvidia/nemotron-3-ultra-550b-a55b:free")
  end

  def test_a_cli_lane_joins_when_signed_in_and_names_its_login_when_not
    router = Master::CLI::Routing::ModelRouter.new(config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT)
    router.define_singleton_method(:executable_on_path?) { |_binary| true }
    signed_in = false
    router.define_singleton_method(:probe_value) { |_name, wait:| signed_in }

    assert_equal "run grok login", router.unreachable_reason("grok-cli:auto")
    signed_in = true
    assert router.reachable?("grok-cli:auto")
    assert_equal "grok", router.cli_lane("grok-cli:auto")["binary"]
  end

  # The ChatGPT sign-in carries a /fix run when the other subscriptions are spent: a
  # signed-in Codex lane is chosen ahead of the free floor, and a parked one is not.
  def test_a_signed_in_codex_lane_leads_the_free_floor_until_its_plan_is_parked
    router = signed_in_cli_router
    refute_includes Master::Io::LaneQuota.manual_dead, "codex-cli"
    assert router.reachable?("codex-cli:gpt-5.6-sol")

    chain = router.fallback_chain(task_type: :code_generation)
    assert_operator chain.index("codex-cli:gpt-5.6-sol"), :<, first_unsubscribed(chain), chain.inspect

    Master::Io::LaneQuota.note("codex-cli:gpt-5.6-sol", "You've hit your usage limit. Try again at 5:18 AM.")
    refute router.reachable?("codex-cli:gpt-5.6-sol")
  end

  # mistral.rs, LM Studio and llama-server all answer the OpenAI /models call.
  # A hosted OpenAI-compatible endpoint lists more than it serves without a
  # key; the keyless rule picks what answers, and a key opens the rest.
  def test_a_hosted_endpoint_offers_its_keyless_models_until_a_key_is_set
    rows = [
      { "id" => "open-flash", "model_type" => "chat", "tier" => "turbo", "usage_based_only" => false },
      { "id" => "metered", "model_type" => "chat", "tier" => "turbo", "usage_based_only" => true },
      { "id" => "big-pro", "model_type" => "chat", "tier" => "pro", "usage_based_only" => false },
      { "id" => "painter", "model_type" => "image", "tier" => "turbo", "usage_based_only" => false },
    ]
    seen_auth = []
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate("data" => rows)
    thread = Thread.new do
      2.times do
        socket = server.accept
        headers = []
        headers << socket.gets.to_s.strip until headers.last == ""
        seen_auth << headers.find { |line| line.downcase.start_with?("authorization:") }
        socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
    end
    ENV.delete("MASTER_NO_POOL_PROBES")
    spec = { "base" => "http://127.0.0.1:#{server.addr[1]}/v1", "key_env" => ["HOSTED_TEST_KEY"],
             "keyless_max_concurrency" => 1, "quota_bucket" => "freehost-account",
             "keyless" => { "tier" => "turbo", "usage_based_only" => false } }
    build = lambda do
      router = Master::CLI::Routing::ModelRouter.new(config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT)
      router.instance_variable_get(:@rules)["openai_compatible"] = { "freehost" => spec }
      router.define_singleton_method(:start_pool_probes) { {} }
      router
    end

    keyless = build.call
    assert_equal ["freehost:open-flash"], keyless.hosted_models
    assert_equal 1, keyless.hosted_endpoint_for("freehost:open-flash")[:max_concurrency]
    assert_equal "freehost-account", keyless.hosted_endpoint_for("freehost:open-flash")[:quota_bucket]
    assert keyless.reachable?("freehost:open-flash")
    assert_equal "free", keyless.lane_label("freehost:open-flash")

    ENV["HOSTED_TEST_KEY"] = "sk-test"
    keyed = build.call
    assert_equal %w[freehost:open-flash freehost:metered freehost:big-pro], keyed.hosted_models
    assert_equal "sk-test", keyed.hosted_endpoint_for("freehost:big-pro")[:key]
    assert_nil keyed.hosted_endpoint_for("freehost:big-pro")[:max_concurrency]
    assert_nil seen_auth.first
    assert_equal "Authorization: Bearer sk-test", seen_auth.last
  ensure
    ENV.delete("HOSTED_TEST_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    thread&.kill
    server&.close
  end

  # OVH's listing cannot self-describe what keyless opens — whisper, TTS and
  # stable-diffusion rows sit beside the chat models — so `allow` names the
  # keyless ids outright; a key still opens every listed model.
  def test_a_keyless_allow_list_selects_named_ids_until_a_key_is_set
    rows = [
      { "id" => "gpt-oss-120b" },
      { "id" => "whisper-large-v3" },
      { "id" => "Qwen3.6-27B" },
    ]
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate("data" => rows)
    thread = Thread.new do
      2.times do
        socket = server.accept
        headers = []
        headers << socket.gets.to_s.strip until headers.last == ""
        socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
    end
    ENV.delete("MASTER_NO_POOL_PROBES")
    spec = { "base" => "http://127.0.0.1:#{server.addr[1]}/v1", "key_env" => ["ALLOW_TEST_KEY"],
             "keyless_max_concurrency" => 1, "quota_bucket" => "ovh",
             "keyless" => { "allow" => %w[gpt-oss-120b Qwen3.6-27B] } }
    build = lambda do
      router = Master::CLI::Routing::ModelRouter.new(config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT)
      router.instance_variable_get(:@rules)["openai_compatible"] = { "ovh" => spec }
      router.define_singleton_method(:start_pool_probes) { {} }
      router
    end

    keyless = build.call
    assert_equal %w[ovh:gpt-oss-120b ovh:Qwen3.6-27B].sort, keyless.hosted_models.sort
    assert_nil keyless.hosted_endpoint_for("ovh:whisper-large-v3")

    ENV["ALLOW_TEST_KEY"] = "sk-test"
    keyed = build.call
    assert_equal %w[ovh:whisper-large-v3 ovh:Qwen3.6-27B ovh:gpt-oss-120b].sort, keyed.hosted_models.sort  ensure
    ENV.delete("ALLOW_TEST_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    thread&.kill
    server&.close
  end

  # Pollinations answers GET /models with a bare JSON array of name-keyed
  # rows — no "data" envelope, no "id" field. hosted_ids reads both listing
  # shapes (indexing an Array with ["data"] raises TypeError, which the
  # rescue would swallow into an empty lane), and the anonymous tier
  # (`tier: anonymous`) joins the keyless lanes without an allow list; a key
  # still opens every chat row the listing carries.
  def test_a_bare_array_listing_with_name_keyed_rows_still_serves_keyless
    rows = [
      { "name" => "openai-fast", "tier" => "anonymous", "description" => "GPT-OSS 20B Reasoning LLM (OVH)" },
      { "name" => "seed-tier", "tier" => "seed" },
    ]
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate(rows)
    thread = Thread.new do
      2.times do
        socket = server.accept
        headers = []
        headers << socket.gets.to_s.strip until headers.last == ""
        socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        socket.close
      end
    end
    ENV.delete("MASTER_NO_POOL_PROBES")
    spec = { "base" => "http://127.0.0.1:#{server.addr[1]}/openai", "key_env" => ["POLLINATIONS_TEST_KEY"],
             "keyless_max_concurrency" => 1, "concurrency_wait_seconds" => 6, "quota_bucket" => "pollinations",
             "keyless" => { "tier" => "anonymous" } }
    build = lambda do
      router = Master::CLI::Routing::ModelRouter.new(config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT)
      router.instance_variable_get(:@rules)["openai_compatible"] = { "pollinations" => spec }
      router.define_singleton_method(:start_pool_probes) { {} }
      router
    end

    keyless = build.call
    assert_equal ["pollinations:openai-fast"], keyless.hosted_models
    assert_equal 1, keyless.hosted_endpoint_for("pollinations:openai-fast")[:max_concurrency]
    assert_equal "pollinations", keyless.hosted_endpoint_for("pollinations:openai-fast")[:quota_bucket]

    ENV["POLLINATIONS_TEST_KEY"] = "sk-test"
    keyed = build.call
    assert_equal ["pollinations:openai-fast", "pollinations:seed-tier"], keyed.hosted_models.sort
  ensure
    ENV.delete("POLLINATIONS_TEST_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    thread&.kill
    server&.close
  end

  # MASTER_NO_KEYLESS is the explicit off for the anonymous tier: a keyless
  # endpoint offers nothing until a key exists, and the runtime's keyless face
  # closes with it. A keyed endpoint beside it answers still, so the empty
  # keyless lane proves the skip and not a fetch failure — its server never
  # accepts; if the skip broke, the fetch would succeed and its ids would show.
  def test_master_no_keyless_refuses_the_anonymous_tier
    keyless_server = TCPServer.new("127.0.0.1", 0)
    keyed_server = TCPServer.new("127.0.0.1", 0)
    keyless_body = JSON.generate([{ "name" => "openai-fast", "tier" => "anonymous" }])
    keyed_body = JSON.generate("data" => [{ "id" => "m1" }, { "id" => "m2" }])
    keyless_thread = Thread.new do
      socket = keyless_server.accept
      headers = []
      headers << socket.gets.to_s.strip until headers.last == ""
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{keyless_body.bytesize}\r\nConnection: close\r\n\r\n#{keyless_body}")
      socket.close
    end
    keyed_thread = Thread.new do
      socket = keyed_server.accept
      headers = []
      headers << socket.gets.to_s.strip until headers.last == ""
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{keyed_body.bytesize}\r\nConnection: close\r\n\r\n#{keyed_body}")
      socket.close
    end
    ENV.delete("MASTER_NO_POOL_PROBES")
    ENV["MASTER_NO_KEYLESS"] = "1"
    ENV["KEYLESS_TEST_KEY"] = "sk-test"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.instance_variable_get(:@rules)["openai_compatible"] = {
      "anon" => { "base" => "http://127.0.0.1:#{keyless_server.addr[1]}/v1", "key_env" => ["ANON_TEST_KEY"],
                  "keyless" => { "tier" => "anonymous" } },
      "keyed" => { "base" => "http://127.0.0.1:#{keyed_server.addr[1]}/v1", "key_env" => ["KEYLESS_TEST_KEY"] },
    }
    router.define_singleton_method(:start_pool_probes) { {} }

    assert_empty router.hosted_models.grep(/\Aanon:/)
    assert_equal %w[keyed:m1 keyed:m2], router.hosted_models.grep(/\Akeyed:/)
    refute Master.keyless_llm_enabled?
  ensure
    ENV.delete("MASTER_NO_KEYLESS")
    ENV.delete("KEYLESS_TEST_KEY")
    ENV.delete("ANON_TEST_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    keyless_thread&.kill
    keyed_thread&.kill
    keyless_server&.close
    keyed_server&.close
  end

  # MASTER_FREE_ONLY drops every key: an endpoint serves its keyless rule or
  # nothing, and the keyed floors in Master.default_model are skipped even
  # when their key is set.
  def test_master_free_only_serves_the_keyless_rule_and_skips_keyed_floors
    rows = [
      { "name" => "openai-fast", "tier" => "anonymous" },
      { "name" => "seed-tier", "tier" => "seed" },
    ]
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate(rows)
    thread = Thread.new do
      socket = server.accept
      headers = []
      headers << socket.gets.to_s.strip until headers.last == ""
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    ENV.delete("MASTER_NO_POOL_PROBES")
    ENV["MASTER_FREE_ONLY"] = "1"
    ENV["FREE_ONLY_TEST_KEY"] = "sk-test"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.instance_variable_get(:@rules)["openai_compatible"] = {
      "pollinations" => { "base" => "http://127.0.0.1:#{server.addr[1]}/openai", "key_env" => ["FREE_ONLY_TEST_KEY"],
                          "keyless_max_concurrency" => 1, "concurrency_wait_seconds" => 6,
                          "quota_bucket" => "pollinations", "keyless" => { "tier" => "anonymous" } },
    }
    router.define_singleton_method(:start_pool_probes) { {} }

    # The key is dropped, so the seed tier a key would open is not offered.
    assert_equal ["pollinations:openai-fast"], router.hosted_models
    assert Master.free_only?
    # The keyed floors are skipped too: an XAI key no longer pins grok-4.3.
    ENV["XAI_API_KEY"] = "xai-" + ("a" * 32)
    assert_equal Master.openrouter_default, Master.default_model
  ensure
    ENV.delete("MASTER_FREE_ONLY")
    ENV.delete("FREE_ONLY_TEST_KEY")
    ENV.delete("XAI_API_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    thread&.kill
    server&.close
  end

  def test_master_free_only_treats_false_values_as_disabled
    previous = ENV["MASTER_FREE_ONLY"]
    { nil => false, "" => false, "0" => false, "false" => false, "off" => false,
      "1" => true, "true" => true, "yes" => true, "on" => true }.each do |value, expected|
      value.nil? ? ENV.delete("MASTER_FREE_ONLY") : ENV["MASTER_FREE_ONLY"] = value
      assert_equal expected, Master.free_only?, "MASTER_FREE_ONLY=#{value.inspect}"
    end
  ensure
    previous.nil? ? ENV.delete("MASTER_FREE_ONLY") : ENV["MASTER_FREE_ONLY"] = previous
  end

  # A local or explicitly trusted OpenAI-compatible gateway joins the
  # existing pool only after its URL is set. The URL's host and model ids are
  # discovered through the same endpoint catalogue used by other hosted lanes.
  def test_opt_in_gateway_models_join_the_existing_fallback_pool
    rows = [{ "id" => "pool-model", "model_type" => "chat" }]
    body = JSON.generate("data" => rows)
    seen = []
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      2.times do
        socket = server.accept
        request = socket.gets.to_s.strip
        headers = []
        headers << socket.gets.to_s.strip until headers.last == ""
        seen << [request, headers]
        socket.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")

        socket.close
      end
    end

    ENV["MASTER_LLM_GATEWAY_URL"] = "http://127.0.0.1:#{server.addr[1]}/v1"
    ENV.delete("MASTER_LLM_GATEWAY_KEY")
    ENV.delete("FREELLMPOOL_PROXY_KEY")

    build = lambda do
      ENV["MASTER_NO_POOL_PROBES"] = "1"
      router = Master::CLI::Routing::ModelRouter.new(
        config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
      )
      router.instance_variable_get(:@rules)["openai_compatible"] = {}
      ENV.delete("MASTER_NO_POOL_PROBES")
      router
    ensure
      ENV.delete("MASTER_NO_POOL_PROBES")
    end

    keyless = build.call
    assert_equal ["gateway:pool-model"], keyless.hosted_models
    assert keyless.reachable?("gateway:pool-model")
    assert_equal "gateway", keyless.lane_label("gateway:pool-model")
    assert_nil seen.first.last.find { |line| line.downcase.start_with?("authorization:") }

    ENV["MASTER_LLM_GATEWAY_KEY"] = "gateway-test-key"
    keyed = build.call
    assert_equal ["gateway:pool-model"], keyed.hosted_models
    assert_equal "gateway", keyed.lane_label("gateway:pool-model")
    assert_equal "gateway-test-key", keyed.hosted_endpoint_for("gateway:pool-model")[:key]
    assert_equal "Authorization: Bearer gateway-test-key", seen.last.last.find { |line| line.downcase.start_with?("authorization:") }
    assert_match(/\AGET \/v1\/models HTTP\/1\.1\z/, seen.last.first)
  ensure
    ENV.delete("MASTER_NO_POOL_PROBES")
    thread&.kill
    server&.close
  end

  def test_oxllm_gateway_mode_is_reachable_without_url_or_key
    ENV["MASTER_GATEWAY_MODE"] = "oxllm"
    ENV.delete("MASTER_LLM_GATEWAY_URL")
    assert Master::Io::LaneSelection.key_present_for?("gateway:basic")
  end

  def test_oxllm_default_selects_only_discovered_keyless_models_in_free_only_mode
    ENV["MASTER_GATEWAY_MODE"] = "oxllm"
    ENV["MASTER_FREE_ONLY"] = "1"
    selection = Master::Io::LaneSelection
    endpoint = { key: nil }
    selection.stub(:hosted_endpoint_for, endpoint) do
      assert_equal "gateway:basic", Master.default_model
    end
    selection.stub(:hosted_endpoint_for, ->(id) { endpoint if id == "gateway:strong" }) do
      assert_equal "gateway:strong", Master.default_model
    end
    selection.stub(:hosted_endpoint_for, { key: "test" }) do
      assert_equal Master.openrouter_default, Master.default_model
    end
    selection.stub(:hosted_endpoint_for, nil) do
      assert_equal Master.openrouter_default, Master.default_model
    end
    ENV["MASTER_LOCAL_ONLY"] = "1"
    selection.stub(:hosted_endpoint_for, ->(*) { flunk "local-only gateway discovery" }) do
      assert_equal Master.openrouter_default, Master.default_model
    end
  end

  def test_gateway_cost_classification_requires_discovered_keyless_endpoint
    selection = Master::Io::LaneSelection
    selection.stub(:hosted_endpoint_for, { key: nil }) do
      assert_equal :free, selection.kind("gateway:basic")
    end
    selection.stub(:hosted_endpoint_for, { key: "test" }) do
      assert_equal :remote, selection.kind("gateway:basic")
    end
    selection.stub(:hosted_endpoint_for, nil) do
      assert_equal :remote, selection.kind("gateway:basic")
    end
  end

  def test_gateway_refuses_plain_http_to_a_non_loopback_host
    ENV["MASTER_LLM_GATEWAY_URL"] = "http://example.invalid/v1"
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    router.instance_variable_get(:@rules)["openai_compatible"] = {}
    ENV.delete("MASTER_NO_POOL_PROBES")

    assert_empty router.hosted_models
    refute router.hosted_model?("gateway:must-not-appear")
  ensure
    ENV.delete("MASTER_NO_POOL_PROBES")
  end

  # Groq, Cerebras and NVIDIA wait in models.yml for a key; without one they
  # are not asked, so a boot does not spend a probe on each.
  def test_a_key_only_endpoint_is_not_asked_until_its_key_is_set
    old_free_only = ENV["MASTER_FREE_ONLY"]
    ENV["MASTER_FREE_ONLY"] = "0"
    ENV.delete("MASTER_NO_POOL_PROBES")
    asked = []
    router = Master::CLI::Routing::ModelRouter.new(config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT)
    router.instance_variable_get(:@rules)["openai_compatible"] = {
      "keyonly" => { "base" => "https://keyonly.invalid/v1", "key_env" => ["KEYONLY_TEST_KEY"] },
    }
    router.define_singleton_method(:get_json) { |url, **| asked << url; JSON.generate("data" => [{ "id" => "m" }]) }

    assert_empty router.hosted_models
    assert_empty asked

    ENV["KEYONLY_TEST_KEY"] = "sk-x"
    router.refresh_pool!
    assert_equal ["keyonly:m"], router.hosted_models
    assert_equal ["https://keyonly.invalid/v1/models"], asked
  ensure
    old_free_only.nil? ? ENV.delete("MASTER_FREE_ONLY") : ENV["MASTER_FREE_ONLY"] = old_free_only
    ENV.delete("KEYONLY_TEST_KEY")
    ENV["MASTER_NO_POOL_PROBES"] = "1"
  end

  def test_a_local_server_puts_the_models_it_lists_in_the_pool
    server = TCPServer.new("127.0.0.1", 0)
    body = JSON.generate("data" => [{ "id" => "Qwen/Qwen3-4B" }])
    thread = Thread.new do
      socket = server.accept
      nil until socket.gets.to_s.strip.empty?
      socket.print("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    base = "http://127.0.0.1:#{server.addr[1]}/v1"
    router = local_server_router(base)

    assert_equal base, router.local_server_for("local:Qwen/Qwen3-4B")
    assert router.reachable?("local:Qwen/Qwen3-4B")
  ensure
    ENV["MASTER_NO_POOL_PROBES"] = "1"
    ENV.delete("MASTER_LOCAL_SERVERS")
    thread&.kill
    server&.close
  end

  def local_server_router(base)
    ENV.delete("MASTER_NO_POOL_PROBES")
    ENV["MASTER_LOCAL_SERVERS"] = "1"
    config = FakeConfig.new(model: Master.free_primary_model)
    Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT).tap do |router|
      router.instance_variable_get(:@rules)["local_servers"] = [base]
      router.define_singleton_method(:start_pool_probes) { {} }
    end
  end

  def test_browser_chat_is_not_an_automatic_fallback_when_paid_api_keys_are_configured
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("a" * 64)
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    refute router.web_chat_enabled?
    refute_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_browser_chat_auto_activates_when_no_api_keys_are_configured
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    assert router.web_chat_enabled?
    assert_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_browser_chat_can_be_disabled_explicitly
    ENV["MASTER_NO_WEB_CHAT"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    refute router.web_chat_enabled?
    refute_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_global_no_keyless_overrides_explicit_browser_chat_opt_in
    ENV["MASTER_KEYLESS"] = "1"
    ENV["MASTER_WEB_CHAT"] = "1"
    ENV["MASTER_NO_KEYLESS"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    refute router.keyless_mode?
    refute router.web_chat_enabled?
    refute_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_local_only_mode_excludes_browser_chat
    ENV["MASTER_LOCAL_ONLY"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: "ollama:gemma3:4b"), root: Master::ROOT,
    )

    refute router.web_chat_enabled?
    refute_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_undiscovered_hosted_model_is_not_classified_as_keyless_free
    router = Master::CLI::Routing::ModelRouter.allocate
    router.instance_variable_set(:@rules, { "openai_compatible" => {} })
    router.define_singleton_method(:hosted_model?) { |_model| true }
    router.define_singleton_method(:hosted_endpoint_for) { |_model| nil }

    refute router.send(:free_api_model?, "llm7:stale-model")
  end

  def test_browser_chat_follows_free_apis_and_precedes_local_fallbacks
    router = Master::CLI::Routing::ModelRouter.allocate
    router.instance_variable_set(:@rules, { "models" => {} })
    router.instance_variable_set(:@config, FakeConfig.new(model: "configured:model"))
    router.define_singleton_method(:local_only?) { false }
    router.define_singleton_method(:preferred) { |task_type:| "preferred:model" }
    router.define_singleton_method(:tier_ids) { ["vendor/free-api:model:free"] }
    router.define_singleton_method(:primary_models) { ["premium:subscription"] }
    router.define_singleton_method(:agy_catalog_models) { [] }
    router.define_singleton_method(:cli_lane_models) { |wait: false| [] }
    router.define_singleton_method(:continuity_models) { ["openrouter/free-model:free"] }
    router.define_singleton_method(:hosted_models) { ["llm7:free-model"] }
    router.define_singleton_method(:hosted_model?) { |model| model.start_with?("llm7:") }
    router.define_singleton_method(:hosted_endpoint_for) { |_model| { key: nil } }
    router.define_singleton_method(:browser_chat_models) { ["web-chat:grok"] }
    router.define_singleton_method(:local_server_models) { ["local:qwen"] }
    router.define_singleton_method(:replicate_models) { [] }
    router.define_singleton_method(:local_models) { ["ollama:gemma3:4b"] }

    chain = router.send(:priority_fallback_order, router.send(:chain_for, :exploration))
    positions = %w[
      premium:subscription vendor/free-api:model:free openrouter/free-model:free
      llm7:free-model web-chat:grok local:qwen ollama:gemma3:4b
    ].map { |model| chain.index(model) }

    refute_includes positions, nil, "every lane in the fallback policy must be present"
    assert_equal positions.sort, positions, "fallback order must be premium, free API, browser, then local"

    normal = router.send(:chain_for, :code_generation)
    assert_operator normal.index("preferred:model"), :<, normal.index("vendor/free-api:model:free")
    assert_operator normal.index("vendor/free-api:model:free"), :<, normal.index("premium:subscription"),
                    "the selected route tier must precede authenticated CLI fallback lanes"
    assert_operator normal.index("premium:subscription"), :<, normal.index("openrouter/free-model:free")
  end

  def test_master_keyless_explicitly_enables_browser_chat_even_when_keys_are_present
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("a" * 64)
    ENV["MASTER_KEYLESS"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )

    assert router.web_chat_enabled?
    assert_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def test_web_chat_enabled_with_master_web_chat_even_when_keys_present
    ENV["OPENROUTER_API_KEY"] = "sk-or-v1-" + ("a" * 64)
    ENV["MASTER_WEB_CHAT"] = "1"
    router = Master::CLI::Routing::ModelRouter.new(
      config: FakeConfig.new(model: Master.free_primary_model), root: Master::ROOT,
    )
    assert router.web_chat_enabled?
    assert_includes router.fallback_chain(task_type: :exploration), "web-chat:grok"
  end

  def signed_in_cli_router
    config = FakeConfig.new(model: Master.free_primary_model)
    router = Master::CLI::Routing::ModelRouter.new(config:, root: Master::ROOT)
    router.define_singleton_method(:executable_on_path?) { |_binary| true }
    router.define_singleton_method(:probe_value) { |_name, wait:| true }
    router
  end

  # Index of the first lane that no subscription in data/models.yml carries.
  def first_unsubscribed(chain)
    catalogue = YAML.load_file(File.join(Master::ROOT, "data/models.yml"), aliases: true)
    subscriptions = catalogue.fetch("subscription_lanes")
    chain.index { |model| !subscriptions.include?(model.split(":", 2).first) }
  end
end

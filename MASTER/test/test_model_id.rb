# frozen_string_literal: true

require_relative "test_helper"

# One reading of a model id's spelling. The copies it replaced disagreed about whether a
# local_uncensored id is served by the Ollama daemon; here it is, and it shares that quota lane.
class TestModelId < Minitest::Test
  ModelId = Master::Io::ModelId

  def test_each_prefix_names_its_transport
    {
      "agy" => :agy, "agy:auto" => :agy, "web-chat:grok" => :web_chat, "ollama:qwen3" => :ollama,
      "ollama/qwen" => :ollama, "local_uncensored:x" => :nsfw, "local:llama" => :local_server,
      "replicate:a/b" => :replicate, "gateway:oxllm" => :gateway, "claude-cli:opus" => nil, "openai/gpt-5" => nil
    }.each { |id, transport| assert_equal transport, ModelId.transport(id), id }
  end

  def test_the_ollama_daemon_serves_its_own_ids_and_the_uncensored_lane
    assert ModelId.ollama_daemon?("local_uncensored:x")
    refute ModelId.ollama?("local_uncensored:x")
    assert ModelId.local?("local:llama")
    refute ModelId.local?("web-chat:grok")
  end

  def test_provider_and_quota_lane
    assert_equal "ovh", ModelId.provider("ovh:openai/gpt-oss")
    assert_equal "openai", ModelId.provider("openai/gpt-5")
    assert_equal "deepseek", ModelId.provider("deepseek-flash")
    assert_equal "web-chat:grok", ModelId.provider("web-chat:grok")
    assert_equal "local_uncensored", ModelId.provider("local_uncensored:x")
    assert_equal "ollama", ModelId.quota_lane("local_uncensored:x")
    assert_equal "claude-cli", ModelId.quota_lane("claude-cli:opus")
  end

  def test_free_suffixes
    %w[a:free b:cloud c-cloud].each { |id| assert ModelId.free_suffix?(id), id }
    refute ModelId.free_suffix?("grok-4")
  end
end

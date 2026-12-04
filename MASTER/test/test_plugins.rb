# frozen_string_literal: true

require_relative "test_helper"
require "rbconfig"

class TestPlugins < Minitest::Test
  def test_manifests_have_local_policy
    manifests = Master::Plugin.list
    assert_equal %w[air_superiority session_browser social_browser soulseek tap_probes travel_browser tts_dsp video_recordings], manifests.map(&:id)
    manifests.each { |manifest| assert Master::Plugin.policy(manifest.id).is_a?(Hash) }
  end

  def test_session_browser_policy_is_closed_by_default
    policy = Master::Plugin.policy("session_browser")
    assert_equal [], policy.fetch("allowed_hosts")
    assert_equal [true, false], [policy.fetch("session_host_bound"), policy.fetch("security_challenge_bypass")]

    plugin = Master::Plugin.load("session_browser")
    result = plugin.call(action: "status")
    assert_equal "blocked: no allowed hosts configured", result.fetch(:policy)
    assert_equal 4, result.fetch(:max_sessions)
    assert_equal %w[GET HEAD], result.fetch(:allowed_network_methods)
    assert_equal true, result.fetch(:page_scripts_execute)
    assert_equal true, result.fetch(:request_side_effects_possible)
    assert_equal "blocked", result.fetch(:form_submission)
  end

  def test_session_browser_refuses_hosts_until_operator_allowlists_them
    plugin = Master::Plugin.load("session_browser")
    assert_raises(Master::Plugin::PolicyError) do
      plugin.send(:validate_url!, "https://example.com/")
    end
  end

  def test_session_browser_normalizes_the_same_www_host_consistently
    plugin = Master::Plugin.load("session_browser")
    assert_equal "example.com", plugin.send(:canonical_host, "WWW.Example.com.")
  end

  def test_session_browser_screenshot_action_is_not_observable
    assert_equal %w[status inspect], Master::Plugin.info("session_browser").observe_actions
    assert_raises(Master::Plugin::PolicyError) do
      Master::Plugin.observe("session_browser", action: "look")
    end
  end

  def test_social_sites_are_fixed_and_https_only
    plugin = Master::Plugin.load("social_browser")
    result = plugin.call(action: "status")
    assert_equal %w[onlyfans fetlife], result[:sites].map { |site| site[:id] }
    assert_includes %w[ferrum unavailable], result[:browser]
  end

  def test_travel_status_exposes_hard_purchase_check
    result = Master::Plugin.load("travel_browser").call(action: "status")
    assert_equal true, result[:final_purchase_check]
    assert_equal true, result[:sensitive_fields_manual]
    assert_includes %w[ferrum unavailable], result[:browser]
  end

  def test_travel_final_purchase_requires_explicit_confirmation
    plugin = Master::Plugin.load("travel_browser")
    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(action: "book", session: "test", selector: "button[type=submit]", confirm_purchase: false)
    end
  end

  def test_travel_rejects_non_https
    plugin = Master::Plugin.load("travel_browser")
    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(action: "open", session: "test", url: "http://example.com")
    end
  end

  def test_travel_blocks_sensitive_fill_fields
    plugin = Master::Plugin.load("travel_browser")
    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(action: "fill", session: "test", selector: "input[name=card_number]", value: "4111111111111111")
    end
  end

  def test_social_does_not_admit_unsolicited_actions
    plugin = Master::Plugin.load("social_browser")
    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(
        action: "publish_owned",
        site: "onlyfans",
        account: "test",
        url: "https://onlyfans.com",
        message: "x",
        consent: true,
        owned_account: false,
      )
    end
  end

  def test_air_command_capture_merges_output_and_status
    plugin = Master::Plugin.load("air_superiority")
    argv, status, output = plugin.send(:capture, [RbConfig.ruby, "-e", "STDOUT.write('out'); STDERR.write('err')"])

    assert_equal [RbConfig.ruby, "-e", "STDOUT.write('out'); STDERR.write('err')"], argv
    assert status.success?
    assert_includes output, "out"
    assert_includes output, "err"
  end

  def test_air_command_capture_times_out_without_waiting_for_the_child
    plugin = Master::Plugin.load("air_superiority")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(Master::Plugin::Error) do
      plugin.send(:capture, [RbConfig.ruby, "-e", "sleep 10"], timeout: 0.1)
    end

    assert_match(/command timed out/, error.message)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 3
  end

  def test_air_refuses_unknown_actions
    plugin = Master::Plugin.load("air_superiority")
    assert_raises(Master::Plugin::PolicyError) { plugin.call(action: "inject") }
  end

  def test_air_runtime_is_truthful
    result = Master::Plugin.load("air_superiority").call(action: "status")
    assert result[:runtime]
    assert result[:wifi]
    assert result[:bluetooth]
  end

  def test_air_scan_marks_partial_results_explicitly
    plugin = Master::Plugin.load("air_superiority")
    result = plugin.send(:scan)
    assert_includes [true, false], result[:complete]
    assert result[:observed_at]
    assert_equal result[:wifi].length, result[:counts][:wifi]
    assert_equal result[:bluetooth].length, result[:counts][:bluetooth]
  end

  def test_air_analysis_uses_normalized_findings
    # Loading the plugin defines AirSuperioritySupport, whichever test ran first.
    Master::Plugin.load("air_superiority")
    analyzer = Master::Plugins::AirSuperioritySupport::Analyzer.new(observed_at: Time.at(0).utc)
    findings = analyzer.wifi([{ "bssid" => "AA:BB:CC:DD:EE:FF", "ssid" => "test" }], [])
    assert_equal "unknown_wifi", findings.first.kind
    assert_equal "advisory", findings.first.severity
    assert_equal Time.at(0).utc, findings.first.observed_at
  end

  def test_observable_actions_are_declared_by_manifest
    assert_equal %w[status inspect], Master::Plugin.info("social_browser").observe_actions
    assert_equal %w[status inspect], Master::Plugin.info("travel_browser").observe_actions
    assert_equal %w[status scan], Master::Plugin.info("air_superiority").observe_actions
  end

  def test_observe_rejects_mutating_plugin_actions
    assert_raises(Master::Plugin::PolicyError) do
      Master::Plugin.observe("social_browser", action: "publish_owned")
    end
    assert_raises(Master::Plugin::PolicyError) do
      Master::Plugin.observe("travel_browser", action: "book")
    end
  end

  def test_plugin_observe_adapter_returns_observation_result
    governor = Object.new
    governor.define_singleton_method(:permit?) { |*| Master::Result.ok(true) }
    tool = Master::Io::PluginObserve.new(governor:, event_bus: nil)
    result = tool.call(plugin: "air_superiority", action: "status", args: {})
    assert result.ok?
    assert_equal "air_superiority", result.value!.fetch(:plugin)
  end

  def test_plugin_observe_rejects_non_object_arguments
    governor = Object.new
    governor.define_singleton_method(:permit?) { |*| Master::Result.ok(true) }
    tool = Master::Io::PluginObserve.new(governor:, event_bus: nil)
    result = tool.call(plugin: "air_superiority", action: "status", args: [])
    refute result.ok?
    assert_equal :validation, result.category
  end
  # login used to quit the browser right after its screenshot, so there was nothing to log
  # into. It now holds the window until the operator closes it or the hold runs out.
  def test_login_holds_until_the_window_is_closed_and_a_zero_hold_returns_at_once
    require "ferrum"
    plugin = Master::Plugin.load("social_browser")
    untouched = Object.new
    untouched.define_singleton_method(:current_url) { raise "a zero hold must not poll the page" }
    closed = Object.new
    closed.define_singleton_method(:current_url) { raise Ferrum::Error, "window closed" }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    plugin.send(:wait_for_operator, untouched, 0)
    plugin.send(:wait_for_operator, closed, 60)

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
  end

  # The Core broker must reach every adapter that used to launch Chromium itself,
  # so no plugin keeps a private process path once a broker is threaded in. A fake
  # broker records leases and attaches a narrow stand-in session; no CDP URL or
  # Ferrum browser object crosses into the plugin test.
  class FakeBroker
    Lease = Data.define(:id, :host)

    class Attachment
      def create_page
        Object.new.tap { |page| page.define_singleton_method(:go_to) { |_| } }
      end

      def quit(wait: true) = true
    end

    attr_reader :opened, :closed, :attached

    def initialize
      @opened = []
      @closed = []
      @attached = []
    end

    def open(host:, url: nil, ttl_seconds: nil, profile: nil, persistent: false, headless: true)
      id = "lease-#{@opened.size + 1}"
      @opened << { host:, url:, profile:, persistent:, headless: }
      Lease.new(id:, host:)
    end

    def attach(id, **options)
      @attached << { id:, **options }
      Attachment.new
    end

    def close(id)
      @closed << id
      true
    end
  end

  def test_session_browser_leases_its_process_from_the_injected_broker
    broker = FakeBroker.new
    plugin = Master::Plugin.load("session_browser", services: { browser_broker: broker })
    plugin.define_singleton_method(:require_ferrum!) { true }
    plugin.define_singleton_method(:transport) do
      Object.new.tap { |t| t.define_singleton_method(:secure_page) { |*, **| true } }
    end

    plugin.send(:with_browser, Dir.mktmpdir, "example.com", headless: true) { |_| }

    assert_equal "example.com", broker.opened.first[:host]
    assert_equal ["lease-1"], broker.attached.map { |row| row[:id] }
    assert_equal ["lease-1"], broker.closed
  end

  def test_travel_browser_leases_from_the_broker_once_it_has_a_host
    broker = FakeBroker.new
    plugin = Master::Plugin.load("travel_browser", services: { browser_broker: broker })
    plugin.define_singleton_method(:require_ferrum!) { true }
    plugin.define_singleton_method(:session_root) { Dir.mktmpdir }

    plugin.send(:with_browser, session: "trip", headless: false, url: "https://example.com/book") { |_| }

    assert_equal "example.com", broker.opened.first[:host]
    assert_equal ["lease-1"], broker.attached.map { |row| row[:id] }
    assert_equal ["lease-1"], broker.closed
  end

  def test_travel_browser_refuses_to_start_without_a_validated_host
    broker = FakeBroker.new
    plugin = Master::Plugin.load("travel_browser", services: { browser_broker: broker })
    plugin.define_singleton_method(:require_ferrum!) { true }
    plugin.define_singleton_method(:session_root) { Dir.mktmpdir }

    assert_raises(Master::Plugin::PolicyError) do
      plugin.send(:with_browser, session: "trip", headless: false) { |_| flunk "must not start an unbound browser" }
    end

    assert_empty broker.opened
    assert_empty broker.closed
  end

  def test_session_browser_refuses_to_start_without_the_core_owned_broker
    plugin = Master::Plugin.load("session_browser")
    plugin.define_singleton_method(:require_ferrum!) { flunk "must refuse before loading Ferrum" }

    assert_raises(Master::Plugin::PolicyError) do
      plugin.send(:with_browser, Dir.mktmpdir, "example.com",
                  url: "https://example.com/", headless: true) { flunk "must not start a browser" }
    end
  end

  def test_social_browser_refuses_to_start_without_the_core_owned_broker
    plugin = Master::Plugin.load("social_browser")
    plugin.define_singleton_method(:resolve_runtime) { |_| "linux" }
    plugin.define_singleton_method(:account_root) { Dir.mktmpdir }

    assert_raises(Master::Plugin::PolicyError) do
      plugin.send(:with_browser, site: "fetlife", account: "test",
                  url: "https://fetlife.com/home", headless: true, runtime: "linux") do
        flunk "must not start a browser"
      end
    end
  end

  def test_session_browser_broker_keeps_its_private_profile
    broker = FakeBroker.new
    plugin = Master::Plugin.load("session_browser", services: { browser_broker: broker })
    plugin.define_singleton_method(:require_ferrum!) { true }
    plugin.define_singleton_method(:transport) do
      Object.new.tap { |t| t.define_singleton_method(:secure_page) { |*, **| true } }
    end

    plugin.send(:with_browser, Dir.mktmpdir, "example.com",
                url: "https://example.com/", headless: true) { |_| }

    assert_match %r{/profile\z}, broker.opened.first[:profile]
    assert_equal true, broker.opened.first[:persistent]
    assert_equal ["lease-1"], broker.attached.map { |row| row[:id] }
    assert_equal ["lease-1"], broker.closed
  end

  def test_social_browser_leases_the_provider_host_from_the_broker
    broker = FakeBroker.new
    plugin = Master::Plugin.load("social_browser", services: { browser_broker: broker })
    plugin.define_singleton_method(:require_ferrum!) { true }
    plugin.define_singleton_method(:resolve_runtime) { |_| "linux" }
    plugin.define_singleton_method(:account_root) { Dir.mktmpdir }

    plugin.send(:with_browser, site: "fetlife", account: "me",
                               url: "https://fetlife.com/home", headless: true, runtime: "linux") { |_| }

    assert_equal "fetlife.com", broker.opened.first[:host]
    assert_equal ["lease-1"], broker.attached.map { |row| row[:id] }
    assert_equal ["lease-1"], broker.closed
  end

  def with_soulseek_env(values)
    previous = values.to_h { |key, _| [key, ENV[key]] }
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    previous&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def test_soulseek_is_registered_and_closed_without_an_api_key
    assert_includes Master::Plugin.list.map(&:id), "soulseek"
    result = with_soulseek_env("MASTER_SLSKD_API_KEY" => nil) do
      Master::Plugin.load("soulseek").call(action: "status")
    end
    refute result.fetch(:configured)
    refute result.fetch(:connected)
    assert_includes result.fetch(:required_env), "MASTER_SLSKD_API_KEY"
  end

  def test_soulseek_accepts_only_loopback_http_or_pinned_public_https
    plugin = Master::Plugin.load("soulseek")
    with_soulseek_env("MASTER_SLSKD_URL" => "http://example.com:5030") do
      assert_raises(Master::Plugin::PolicyError) { plugin.send(:endpoint_uri) }
    end
    with_soulseek_env("MASTER_SLSKD_URL" => "http://127.0.0.1:5030") do
      assert_equal "127.0.0.1", plugin.send(:endpoint_uri).hostname
    end
  end

  def test_soulseek_discovery_submits_bounded_deduplicated_queries
    plugin = Master::Plugin.load("soulseek")
    ids = %w[
      9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55
      9d7c19c9-9de7-4b87-9f79-79b1c0a7bd56
    ]
    calls = []
    plugin.define_singleton_method(:api_request) do |method, path, payload = nil|
      calls << [method, path, payload]
      { "id" => ids.fetch(calls.length - 1), "state" => "InProgress" }
    end

    result = plugin.call(action: "discover", queries: ["J Dilla", "Hugh Mundell", "J Dilla"])
    assert_equal 2, result.fetch(:submitted)
    assert_equal ["J Dilla", "Hugh Mundell"], result.fetch(:searches).map { |row| row.fetch(:query) }
    assert_equal 2, calls.length
    assert calls.all? { |method, path, _| method == :post && path == "searches" }
  end

  def test_soulseek_discovery_rejects_more_than_twenty_queries_before_network_access
    plugin = Master::Plugin.load("soulseek")
    plugin.define_singleton_method(:api_request) { |*| flunk "invalid discovery must not contact slskd" }

    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(action: "discover", queries: Array.new(21, "recording"))
    end
  end

  def test_soulseek_ranks_candidates_without_claiming_quality_verification
    plugin = Master::Plugin.load("soulseek")
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    plugin.define_singleton_method(:api_request) do |_method, _path, _payload = nil|
      [{
        "username" => "peer-a",
        "hasFreeUploadSlot" => true,
        "files" => [{
          "filename" => "A/Break.flac", "size" => 12_000_000,
          "sampleRate" => 96_000, "bitDepth" => 24, "isLocked" => false
        }],
      }, {
        "username" => "peer-b",
        "hasFreeUploadSlot" => false,
        "files" => [{
          "filename" => "B/Break.mp3", "size" => 320_000,
          "sampleRate" => 44_100, "bitDepth" => 16, "bitRate" => 320, "isLocked" => false
        }]
      }]
    end

    result = plugin.call(action: "rank", search_id: id)
    rows = result.fetch(:results)
    assert_equal ["A/Break.flac", "B/Break.mp3"], rows.map { |row| row.fetch(:filename) }
    assert_operator rows.first.fetch(:candidate_priority_score), :>, rows.last.fetch(:candidate_priority_score)
    refute rows.any? { |row| row.fetch(:quality_verified) }
    assert_equal "filename_and_unverified_peer_metadata", rows.first.fetch(:ranking_basis)
  end

  def test_soulseek_analyze_uses_studio_wav_decoder_read_only
    require "tmpdir"
    sample_rate = 22_050
    samples = Array.new(sample_rate) do |index|
      index < 20 ? 32_767 : (Math.sin(2 * Math::PI * 440 * index / sample_rate) * 20_000).round
    end
    pcm = samples.pack("s<*")
    fmt = ["fmt ", 16, 1, 1, sample_rate, sample_rate * 2, 2, 16].pack("a4VvvVVvv")
    data = ["data", pcm.bytesize].pack("a4V") + pcm
    chunks = fmt + data

    Dir.mktmpdir("soulseek-analyze") do |root|
      wav = File.join(root, "approved-sample.wav")
      File.binwrite(wav, "RIFF" + [4 + chunks.bytesize].pack("V") + "WAVE" + chunks)
      before = Digest::SHA256.file(wav).hexdigest
      result = Master::Plugin.load("soulseek").call(action: "analyze", path: wav)
      assert_equal true, result.fetch(:decoded)
      assert_equal before, result.fetch(:sha256)
      assert_equal "RIFF/WAVE", result.dig(:metadata, :container)
      assert_equal 22_050, result.dig(:metadata, :sample_rate_hz)
      assert_equal 16, result.dig(:metadata, :bits_per_sample)
      assert result.dig(:analysis, "signal").key?("peak_dbfs")
      assert_equal before, Digest::SHA256.file(wav).hexdigest
      assert_raises(Master::Plugin::PolicyError) do
        Master::Plugin.load("soulseek").call(action: "analyze", path: wav, max_duration: 31)
      end
    end
  end

  def test_soulseek_search_returns_the_server_search_id
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    plugin = Master::Plugin.load("soulseek")
    observed = nil
    plugin.define_singleton_method(:api_request) do |method, path, payload = nil|
      observed = [method, path, payload]
      { "id" => id, "state" => "InProgress" }
    end

    result = plugin.call(action: "search", query: "J Dilla Jay Dee")
    assert_equal id, result.fetch(:search_id)
    assert_equal [:post, "searches"], observed.first(2)
    assert_equal "J Dilla Jay Dee", observed[2].fetch(:searchText)
  end

  def test_soulseek_results_expose_audio_files_only
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    plugin = Master::Plugin.load("soulseek")
    requests = []
    plugin.define_singleton_method(:api_request) do |method, path, _payload = nil|
      requests << [method, path]
      SOULSEEK_RESPONSES
    end

    result = plugin.call(action: "results", search_id: id)
    assert_equal [[:get, "searches/#{id}/responses"]], requests
    assert_equal 1, result.fetch(:files)
    assert_equal "selector", result.fetch(:results).first.fetch(:username)
    assert_equal "Dilla/Donuts/01 Workinonit.flac", result.fetch(:results).first.fetch(:filename)
  end

  SOULSEEK_RESPONSES = [{
    "username" => "selector",
    "hasFreeUploadSlot" => true,
    "files" => [
      { "filename" => "Dilla/Donuts/01 Workinonit.flac", "size" => 12_000, "bitRate" => 900, "isLocked" => false },
      { "filename" => "Dilla/Locked/02 Locked.flac", "size" => 13_000, "isLocked" => true },
      { "filename" => "Dilla/cover.jpg", "size" => 1_000 },
    ],
    "lockedFiles" => [
      { "filename" => "Dilla/Private/03 Private.flac", "size" => 14_000, "isLocked" => true },
    ],
  }].freeze

  def test_soulseek_queue_requires_consent_and_a_policy_rights_basis
    plugin = Master::Plugin.load("soulseek")
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    args = {
      search_id: id, username: "peer", filename: "Album/01 Track.flac",
      size: 12_000, rights_basis: "artist_authorized"
    }
    assert_raises(Master::Plugin::PolicyError) { plugin.call(action: "queue", **args) }
    bad_basis = args.merge(consent: true, rights_basis: "personal_use")
    assert_raises(Master::Plugin::PolicyError) { plugin.call(action: "queue", **bad_basis) }
  end

  def test_soulseek_queue_submits_only_the_exact_single_selected_result
    plugin = Master::Plugin.load("soulseek")
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    calls = []
    plugin.define_singleton_method(:api_request) do |method, path, payload = nil|
      calls << [method, path, payload]
      if method == :get
        [{ "username" => "peer", "files" => [{ "filename" => "Album/01 Track.flac", "size" => 12_000 }] }]
      else
        { "batch" => { "id" => "batch-1" } }
      end
    end

    result = plugin.call(
      action: "queue", search_id: id, username: "peer",
      filename: "Album/01 Track.flac", size: 12_000,
      rights_basis: "artist_authorized", consent: true
    )
    assert_equal true, result.fetch(:submitted)
    assert_equal "batch-1", result.fetch(:batch_id)
    assert_equal 1, calls.last[2].fetch(:files).length
    assert_equal "Album/01 Track.flac", calls.last[2].fetch(:files).first.fetch(:filename)
  end

  def test_soulseek_queue_refuses_a_locked_search_file
    plugin = Master::Plugin.load("soulseek")
    id = "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55"
    posted = false
    plugin.define_singleton_method(:api_request) do |method, _path, _payload = nil|
      posted = true if method == :post
      [{
        "username" => "peer",
        "files" => [{ "filename" => "Album/Locked.flac", "size" => 12_000, "isLocked" => true }]
      }]
    end

    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(
        action: "queue", search_id: id, username: "peer",
        filename: "Album/Locked.flac", size: 12_000,
        rights_basis: "artist_authorized", consent: true
      )
    end
    refute posted
  end

  def test_soulseek_queue_rejects_fractional_file_sizes
    plugin = Master::Plugin.load("soulseek")

    assert_raises(Master::Plugin::PolicyError) do
      plugin.call(
        action: "queue", search_id: "9d7c19c9-9de7-4b87-9f79-79b1c0a7bd55",
        username: "peer", filename: "Album/01 Track.flac", size: 12_000.5,
        rights_basis: "artist_authorized", consent: true
      )
    end
  end

  def test_soulseek_rejects_path_traversal
    plugin = Master::Plugin.load("soulseek")
    assert_raises(Master::Plugin::PolicyError) { plugin.send(:clean_remote_filename, "../outside.mp3") }
    assert_raises(Master::Plugin::PolicyError) { plugin.send(:clean_remote_filename, "/absolute.mp3") }
    refute plugin.send(:audio_file?, "cover.jpg")
  end

  def test_soulseek_library_inventory_and_gap_matching_are_read_only
    require "tmpdir"
    require "fileutils"
    Dir.mktmpdir("soulseek-library") do |root|
      FileUtils.mkdir_p(File.join(root, "J Dilla"))
      File.write(File.join(root, "J Dilla", "Donuts.flac"), "audio")
      File.write(File.join(root, "readme.txt"), "not audio")
      plugin = Master::Plugin.load("soulseek")
      inventory = plugin.call(action: "library", path: root)
      assert_equal 1, inventory.fetch(:tracks)
      assert_equal ".flac", inventory.fetch(:extensions).keys.first
      gaps = plugin.call(action: "gaps", path: root, queries: ["J Dilla", "Hugh Mundell"])
      assert_equal ["J Dilla"], gaps.fetch(:present)
      assert_equal ["Hugh Mundell"], gaps.fetch(:missing)
    end
  end

  def test_soulseek_manifest_audit_compares_exports_and_ignores_markdown_fences
    require "tmpdir"
    Dir.mktmpdir("soulseek-manifests") do |root|
      first = File.join(root, "first.txt")
      second = File.join(root, "second.md")
      File.write(first, "reggae_dub/\nreggae_dub/release/\nreggae_dub/release/01_track.mp3\nreggae_dub/release/cover.jpg\n")
      File.write(second, "reggae_dub/release/01_track.mp3\nreggae_dub/release/01_track.mp3\nworld/ethiopia/01_song.flac\n#{0x60.chr * 3}\n")
      result = Master::Plugin.load("soulseek").call(action: "manifest", paths: [first, second])
      assert_equal 1, result.fetch(:sources).first.fetch(:audio_files)
      assert_equal 2, result.fetch(:sources).last.fetch(:audio_files)
      assert_equal 1, result.fetch(:sources).last.fetch(:duplicate_entries)
      assert_equal 1, result.fetch(:comparisons).first.fetch(:exact_shared_audio_paths)
    end
  end

  def test_soulseek_catalogue_export_requires_consent_and_stays_outside_library
    require "tmpdir"
    require "fileutils"
    require "json"
    Dir.mktmpdir("soulseek-catalog") do |root|
      library = File.join(root, "Music")
      album = File.join(library, "J Dilla - Donuts (2006)")
      FileUtils.mkdir_p(album)
      track = File.join(album, "01 Workinonit.flac")
      File.binwrite(track, "read-only-fixture")
      unknown_album = File.join(library, "Unidentified Release")
      FileUtils.mkdir_p(unknown_album)
      File.binwrite(File.join(unknown_album, "track.flac"), "intentional-short-fixture")
      output = File.join(root, "catalog.json")
      plugin = Master::Plugin.load("soulseek")

      assert_raises(Master::Plugin::PolicyError) do
        plugin.call(action: "catalog", path: library, output_path: output)
      end
      assert_raises(Master::Plugin::PolicyError) do
        plugin.call(action: "catalog", path: library, output_path: File.join(library, "catalog.json"), consent: true)
      end

      result = plugin.call(action: "catalog", path: library, output_path: output, consent: true)
      document = JSON.parse(File.read(output))
      assert_equal 2, result.fetch(:tracks)
      assert_equal 2, document.fetch("summary").fetch("album_folders")
      identified = document.fetch("albums").find { |album| album.fetch("artist_hint") == "J Dilla" }
      assert_equal "Donuts", identified.fetch("album_title_hint")
      assert_equal "2006", identified.fetch("year_hint")
      assert_equal "Workinonit", identified.fetch("tracks").first.fetch("title_hint")
      gaps = document.fetch("summary").fetch("metadata_gaps")
      assert_equal 1, gaps.fetch("folders_without_artist_hint")
      assert_equal 1, gaps.fetch("folders_without_year_hint")
      assert_equal 1, gaps.fetch("tracks_without_track_number_hint")
      assert_equal "read-only-fixture", File.binread(track)
    end
  end

  def test_soulseek_duplicate_detection_separates_name_candidates_from_sha256_matches
    require "tmpdir"
    require "fileutils"
    Dir.mktmpdir("soulseek-duplicates") do |root|
      %w[A B C].each { |directory| FileUtils.mkdir_p(File.join(root, directory)) }
      File.binwrite(File.join(root, "A", "01 Rhythm.mp3"), "aaaaaa")
      File.binwrite(File.join(root, "B", "01 Rhythm.mp3"), "aaaaaa")
      File.binwrite(File.join(root, "C", "01 Rhythm.mp3"), "bbbbbb")
      plugin = Master::Plugin.load("soulseek")

      candidates = plugin.call(action: "duplicates", path: root)
      exact = plugin.call(action: "duplicates", path: root, mode: "sha256")
      assert_equal 1, candidates.fetch(:groups)
      assert_equal 3, candidates.fetch(:files_in_groups)
      assert_equal 1, exact.fetch(:groups)
      assert_equal 2, exact.fetch(:files_in_groups)
      assert_equal 6, exact.fetch(:reclaimable_bytes_if_deduplicated)
    end
  end

  def test_soulseek_quality_triage_reports_structure_without_decoding_audio
    require "tmpdir"
    require "fileutils"
    Dir.mktmpdir("soulseek-quality") do |root|
      File.binwrite(File.join(root, "empty.mp3"), "")
      File.binwrite(File.join(root, "tiny.mp3"), "123456")
      File.binwrite(File.join(root, "full.flac"), "x" * (70 * 1024))
      result = Master::Plugin.load("soulseek").call(action: "quality", path: root)
      assert_equal 1, result.fetch(:empty_files)
      assert_equal 1, result.fetch(:unusually_small_files)
      assert_equal 1, result.fetch(:format_classes).fetch(:lossless_common_extensions)
      assert_equal 2, result.fetch(:format_classes).fetch(:lossy_common_extensions)
      assert_equal "Structural triage only. Small files may be short clips or intentional samples; file extension does not establish bitrate or fidelity. No audio was decoded or changed.", result.fetch(:note)
    end
  end

end

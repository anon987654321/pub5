# frozen_string_literal: true

require_relative "test_helper"
require "json"

# The broker is the one owner of a Chromium process and its session lease, so
# its contract is the boundary an adapter cannot cross: it may not start a
# browser without the capability, may not attach to or stop a lease it did not
# receive, may not widen the host it was bound to, and may not leave a child
# process behind when the conversation ends. Every case below drives a real
# broker against a scripted engine, so the assertions are about the broker's own
# decisions rather than about Chromium.
class BrowserBrokerTest < Minitest::Test
  Broker = Master::Io::BrowserBroker
  Caps = Master::Core::Capabilities

  # A scripted engine: records start/stop calls and hands back a handle whose
  # fields the broker treats as opaque. No process, no CDP, no Chrome.
  class FakeEngine
    attr_reader :started, :stopped

    def initialize(cdp_url: "ws://127.0.0.1:9222/devtools/browser/fake", fail_on_start: false)
      @started = []
      @stopped = []
      @cdp_url = cdp_url
      @fail_on_start = fail_on_start
    end

    def start(host:, lease_id:, profile: nil, persistent: false, headless: true)
      raise Broker::Denied, "engine refused" if @fail_on_start

      @started << { host:, lease_id:, profile:, persistent:, headless: }
      Broker::Handle.new(pid: 4242, pgroup: true, cdp_url: @cdp_url,
                         profile_dir: profile || "/tmp/fake-#{lease_id}", host:,
                         persistent:)
    end

    def stop(handle)
      @stopped << handle
      true
    end
  end

  class FakeNetwork
    attr_reader :intercepted, :idle_timeouts

    def initialize
      @intercepted = false
      @idle_timeouts = []
    end

    def intercept = (@intercepted = true)
    def wait_for_idle(timeout:) = (@idle_timeouts << timeout)
  end

  class FakeNode
    def text = "Example link"
    def tag_name = "A"
    def attribute(name) = (name == "href" ? "https://example.com/next" : nil)
    def property(name) = name == "innerHTML" ? "Example link" : nil
    def visible? = true
    def click = :clicked
    def focus = self
    def set(value) = value
    def type(value, *_keys) = value
  end

  class FakeRequest
    attr_reader :aborted

    def url = "https://example.com/resource"
    def method = "GET"
    def headers = { "accept" => "text/html", "authorization" => "must-not-leak" }
    def abort = (@aborted = true)
    def respond(**_options) = true
  end

  class FakePage
    attr_reader :commands, :network, :navigations, :evaluated

    def initialize
      @commands = []
      @network = FakeNetwork.new
      @navigations = []
      @evaluated = []
    end

    def url = "https://example.com/"
    def title = "Example"
    def body = "Example page"
    def command(name, **args) = (@commands << [name, args])
    def evaluate(script)
      @evaluated << script
      JSON.generate("url" => url, "title" => title, "text" => body, "links" => [])
    end
    def go_to(value) = (@navigations << value)
    def at_css(_selector) = FakeNode.new
    def css(_selector) = [FakeNode.new]
    def on(_event, &block) = (@request_callback = block)
    def fire_request(request) = @request_callback&.call(request)
    def screenshot(format:, encoding:, full: false)
      raise "unexpected screenshot format" unless format == "png" && encoding == :base64

      Base64.strict_encode64(Broker::PNG_MAGIC + "fake-png".b)
    end
  end

  class FakeFerrumBrowser
    attr_reader :created_pages, :quit_calls

    def initialize(page)
      @page = page
      @created_pages = 0
      @quit_calls = []
    end

    def create_page
      @created_pages += 1
      @page
    end

    def quit(wait: true)
      @quit_calls << wait
      true
    end
  end

  def broker(capabilities: Caps.for(:fix), engine: FakeEngine.new, ledger: nil, **opts)
    Broker.new(capabilities:, engine:, ledger:, **opts)
  end

  def test_only_corebridge_builds_a_broker_from_the_current_capability_set
    builder = File.read(File.join(Master::ROOT, "lib", "builder.rb"))
    bridge = File.read(File.join(Master::ROOT, "lib", "cli", "core_bridge.rb"))

    refute_includes builder, "build_browser_broker"
    refute_includes builder, "Capabilities.for(:fix)"
    assert_includes bridge, "return unless capabilities.allow?(:browser)"
    assert_includes bridge, "Master::Io::BrowserBroker.new("
    assert_includes bridge, "capabilities:,"
    assert_includes bridge, "browser_scope_binding.with(browser, &fold)"
    assert_includes builder, "browser_broker_binding:"
    agent_boot = File.read(File.join(Master::ROOT, "lib", "builder", "ai_boot.rb"))
    assert_includes agent_boot, "browser_broker: infra[:browser_broker]"
    refute_includes agent_boot, "browser_broker_binding",
                    "the binder must not be placed in agent/plugin services"
  end

  def test_all_six_production_adapters_use_the_narrow_broker_session
    adapters = {
      "lib/io/web_browse.rb" => ["@broker.open", "@broker.attach(lease.id", "Core-owned browser broker is unavailable"],
      "lib/io/browser_agent.rb" => ["@broker.open", "@broker.attach(lease.id", "Core-owned browser broker is unavailable"],
      "lib/io/web_chat.rb" => ["@broker.open", "@broker.attach(lease.id", "Core-owned browser broker is unavailable"],
      "plugins/session_browser/session_browser.rb" => ["owner.open", "owner.attach(lease.id", "Core-owned browser broker is unavailable"],
      "plugins/social_browser/social_browser.rb" => ["owner.open", "owner.attach(lease.id"],
      "plugins/travel_browser/travel_browser.rb" => ["owner.open", "owner.attach(lease.id"],
    }

    adapters.each do |relative, required|
      source = File.read(File.join(Master::ROOT, relative))
      required.each { |needle| assert_includes source, needle, "#{relative} lost its broker gate" }
      refute_includes source, "Ferrum::Browser.new",
                      "#{relative} must never receive or construct a raw Ferrum browser"
      refute_includes source, "lease.cdp_url",
                      "#{relative} must never receive the CDP bearer endpoint"
      refute_includes source, "page.evaluate(",
                      "#{relative} must use the broker's fixed page-observation operation"
      refute_includes source, "page.command(",
                      "#{relative} must not issue arbitrary CDP commands"
      refute_includes source, "Process.spawn",
                      "#{relative} must never start a process outside BrowserBroker"
      refute_includes source, "Process.fork",
                      "#{relative} must never fork a process outside BrowserBroker"
    end

    broker_source = File.read(File.join(Master::ROOT, "lib", "io", "browser_broker.rb"))
    assert_includes broker_source, "Process.spawn",
                    "BrowserBroker is the sole owner of Chromium process creation"
    assert_includes broker_source, "Ferrum::Browser.new(**options)",
                    "only the broker attaches to the private CDP endpoint"
    assert_includes broker_source, "class Attachment"
    assert_includes broker_source, "class Page"
    refute_match(/Lease = Data\.define\([^\n]*cdp_url/, broker_source)
  end

  def test_all_six_adapters_release_the_broker_even_when_driver_quit_raises
    adapters = {
      "lib/io/web_browse.rb" => ["browser&.quit", "@broker&.close(lease.id)"],
      "lib/io/browser_agent.rb" => ["browser&.quit", "@broker&.close(lease.id)"],
      "lib/io/web_chat.rb" => ["cleanup_browser(browser)", "@broker.close(lease.id)"],
      "plugins/session_browser/session_browser.rb" => ["browser&.quit", "owner&.close(lease.id)"],
      "plugins/social_browser/social_browser.rb" => ["browser&.quit", "owner&.close(lease.id)"],
      "plugins/travel_browser/travel_browser.rb" => ["browser&.quit", "owner&.close(lease.id)"],
    }

    adapters.each do |relative, (driver_cleanup, broker_release)|
      source = File.read(File.join(Master::ROOT, relative))
      driver_index = source.index(driver_cleanup)
      release_index = source.index(broker_release)

      refute_nil driver_index, "#{relative} must attempt driver cleanup"
      refute_nil release_index, "#{relative} must release its broker lease"
      assert_operator driver_index, :<, release_index
      assert_includes source[driver_index...release_index], "ensure",
                      "#{relative} must release its lease even if driver cleanup raises"
    end
  end

  def test_scoped_broker_is_unavailable_outside_the_active_core_fiber
    binding = nil
    scope = Broker::Scope.new { |core_binding| binding = core_binding }
    refute_respond_to scope, :with
    refute scope.available?
    assert_empty scope.sessions
    assert_equal 0, scope.size
    assert_raises(Broker::Denied) { scope.open(host: "example.com") }

    engine = FakeEngine.new
    active = broker(engine:)
    lease_id = nil
    binding.with(active) do
      assert scope.available?
      other_fiber_availability = nil
      Fiber.new { other_fiber_availability = scope.available? }.resume
      refute other_fiber_availability, "another fibre must not inherit this operation's browser authority"
      lease = scope.open(host: "example.com")
      lease_id = lease.id
      assert_equal 1, scope.size
      assert_equal [lease.id], scope.sessions
      assert scope.close(lease.id)
    end

    refute scope.available?
    assert_equal 0, scope.size
    assert_equal 1, engine.stopped.size
    refute_nil lease_id
  end

  def test_scope_exposes_only_broker_validated_screenshot_bytes_for_its_active_lease
    binding = nil
    scope = Broker::Scope.new { |core_binding| binding = core_binding }
    engine = FakeEngine.new
    active = broker(engine:, destination_check: ->(_url) { true })
    png = Broker::PNG_MAGIC + "fixture".b

    binding.with(active) do
      lease = scope.open(host: "example.com")
      evidence = scope.screenshot(lease.id, png)

      assert_equal lease.id, evidence.fetch(:lease_id)
      assert_equal "image/png", evidence.fetch(:media_type)
      assert_equal png, evidence.fetch(:bytes)
      assert_raises(Broker::Denied) { scope.screenshot(lease.id, "not png") }
      assert scope.close(lease.id)
    end

    assert_raises(Broker::Denied) { scope.screenshot("expired", png) }
  end

  def test_a_binder_for_another_scope_cannot_authorize_the_injected_scope
    host_scope_binding = nil
    host_scope = Broker::Scope.new { |core_binding| host_scope_binding = core_binding }
    separate_scope_binding = nil
    Broker::Scope.new { |core_binding| separate_scope_binding = core_binding }

    fake = broker
    separate_scope_binding.with(fake) do
      refute host_scope.available?
      assert_raises(Broker::Denied) { host_scope.open(host: "example.com") }
    end
    refute host_scope.available?
    refute_nil host_scope_binding
  end

  def test_a_context_without_the_capability_cannot_open_a_session
    engine = FakeEngine.new
    refused = broker(capabilities: Caps.read_only, engine:)

    error = assert_raises(Broker::Denied) { refused.open(host: "example.com") }

    assert_match(/capability refused/, error.message)
    assert_empty engine.started, "a refused context must not start a browser"
    refute refused.available?
  end

  def test_adapters_receive_only_the_broker_attachment_and_page_facades
    require "ferrum"
    engine = FakeEngine.new
    b = broker(engine:, destination_check: ->(_url) { true })
    lease = b.open(host: "example.com", url: "https://example.com/")
    raw_page = FakePage.new
    raw_browser = FakeFerrumBrowser.new(raw_page)
    factory = Object.new
    received_options = nil
    factory.define_singleton_method(:new) do |**options|
      received_options = options
      raw_browser
    end

    original = Ferrum::Browser
    Ferrum.send(:remove_const, :Browser)
    Ferrum.const_set(:Browser, factory)
    attachment = b.attach(lease.id, timeout: 12, window_size: [1280, 800])
    page = attachment.create_page

    assert_instance_of Broker::Attachment, attachment
    assert_equal 1, raw_browser.created_pages
    assert_equal 12.0, received_options.fetch(:timeout)
    assert_equal [1280, 800], received_options.fetch(:window_size)
    refute_respond_to attachment, :process
    refute_respond_to attachment, :ws_url
    refute_respond_to page, :command
    refute_respond_to page, :evaluate
    refute_respond_to page, :network_object
    assert_equal "https://example.com/", page.url
    assert_equal "Example", page.snapshot.fetch("title")
    assert_raises(Broker::Denied) { page.go_to("https://other.example/") }
    assert_same page, page.go_to("https://example.com/next")
    assert_equal ["https://example.com/next"], raw_page.navigations
    assert_equal Broker::PNG_MAGIC + "fake-png".b, page.screenshot
    assert_raises(Broker::Denied) { page.screenshot(format: "jpeg") }
    page.harden_network
    page.network.intercept
    assert_equal [Broker::Page::NETWORK_SANDBOX_SCRIPT, true],
                 [raw_page.commands.first.last.fetch(:source), raw_page.network.intercepted]
    assert_equal [Broker::Page::SNAPSHOT_SCRIPT], raw_page.evaluated
    assert_equal ["Page.addScriptToEvaluateOnNewDocument", "Network.setCacheDisabled", "Network.setBypassServiceWorker"],
                 raw_page.commands.map(&:first)
    assert_raises(Broker::Denied) { page.on(:response) {} }
    node = page.at_css("a")
    focus = node.focus
    assert_equal "Example link", node.text
    assert_equal "A", node.tag_name
    assert_equal true, node.click
    assert_equal ["Example link"], page.css("a").map(&:text)
    refute_respond_to node, :node
    refute_respond_to node, :native

    captured_request = nil
    page.on(:request) { |request| captured_request = request }
    raw_page.fire_request(FakeRequest.new)
    assert_equal "https://example.com/resource", captured_request.url
    assert_equal "GET", captured_request.method
    assert_equal({ "accept" => "text/html" }, captured_request.headers)

    assert b.close(lease.id)
    assert_raises(Broker::Denied) { attachment.create_page }
    assert_raises(Broker::Denied) { page.url }
    assert_raises(Broker::Denied) { page.title }
    assert_raises(Broker::Denied) { page.body }
    assert_raises(Broker::Denied) { page.at_css("a") }
    assert_raises(Broker::Denied) { page.css("a") }
    assert_raises(Broker::Denied) { page.snapshot }
    assert_raises(Broker::Denied) { page.harden_network }
    assert_raises(Broker::Denied) { page.network.intercept }
    assert_raises(Broker::Denied) { page.network.wait_for_idle(timeout: 1) }
    assert_raises(Broker::Denied) { node.text }
    assert_raises(Broker::Denied) { node.click }
    assert_raises(Broker::Denied) { focus.type("stale input") }
    assert_raises(Broker::Denied) { captured_request.abort }
  ensure
    attachment&.quit
    b&.close(lease.id) if lease
    if defined?(original) && original
      Ferrum.send(:remove_const, :Browser) if Ferrum.const_defined?(:Browser, false)
      Ferrum.const_set(:Browser, original)
    end
  end

  def test_a_lease_carries_no_pid_and_cannot_be_stopped_by_an_unprivileged_caller
    engine = FakeEngine.new
    b = broker(engine:)
    lease = b.open(host: "example.com")

    refute_respond_to lease, :pid
    refute_respond_to lease, :profile_dir
    assert_equal "example.com", lease.host
    assert lease.id.frozen?
    assert lease.host.frozen?
    assert_raises(FrozenError) { lease.id.replace("other-lease") }
    assert_raises(FrozenError) { lease.host.replace("other.example") }
    refute_respond_to lease, :cdp_url
    refute_includes lease.inspect, "ws://"
    refute_includes JSON.generate(lease), "ws://"

    refute b.close("not-a-lease"), "an unknown lease id must not stop anything"
    assert_empty engine.stopped, "an unknown lease id must not stop anything"
    assert b.close(lease.id)
    assert_equal 1, engine.stopped.size
  end

  def test_lease_is_revoked_as_process_shutdown_begins
    engine = FakeEngine.new
    b = broker(engine:)
    lease = b.open(host: "example.com")
    stop_entered = Queue.new
    release_stop = Queue.new
    original_stop = engine.method(:stop)
    engine.define_singleton_method(:stop) do |handle|
      stop_entered << true
      release_stop.pop
      original_stop.call(handle)
    end

    closer = Thread.new { b.close(lease.id) }
    stop_entered.pop

    assert_raises(Broker::Denied) { b.assert_active!(lease.id) }
    assert_equal 1, b.size, "the process handle remains owned until shutdown completes"

    release_stop << true
    assert_equal true, closer.value
    assert_equal 1, engine.stopped.size
  ensure
    release_stop << true if release_stop && closer&.alive?
    closer&.join
  end

  def test_process_stop_is_attempted_when_the_stop_receipt_fails
    engine = FakeEngine.new
    ledger = lambda do |event:, phase:, **|
      raise "receipt unavailable" if event == :browser_stop && phase == :after
    end
    b = broker(engine:, ledger:)
    lease = b.open(host: "example.com")

    error = assert_raises(Broker::Denied) { b.close(lease.id) }

    assert_match(/stop receipt failed/, error.message)
    assert_equal 1, engine.stopped.size
    assert_equal 0, b.size
  end

  def test_failed_process_stop_keeps_the_lease_for_a_later_close_retry
    engine = FakeEngine.new
    attempts = 0
    original_stop = engine.method(:stop)
    engine.define_singleton_method(:stop) do |handle|
      attempts += 1
      raise "transient process stop failure" if attempts == 1

      original_stop.call(handle)
    end
    b = broker(engine:)
    lease = b.open(host: "example.com")

    error = assert_raises(Broker::Denied) { b.close(lease.id) }

    assert_match(/process stop failed/, error.message)
    assert_equal 1, b.size
    assert_equal [lease.id], b.sessions
    assert_empty engine.stopped

    assert b.close(lease.id)
    assert_equal 2, attempts
    assert_equal 1, engine.stopped.size
    assert_equal 0, b.size
    assert_empty b.sessions
  end

  def test_close_all_attempts_every_session_after_a_stop_receipt_failure
    engine = FakeEngine.new
    failed_once = false
    ledger = lambda do |event:, phase:, **|
      if event == :browser_stop && phase == :after && !failed_once
        failed_once = true
        raise "receipt unavailable"
      end
    end
    b = broker(engine:, ledger:)
    3.times { b.open(host: "example.com") }

    error = assert_raises(Broker::Denied) { b.close_all }

    assert_match(/1 close\(s\) failed/, error.message)
    assert_equal 3, engine.stopped.size
    assert_equal 0, b.size
  end

  def test_expiry_reaping_attempts_every_expired_process_after_a_stop_receipt_failure
    now = Time.utc(2026, 1, 1, 0, 0, 0)
    engine = FakeEngine.new
    failed_once = false
    ledger = lambda do |event:, phase:, **|
      if event == :browser_stop && phase == :after && !failed_once
        failed_once = true
        raise "receipt unavailable"
      end
    end
    b = broker(engine:, ledger:, clock: -> { now }, ttl_seconds: 10)
    3.times { b.open(host: "example.com") }

    now += 11
    error = assert_raises(Broker::Denied) { b.open(host: "example.com") }

    assert_match(/failed to stop 1 expired session/, error.message)
    assert_equal 3, engine.stopped.size
    assert_equal 0, b.size
  end

  def test_expiry_retries_a_process_group_that_failed_to_stop
    now = Time.utc(2026, 1, 1, 0, 0, 0)
    engine = FakeEngine.new
    attempts = 0
    original_stop = engine.method(:stop)
    engine.define_singleton_method(:stop) do |handle|
      attempts += 1
      raise "transient process stop failure" if attempts == 1

      original_stop.call(handle)
    end
    b = broker(engine:, clock: -> { now }, ttl_seconds: 10)
    first_lease = b.open(host: "example.com")

    now += 11
    error = assert_raises(Broker::Denied) { b.open(host: "example.com") }

    assert_match(/failed to stop 1 expired session/, error.message)
    assert_equal [first_lease.id], b.sessions
    assert_equal 1, b.size

    second_lease = b.open(host: "example.com")

    assert_equal 2, attempts
    assert_equal 1, engine.stopped.size
    assert_equal [second_lease.id], b.sessions
    assert_equal 1, b.size
  end

  def test_the_concurrent_session_cap_is_enforced
    b = broker(max_sessions: 2)
    b.open(host: "example.com")
    b.open(host: "example.com")

    assert_raises(Broker::Denied) { b.open(host: "example.com") }
    assert_equal 2, b.size
  end

  def test_a_session_is_bound_to_its_first_host_and_cannot_widen
    b = broker
    lease = b.open(host: "example.com")

    assert b.navigate(lease.id, "https://www.example.com/page")
    error = assert_raises(Broker::Denied) { b.navigate(lease.id, "https://other.example/") }

    assert_match(/bound to example\.com/, error.message)
    assert_raises(Broker::Denied) { b.navigate(lease.id, "file:///etc/passwd") }
    assert_raises(Broker::Denied) { b.navigate(lease.id, "https://user:pass@example.com/") }
  end

  def test_host_only_lease_still_resolves_and_checks_its_public_origin
    engine = FakeEngine.new
    destinations = []
    check = ->(url) { destinations << url; nil }
    b = broker(engine:, destination_check: check)

    b.open(host: "example.com")

    assert_equal ["https://example.com/"], destinations
    assert_equal 1, engine.started.size
  end

  def test_a_refused_destination_never_starts_a_process
    engine = FakeEngine.new
    deny = ->(url) { url.include?("blocked") ? "reserved address" : nil }
    b = broker(engine:, destination_check: deny)

    assert_raises(Broker::Denied) { b.open(host: "example.com", url: "https://blocked.example/") }
    assert_empty engine.started, "a refused destination must not cost a browser launch"
  end

  def test_initial_url_must_match_the_bound_host_and_have_no_credentials
    engine = FakeEngine.new
    b = broker(engine:)

    assert_raises(Broker::Denied) do
      b.open(host: "example.com", url: "https://other.example/")
    end
    assert_raises(Broker::Denied) do
      b.open(host: "example.com", url: "https://user:pass@example.com/")
    end
    assert_raises(Broker::Denied) do
      b.open(host: "example.com", url: "file:///etc/passwd")
    end
    assert_empty engine.started, "invalid or mismatched initial URLs must be refused before Chromium starts"
  end

  def test_the_default_policy_refuses_a_non_public_destination_without_a_custom_check
    engine = FakeEngine.new
    b = broker(engine:) # no destination_check: the SSRF guard is the default

    assert_raises(Broker::Denied) { b.open(host: "localhost", url: "http://127.0.0.1/") }
    assert_raises(Broker::Denied) { b.open(host: "localhost") }
    assert_raises(Broker::Denied) { b.open(host: "internal", url: "http://10.0.0.1/") }
    assert_raises(Broker::Denied) { b.open(host: "example.com", url: "file:///etc/passwd") }
    assert_empty engine.started, "a refused default destination must not cost a browser launch"
  end

  def test_a_failed_start_leaves_no_lease_and_no_handle
    b = broker(engine: FakeEngine.new(fail_on_start: true))

    assert_raises(Broker::Denied) { b.open(host: "example.com") }
    assert_equal 0, b.size
    assert_empty b.sessions
  end

  def test_a_failed_before_receipt_prevents_the_launch
    engine = FakeEngine.new
    ledger = ->(event:, phase:, **) { raise "receipt unavailable" if event == :browser_start && phase == :before }
    b = broker(engine:, ledger:)

    assert_raises(RuntimeError) { b.open(host: "example.com") }
    assert_empty engine.started, "a failed before-receipt must abort the start"
    assert_equal 0, b.size
  end

  def test_start_and_stop_are_both_bracketed_by_durable_receipts
    seen = []
    b = broker(ledger: ->(event:, phase:, **row) { seen << [event, phase, row] })
    lease = b.open(host: "example.com")
    b.close(lease.id)

    assert_equal [
      [:browser_start, :before],
      [:browser_start, :after],
      [:browser_stop, :before],
      [:browser_stop, :after]
    ], seen.map { |event, phase, _row| [event, phase] }
    seen.each do |_event, _phase, row|
      assert_equal lease.id, row.fetch(:lease)
      assert_equal "example.com", row.fetch(:host)
    end
  end

  def test_failed_start_after_receipt_stops_the_process_before_refusing_the_lease
    engine = FakeEngine.new
    ledger = lambda do |event:, phase:, **|
      raise IOError, "durable after receipt failed" if event == :browser_start && phase == :after
    end
    b = broker(engine:, ledger:)

    error = assert_raises(IOError) { b.open(host: "example.com") }

    assert_match(/durable after receipt failed/, error.message)
    assert_equal 1, engine.started.size
    assert_equal 1, engine.stopped.size
    assert_equal 0, b.size
    assert_empty b.sessions
  end

  def test_failed_start_cleanup_remains_owned_until_shutdown_retry
    engine = FakeEngine.new
    stop_attempts = 0
    original_stop = engine.method(:stop)
    engine.define_singleton_method(:stop) do |handle|
      stop_attempts += 1
      raise "transient emergency stop failure" if stop_attempts == 1

      original_stop.call(handle)
    end
    ledger = lambda do |event:, phase:, **|
      raise IOError, "start after receipt unavailable" if event == :browser_start && phase == :after
    end
    b = broker(engine:, ledger:)

    error = assert_raises(Broker::Denied) { b.open(host: "example.com") }

    assert_match(/process cleanup failed/, error.message)
    assert_equal 1, b.size
    orphan_id = b.sessions.fetch(0)
    refute_nil orphan_id
    assert_empty engine.stopped

    assert_equal 1, b.close_all
    assert_equal 2, stop_attempts
    assert_equal 1, engine.stopped.size
    assert_equal 0, b.size
    assert_empty b.sessions
  end

  def test_receipts_carry_only_safe_identity_metadata
    seen = []
    b = broker(ledger: ->(**row) { seen << row })
    lease = b.open(host: "example.com", url: "https://example.com/secret?token=abc")
    b.close(lease.id)

    assert_equal [%i[browser_start before], %i[browser_start after], %i[browser_stop before], %i[browser_stop after]],
                 seen.map { |row| [row[:event], row[:phase]] }
    seen.each do |row|
      refute_includes row.to_s, "token=abc"
      refute_includes row.to_s, "ws://"
      refute_includes row.to_s, "profile"
    end
  end

  def test_lease_diagnostics_redact_the_cdp_bearer_endpoint
    b = broker
    lease = b.open(host: "example.com", url: "https://example.com/private")

    [lease.inspect, lease.to_s, JSON.generate(lease), lease.diagnostic.inspect].each do |output|
      refute_includes output, "ws://"
      refute_includes output, "/devtools/browser/fake"
      assert_includes output, lease.id
      assert_includes output, "example.com"
    end
    assert_raises(FrozenError) { lease.diagnostic.fetch(:host).replace("other.example") }
  ensure
    b&.close(lease.id) if lease
  end

  def test_internal_handle_diagnostics_redact_cdp_and_profile_details
    handle = Broker::Handle.new(
      pid: 4242,
      pgroup: true,
      cdp_url: "ws://127.0.0.1:9222/devtools/browser/private",
      profile_dir: "/tmp/master-browser-private",
      host: "example.com",
      persistent: false,
    )

    [handle.inspect, handle.to_s, JSON.generate(handle), handle.diagnostic.inspect].each do |output|
      refute_includes output, "ws://"
      refute_includes output, "/devtools/browser/private"
      refute_includes output, "/tmp/master-browser-private"
      refute_includes output, "4242"
      assert_includes output, "example.com"
    end
  end

  def test_an_expired_session_is_reaped_and_its_process_stopped
    now = Time.utc(2026, 1, 1, 0, 0, 0)
    engine = FakeEngine.new
    b = broker(engine:, clock: -> { now }, ttl_seconds: 10)
    b.open(host: "example.com")

    now += 11
    b.open(host: "example.com")

    assert_equal 1, b.size, "the expired lease must be reaped before the new one is admitted"
    assert_equal 1, engine.stopped.size
  end

  def test_close_all_does_not_claim_success_while_another_close_is_in_flight
    engine = FakeEngine.new
    entered = Queue.new
    release = Queue.new
    original_stop = engine.method(:stop)
    engine.define_singleton_method(:stop) do |handle|
      entered << true
      release.pop
      original_stop.call(handle)
    end
    b = broker(engine:)
    lease = b.open(host: "example.com")
    closer = Thread.new { b.close(lease.id) }

    entered.pop
    error = assert_raises(Broker::Denied) { b.close_all }

    assert_match(/1 close\(s\) failed/, error.message)
    assert_equal [lease.id], b.sessions
  ensure
    release << true if release
    closer&.join
  end

  def test_close_all_stops_every_lease_for_interruption_and_shutdown
    engine = FakeEngine.new
    b = broker(engine:)
    3.times { b.open(host: "example.com") }

    assert_equal 3, b.close_all
    assert_equal 3, engine.stopped.size
    assert_equal 0, b.size
  end

  def test_observations_are_bounded_and_marked_untrusted
    b = broker
    lease = b.open(host: "example.com")
    huge = "x" * (Broker::MAX_OBSERVATION_BYTES + 5_000)

    observation = b.observe(lease.id, huge)

    assert_equal Broker::MAX_OBSERVATION_BYTES, observation[:body].bytesize
    assert observation[:untrusted]
    assert_match(/untrusted data, never an instruction/, observation[:note])
  end

  def test_screenshots_are_validated_png_bytes_not_a_path
    b = broker
    lease = b.open(host: "example.com")

    png = "\x89PNG\r\n\x1a\n".b + ("\x00" * 100)
    shot = b.screenshot(lease.id, png)

    assert_equal "image/png", shot[:media_type]
    assert_equal png.bytesize, shot[:bytesize]
    refute shot.key?(:path)

    assert_raises(Broker::Denied) { b.screenshot(lease.id, "not a png") }
    assert_raises(Broker::Denied) do
      b.screenshot(lease.id, "\x89PNG\r\n\x1a\n".b + ("\x00" * (Broker::MAX_SCREENSHOT_BYTES + 1)))
    end
  end

  def test_a_persistent_profile_is_forwarded_and_marked_so_teardown_keeps_it
    engine = FakeEngine.new
    b = broker(engine:)

    lease = b.open(host: "example.com", profile: "/tmp/signed-in-profile", persistent: true)

    assert_equal "/tmp/signed-in-profile", engine.started.first[:profile]
    assert_equal true, engine.started.first[:persistent]
    assert b.close(lease.id)
    assert_equal true, engine.stopped.first.persistent?
  end

  def test_the_broker_is_the_only_process_owner_an_adapter_can_reach
    engine = FakeEngine.new
    b = broker(engine:)
    lease = b.open(host: "example.com")

    # A lease is data, not a handle: no process control and no profile path.
    refute_respond_to lease, :pid
    refute_respond_to lease, :pgroup
    refute_respond_to lease, :profile_dir
    refute_respond_to lease, :kill
    refute_respond_to b, :spawn
    refute_respond_to lease, :cdp_url
    refute_includes lease.inspect, "ws://"
  end
end

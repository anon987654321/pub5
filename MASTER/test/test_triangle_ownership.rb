# frozen_string_literal: true

require_relative "test_helper"
require "socket"
require "tmpdir"
require_relative "../tools/rails/triangle"

class TestTriangleOwnership < Minitest::Test
  # db:prepare has its own budget and reports why it hung; the CSS build and
  # the bundle step before it are stubbed through.
  def test_prepare_budget_is_independent_of_http_readiness
    calls = []
    err = prepare_timing_out(calls)

    assert_includes err, "timed out after #{Deploy::Triangle::PREPARE_TIMEOUT}s"
    assert_includes err, "Bundler::GemNotFound: missing gem"
    assert_equal Deploy::Triangle::PREPARE_TIMEOUT, calls.first.fetch(:timeout)
    assert calls.first.fetch(:raise_on_timeout)
  end

  BRGEN = { name: "brgen", dir: Dir.tmpdir, port: 1234 }.freeze
  STALLED = "Bundler::GemNotFound: missing gem\n#{"stack\n" * 20}".freeze

  # Runs migrate with every prepare command timing out; returns what it warned.
  def prepare_timing_out(calls)
    runner = Deploy::Triangle
    timeout = Master::Io::Exec::TimeoutError.new("timeout", result: [STALLED])
    capture = ->(*_args, **opts) { (calls << opts) && raise(timeout) }
    stubbed(runner, seed_from_main: nil, build_css: true, ensure_bundle: true) do
      Master::Io::Exec.stub(:capture2e, capture) { capture_io { refute runner.migrate(BRGEN) }.last }
    end
  end

  # Stubs each named method of object for the block.
  def stubbed(object, answers, &block)
    return yield if answers.empty?

    (name, answer), *rest = answers.to_a
    object.stub(name, answer) { stubbed(object, rest.to_h, &block) }
  end

  def test_apps_use_the_shared_installed_ruby_and_bundler
    assert_equal Operator::RubyRunner.ruby_cmd, Deploy::Triangle::RUBY
    assert_equal Operator::RubyRunner.bundle_cmd, Deploy::Triangle::BUNDLE
  end

  # MASTER's dependency manager sets BUNDLE_FROZEN and BUNDLE_DEPLOYMENT for its own bundle;
  # inherited, they stopped every app at db:prepare during /fix run 7 (2026-11-26).
  def test_an_app_boots_without_masters_frozen_bundler_state
    app = Deploy::Triangle.apps.find { |row| row.fetch(:name) == "brgen" }
    env = Deploy::Triangle.env_for(app)

    %w[BUNDLE_FROZEN BUNDLE_DEPLOYMENT BUNDLE_PATH GEM_HOME].each { |key| assert_nil env.fetch(key), key }
    assert_equal File.join(app.fetch(:dir), "Gemfile"), env.fetch("BUNDLE_GEMFILE")
  end

  def test_triangle_tracks_every_live_app_inventory_entry
    registry = YAML.safe_load_file(File.join(Deploy::Triangle::RAILS_ROOT, "apps.yml")).fetch("apps")
    apps = Deploy::Triangle.apps

    assert_equal registry.keys.sort, apps.map { |app| app.fetch(:name) }.sort
    standalone = apps.find { |app| app.fetch(:name) == "mrdamascy" }
    face = apps.find { |app| app.fetch(:name) == "master" }
    assert_equal File.join(Deploy::Triangle::ROOT, "RAILS", "mrdamascy"), standalone.fetch(:dir)
    assert_equal File.join(Deploy::Triangle::ROOT, "MASTER", "web"), face.fetch(:dir)
  end

  def test_triangle_rails_pid_file_is_separate_from_the_app_default
    app = Deploy::Triangle.apps.find { |row| row.fetch(:name) == "master" }

    assert_equal File.join(Deploy::Triangle::RUN_DIR, "master.rails.pid"), Deploy::Triangle.rails_pid_file(app)
    refute_equal File.join(app.fetch(:dir), "tmp", "pids", "server.pid"), Deploy::Triangle.rails_pid_file(app)
  end

  def test_triangle_up_reports_each_startup_stage
    events = []
    app = { name: "brgen", port: 38_182, dir: "/missing" }

    Deploy::Triangle.stub(:selected, [app]) { Deploy::Triangle.up(["brgen"]) { |event| events << event } }

    assert_equal ["inspect"], events.map { |event| event.fetch(:stage) }
  end

  # A server left behind by a killed /fix run answers /up like a live one. The
  # triangle has to know whose tree it was started in before trusting it.
  def test_listener_reports_the_directory_the_server_was_started_in
    Dir.mktmpdir do |dir|
      port = TCPServer.open("127.0.0.1", 0) { |probe| probe.addr[1] }
      pid = Process.spawn(RbConfig.ruby, "-rsocket", "-e", "TCPServer.new('127.0.0.1', #{port}); sleep", chdir: dir, out: File::NULL, err: File::NULL)
      begin
        found = nil
        50.times do
          found = Deploy::Triangle.listener(port)
          break if found

          sleep 0.1
        end

        refute_nil found, "nothing was found listening on #{port}"
        assert_equal pid, found[:pid]
        assert_equal File.realpath(dir), File.realpath(found[:cwd])
      ensure
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
    end
  end

  def test_down_escalates_the_owned_group_and_removes_files_only_after_exit
    Dir.mktmpdir("triangle-down") do |dir|
      app = { name: "brgen", port: 38_182, dir: }
      pid_path = File.join(dir, "brgen.pid")
      owner_path = "#{pid_path}.owner"
      code = "Signal.trap('TERM', 'IGNORE'); sleep 30"
      pid = Process.spawn(RbConfig.ruby, "-e", code, pgroup: true, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      File.write(pid_path, "#{pid}\n")
      File.write(owner_path, "#{Process.pid} #{pid}\n")

      failed = with_app(app, pid_path) { Deploy::Triangle.down(["brgen"]) }

      assert_empty failed
      refute File.exist?(pid_path)
      refute File.exist?(owner_path)
      refute waiter.alive?
      refute process_group_alive?(pid)
    ensure
      Process.kill("KILL", -pid) rescue nil if defined?(pid) && pid
      waiter&.join(1) if defined?(waiter)
    end
  end

  def test_down_keeps_pid_and_owner_lease_when_group_exit_is_unconfirmed
    Dir.mktmpdir("triangle-down") do |dir|
      app = { name: "brgen", port: 38_182, dir: }
      pid_path = File.join(dir, "brgen.pid")
      owner_path = "#{pid_path}.owner"
      File.write(pid_path, "41352\n")
      File.write(owner_path, "#{Process.pid} 41352\n")

      failed = with_app(app, pid_path) do
        Master::Fix::ServerLeases.stub(:stop_process_group, false) do
          Deploy::Triangle.down(["brgen"])
        end
      end

      assert_equal ["brgen"], failed
      assert_equal "41352\n", File.read(pid_path)
      assert File.exist?(owner_path)
    end
  end

  def test_down_without_pid_file_only_stops_a_verified_isolated_listener_group
    Dir.mktmpdir("triangle-down") do |dir|
      app = { name: "brgen", port: 38_182, dir: }
      pid_path = File.join(dir, "missing.pid")
      pid = Process.spawn(RbConfig.ruby, "-e", "Signal.trap('TERM', 'IGNORE'); sleep 30",
                          pgroup: true, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      listener = { pid:, cwd: dir }

      failed = with_app(app, pid_path) do
        Deploy::Triangle.stub(:listener, listener) { Deploy::Triangle.down(["brgen"]) }
      end

      assert_empty failed
      refute waiter.alive?
      refute process_group_alive?(pid)
    ensure
      Process.kill("KILL", -pid) rescue nil if defined?(pid) && pid
      waiter&.join(1) if defined?(waiter)
    end
  end

  def test_down_refuses_a_listener_that_is_not_its_own_process_group_leader
    Dir.mktmpdir("triangle-down") do |dir|
      app = { name: "brgen", port: 38_182, dir: }
      pid_path = File.join(dir, "missing.pid")
      pid = Process.spawn(RbConfig.ruby, "-e", "sleep 30", out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)
      listener = { pid:, cwd: dir }

      failed = with_app(app, pid_path) do
        Deploy::Triangle.stub(:listener, listener) { Deploy::Triangle.down(["brgen"]) }
      end

      assert_equal ["brgen"], failed
      assert waiter.alive?, "a process outside its own PGID must not be signalled"
    ensure
      Process.kill("TERM", pid) rescue nil if defined?(pid) && pid
      waiter&.join(1) if defined?(waiter)
    end
  end

  def with_app(app, pid_path)
    Deploy::Triangle.stub(:selected, [app]) do
      Deploy::Triangle.stub(:pid_file, pid_path) { yield }
    end
  end

  def process_group_alive?(pid)
    Process.kill(0, -pid)
    true
  rescue Errno::ESRCH
    false
  end

  def test_sibling_reaper_stops_only_a_verified_group_leader
    Dir.mktmpdir("pub5-agent") do |dir|
      app_dir = File.join(dir, "RAILS", "brgen")
      FileUtils.mkdir_p(app_dir)
      pid = Process.spawn(
        RbConfig.ruby, "-e", "Signal.trap('TERM', 'IGNORE'); sleep 30",
        chdir: app_dir, pgroup: true, out: File::NULL, err: File::NULL
      )
      waiter = Process.detach(pid)
      found = { pid:, cwd: app_dir }

      assert Deploy::Triangle.reap_sibling({ name: "brgen", port: 38_182 }, found)
      refute waiter.alive?
      refute process_group_alive?(pid)
    ensure
      Process.kill("KILL", -pid) rescue nil if defined?(pid) && pid
      waiter&.join(1) if defined?(waiter)
    end
  end

  def test_sibling_reaper_refuses_a_listener_outside_its_own_group
    Dir.mktmpdir("pub5-agent") do |dir|
      app_dir = File.join(dir, "RAILS", "brgen")
      FileUtils.mkdir_p(app_dir)
      pid = Process.spawn(RbConfig.ruby, "-e", "sleep 30", chdir: app_dir, out: File::NULL, err: File::NULL)
      waiter = Process.detach(pid)

      refute Deploy::Triangle.reap_sibling(
        { name: "brgen", port: 38_182 }, { pid:, cwd: app_dir }
      )
      assert waiter.alive?, "a non-leader sibling listener must not be signalled"
    ensure
      Process.kill("TERM", pid) rescue nil if defined?(pid) && pid
      waiter&.join(1) if defined?(waiter)
    end
  end

  def test_only_sibling_agent_worktrees_are_reaped
    sibling = Deploy::Triangle::SIBLING_WORKTREE

    assert_match sibling, "/Users/mac/Documents/GitHub/pub5-fix-rails3/RAILS/brgen"
    refute_match sibling, "/Users/mac/Documents/GitHub/pub5/RAILS/brgen"
    refute_match sibling, "/srv/other/RAILS/brgen"
  end

  def test_a_port_nobody_holds_has_no_listener
    port = TCPServer.open("127.0.0.1", 0) { |probe| probe.addr[1] }

    assert_nil Deploy::Triangle.listener(port)
  end
  # Built CSS is git-ignored; an app that has it must not be rebuilt on every boot.
  def test_css_builder_receives_the_app_bundle_instead_of_masters
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app", "assets", "stylesheets"))
      File.write(File.join(dir, "app", "assets", "stylesheets", "application.scss"), "")
      app = { name: "mrdamascy", dir:, port: 47_314 }
      capture = ->(env, *_args, **_opts) do
        assert_equal File.join(dir, "Gemfile"), env.fetch("BUNDLE_GEMFILE")
        assert_nil env.fetch("BUNDLE_PATH")
        assert_nil env.fetch("RUBYOPT")
        ["", Struct.new(:success?).new(true)]
      end
      Master::Io::Exec.stub(:capture2e, capture) { assert Deploy::Triangle.build_css(app) }
    end
  end

  def test_css_is_not_rebuilt_when_it_is_already_built
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app", "assets", "stylesheets"))
      FileUtils.mkdir_p(File.join(dir, "app", "assets", "builds"))
      File.write(File.join(dir, "app", "assets", "stylesheets", "application.scss"), "")
      File.write(File.join(dir, "app", "assets", "builds", "application.css"), "")

      assert Deploy::Triangle.build_css({ name: "x", dir: })
    end
  end

  def test_an_app_without_application_scss_needs_no_build
    Dir.mktmpdir { |dir| assert Deploy::Triangle.build_css({ name: "master", dir: }) }
  end
end

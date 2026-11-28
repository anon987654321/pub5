# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"
require "open3"
require "fileutils"
require_relative "../lib/boot/dependency_manager"

class TestDependencyManager < Minitest::Test
  MANAGER = Master::Boot::DependencyManager

  def setup
    @root = Dir.mktmpdir("master-deps-")
    File.write(File.join(@root, "Gemfile"), "source \"https://rubygems.org\"\n")
    File.write(File.join(@root, "Gemfile.lock"), <<~LOCK)
      GEM
        remote: https://rubygems.org/

      DEPENDENCIES

      BUNDLED WITH
        4.0.5
    LOCK
    @commands = []
  end

  def teardown = FileUtils.rm_rf(@root)

  def fake_manager(responses, bundler: true, approval: nil, input: $stdin, out: nil)
    manager = MANAGER.new(
      root: @root,
      env: { "PATH" => "/bin", "MASTER_AUTO_INSTALL" => "1", "MASTER_AUTO_BUNDLE" => "1" },
      out: out || StringIO.new,
      home: @root,
      input:,
      approval:,
      command_path: ->(_name) { "/fake/gem" },
      runner: lambda do |argv, chdir:, env:|
        @commands << [argv, chdir, env]
        responses.shift || [true, "", ""]
      end,
    )
    manager.define_singleton_method(:bundler_path) do |_version|
      bundler ? "/fake/bundle" : nil
    end
    manager
  end

  def test_lock_version_readers_do_not_consume_subsequent_sections
    File.write(File.join(@root, "Gemfile.lock"), <<~LOCK)
      RUBY VERSION
        ruby 3.3.13

      BUNDLED WITH
        4.0.20

      CHECKSUMS
        example (1.0.0)
    LOCK
    manager = fake_manager([])
    status = manager.status

    assert_equal "3.3.13", status[:ruby_required]
    assert_equal "4.0.20", status[:bundler]
  end

  def test_process_capture_result_helpers_use_the_canonical_result_type
    manager = fake_manager([])

    success = manager.send(:ok_result, "ok", changed: false)
    assert_instance_of MANAGER::Result, success
    assert success.success?

    failure = manager.send(:fail_result, "failed", output: "details")
    assert_instance_of MANAGER::Result, failure
    refute failure.success?
    assert_equal "details", failure.output
  end

  def test_dependency_bootstrap_does_not_preload_open3_or_timeout
    source = File.read(File.join(Master::ROOT, "lib", "boot", "dependency_manager.rb"))

    refute_includes source, 'require "open3"'
    assert_includes source, "Process.spawn"
    assert_includes source, "IO.pipe"
  end

  def test_master_uses_the_installed_ruby_without_a_host_specific_lock
    gemfile = File.read(File.join(Master::ROOT, "Gemfile"))
    lock = File.read(File.join(Master::ROOT, "Gemfile.lock"))
    policy = Master.load_yaml(Master.data_path("laws.yml")).dig("runtime_environment", "ruby")

    refute_match(/^ruby\s+["']/, gemfile, "the Gemfile must not freeze local Ruby metadata")
    refute_match(/^RUBY VERSION$/, lock)
    refute File.file?(File.join(Master::ROOT, ".ruby-version"))
    assert_equal "3.2", policy.fetch("compatibility_floor")
    assert_includes policy.fetch("selection"), "already installed"
    assert_match(/no upper bound/i, policy.fetch("version_policy"))
  end

  def test_watcher_gems_are_locked_with_ffi_in_both_bundles
    [File.join(Master::ROOT, "Gemfile.lock"), File.join(Master::ROOT, "..", "MASTER", "web", "Gemfile.lock")].each do |path|
      lock = File.read(path)

      assert_match(/rb-inotify \(0\.10\.1\)\n\s+ffi \(~> 1\.0\)/, lock, "#{path} must lock rb-inotify with ffi")
      assert_match(/rb-kqueue \(0\.2\.8\)\n\s+ffi \(>= 0\.5\.0\)/, lock, "#{path} must lock rb-kqueue with ffi")
      assert_includes lock, "rb-inotify (~> 0.10)"
      assert_includes lock, "rb-kqueue (~> 0.2)"
    end
  end

  def test_master_lock_declares_openbsd_platform_and_source_sqlite
    lock = File.read(File.join(Master::ROOT, "Gemfile.lock"))
    platforms = lock[/^PLATFORMS\n(.*?)\n\nDEPENDENCIES/m, 1].to_s

    assert_includes platforms, "x86_64-openbsd"
    assert_includes platforms, "aarch64-linux"
    assert_match(/^    sqlite3 \(2\.9\.4\)$/m, lock)
    assert_match(/^    mini_portile2 \(2\.8\.9\)$/m, lock)
    assert_match(/^  sqlite3 \(2\.9\.4\) sha256=[0-9a-f]+$/m, lock)
    assert_match(/^  mini_portile2 \(2\.8\.9\) sha256=[0-9a-f]+$/m, lock)
  end

  def test_watcher_gems_use_install_if_across_master_bundles
    [File.join(Master::ROOT, "Gemfile"), File.join(Master::ROOT, "..", "MASTER", "web", "Gemfile")].each do |path|
      source = File.read(path)

      assert_match(
        /install_if -> \{ RUBY_PLATFORM =~ \/bsd\|dragonfly\/i \} do\n\s+gem "rb-kqueue", "~> 0\.2"/,
        source,
        "#{path} must declare rb-kqueue through Bundler install_if",
      )
      assert_match(
        /install_if -> \{ RUBY_PLATFORM =~ \/linux\/ && !RUBY_PLATFORM\.include\?\("android"\) \} do\n\s+gem "rb-inotify", "~> 0\.10"/,
        source,
        "#{path} must declare rb-inotify through Bundler install_if",
      )
    end
  end

  def test_dilla_takes_no_gems
    source = File.read(File.join(Master::ROOT, "Gemfile"))
    lock = File.read(File.join(Master::ROOT, "Gemfile.lock"))

    refute_match(/group :dilla/, source)
    %w[coltrane midilib wavefile head_music].each do |gem_name|
      refute_match(/^    #{gem_name} /, lock, "#{gem_name} is a gem dilla.rb no longer reads")
    end
  end

  def test_edge_tts_isolated_to_tts_group_in_both_master_bundles
    [File.join(Master::ROOT, "Gemfile"), File.join(Master::ROOT, "..", "MASTER", "web", "Gemfile")].each do |path|
      source = File.read(path)
      assert_match(
        /group :tts do\n\s+gem "rb-edge-tts", "= 1\.0\.1"\nend/,
        source,
        "#{path} must keep Edge TTS out of the default Rails bundle",
      )
    end
  end

  def test_bundle_commands_ignore_ambient_configuration_and_use_master_context
    manager = MANAGER.new(
      root: @root,
      env: {
        "PATH" => "/bin",
        "MASTER_AUTO_INSTALL" => "1",
        "MASTER_AUTO_BUNDLE" => "1",
        "RUBYOPT" => "-rbundler/setup",
        "RUBYLIB" => "/ambient/bundler/lib",
        "BUNDLE_FROZEN" => "1",
        "BUNDLE_DEPLOYMENT" => "1",
        "BUNDLE_PATH" => "/tmp/wrong-bundle",
        "BUNDLE_WITHOUT" => "test",
        "BUNDLE_VERSION" => "system",
        "BUNDLE_USER_CONFIG" => "/tmp/wrong-config",
      },
      out: StringIO.new,
      home: @root,
      command_path: ->(_name) { "/fake/gem" },
      runner: lambda do |argv, chdir:, env:|
        @commands << [argv, chdir, env]
        [true, "The Gemfile's dependencies are satisfied", ""]
      end,
    )
    manager.define_singleton_method(:bundler_path) { |_version| "/fake/bundle" }

    result = manager.ensure!

    assert result.success?
    bundle_env = @commands.last[2]
    %w[
      BUNDLE_DEPLOYMENT
      BUNDLE_VERSION
      RUBYOPT
      RUBYLIB
    ].each { |key| assert_nil bundle_env[key], "#{key} must not leak into MASTER boot" }
    # Named with a nil value: the runner unsets an inherited key only when it is listed.
    %w[RUBYOPT RUBYLIB].each { |key| assert bundle_env.key?(key), "#{key} must be unset for the child bundle" }
    assert_equal File.join(@root, "Gemfile"), bundle_env["BUNDLE_GEMFILE"]
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/gems$}, bundle_env["GEM_HOME"])
    assert_includes bundle_env["GEM_PATH"], bundle_env["GEM_HOME"]
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/app$}, bundle_env["BUNDLE_APP_CONFIG"])
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/global$}, bundle_env["BUNDLE_USER_CONFIG"])
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/gems$}, bundle_env["BUNDLE_PATH"])
    assert_equal "1", bundle_env["BUNDLE_DISABLE_SHARED_GEMS"]
    assert_equal "true", bundle_env["BUNDLE_FROZEN"]
  end

  # The store key hashes the git common dir, so a process that has not loaded
  # open3 must still find it; otherwise it keys a second, empty store and
  # reinstalls every gem there.
  def test_the_store_key_reads_the_git_common_dir_in_a_bare_process
    lib = File.expand_path("../lib", __dir__)
    script = 'require "boot/dependency_manager"; ' \
             "print Master::Boot::DependencyManager.new(root: ARGV[0]).send(:git_common_dir).inspect"
    out = IO.popen({ "RUBYOPT" => nil, "RUBYLIB" => nil }, [RbConfig.ruby, "-I", lib, "-e", script, Master::ROOT], err: File::NULL, &:read)

    refute_equal "nil", out
  end

  def test_activation_refreshes_rubygems_to_the_master_bundle
    manager = MANAGER.new(root: Master::ROOT, env: ENV, out: StringIO.new)

    manager.activate_environment!

    assert_equal ENV["GEM_HOME"], Gem.dir
    assert_includes Gem.path, ENV["GEM_HOME"]
  end

  def store_key_for(root, home)
    MANAGER.new(root:, env: { "PATH" => ENV.fetch("PATH") }, out: StringIO.new, home:)
           .send(:bundle_config_root)
  end

  def git!(*args, chdir:)
    out, status = Open3.capture2e("git", "-c", "user.email=t@t", "-c", "user.name=t", *args, chdir:)
    assert status.success?, "git #{args.join(" ")} failed: #{out}"
  end

  # bin/master, bin/check, rake and the tests all build a
  # DependencyManager from their own MASTER/ directory. A /fix worker runs in a
  # linked worktree under the system temp directory; it must land on the main
  # checkout's gem store instead of running a fresh bundle install.
  def test_linked_worktree_and_temp_checkout_share_the_main_checkouts_store_key
    Dir.mktmpdir("master-store-key-") do |dir|
      main = File.join(dir, "main")
      FileUtils.mkdir_p(File.join(main, "MASTER"))
      File.write(File.join(main, "MASTER", "Gemfile"), "source \"https://rubygems.org\"\n")
      git!("init", "-q", "-b", "main", chdir: main)
      git!("add", "-A", chdir: main)
      git!("commit", "-q", "-m", "seed", chdir: main)

      linked = File.join(dir, "linked")
      git!("worktree", "add", "-q", "-b", "linked", linked, chdir: main)
      temp_parent = Dir.mktmpdir("pub5-master-fix-")
      temp = File.join(temp_parent, "checkout")
      begin
        git!("worktree", "add", "-q", "-b", "fixtemp", temp, chdir: main)

        home = File.join(dir, "home")
        key = store_key_for(File.join(main, "MASTER"), home)

        assert_equal key, store_key_for(File.join(linked, "MASTER"), home)
        assert_equal key, store_key_for(File.join(temp, "MASTER"), home)
        assert_equal key, store_key_for(main, home), "the toplevel and its MASTER/ directory are one checkout"
      ensure
        FileUtils.rm_rf(temp_parent)
      end
    end
  end

  def test_activation_environment_reuses_the_sanitized_bundle_context
    env = {
      "PATH" => "/bin",
      "BUNDLE_FROZEN" => "1",
      "BUNDLE_PATH" => "/tmp/wrong-bundle",
      "BUNDLE_WITHOUT" => "tts",
      "BUNDLE_VERSION" => "system",
    }
    manager = MANAGER.new(root: @root, env:, out: StringIO.new, home: @root)

    assert manager.activate_environment!

    assert_equal File.join(@root, "Gemfile"), env["BUNDLE_GEMFILE"]
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/app$}, env["BUNDLE_APP_CONFIG"])
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/global$}, env["BUNDLE_USER_CONFIG"])
    assert_match(%r{/\.master/bundler/[0-9a-f]{16}/gems$}, env["BUNDLE_PATH"])
    assert_equal "1", env["BUNDLE_DISABLE_SHARED_GEMS"]
    assert_equal "true", env["BUNDLE_FROZEN"]
    assert_equal "tts", env["BUNDLE_WITHOUT"], "an explicit BUNDLE_WITHOUT is the caller's choice and survives"
    assert_nil env["BUNDLE_VERSION"]
  end

  def test_direct_tests_bootstrap_master_bundle_before_versioned_gems
    source = File.read(File.join(Master::ROOT, "test", "test_helper.rb"))
    bundle_index = source.index('require "bundler/setup"')
    minitest_index = source.index('gem "minitest", "~> 5.25"')

    refute_nil bundle_index
    refute_nil minitest_index
    assert_operator bundle_index, :<, minitest_index
  end

  def test_bundle_store_is_shared_by_worktrees_of_one_checkout
    main = MANAGER.new(root: File.join(@root, "repo", "MASTER"), env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)
    worktree = MANAGER.new(root: File.join(@root, "tmp", "checkout", "MASTER"), env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)
    clone = MANAGER.new(root: File.join(@root, "other", "repo", "MASTER"), env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)
    common = File.join(@root, "repo", ".git")

    [main, worktree].each { |manager| manager.define_singleton_method(:git_common_dir) { common } }
    clone.define_singleton_method(:git_common_dir) { File.join(@root, "other", ".git") }

    assert_equal main.send(:bundle_config_root), worktree.send(:bundle_config_root)
    refute_equal main.send(:bundle_config_root), clone.send(:bundle_config_root)
  end

  def test_bundle_store_isolated_by_ruby_installation
    rbenv = MANAGER.new(root: @root, env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)
    homebrew = MANAGER.new(root: @root, env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)

    rbenv.define_singleton_method(:ruby_identity) { "/Users/mac/.rbenv/versions/4.0.5/bin/ruby\\0/Users/mac/.rbenv/versions/4.0.5\\0libruby.4.0.dylib" }
    homebrew.define_singleton_method(:ruby_identity) { "/opt/homebrew/opt/ruby/bin/ruby\\0/opt/homebrew/Cellar/ruby/4.0.5\\0libruby.4.0.dylib" }

    refute_equal rbenv.send(:bundle_config_root), homebrew.send(:bundle_config_root)
  end

  def test_join_output_accepts_multiple_output_parts
    manager = MANAGER.new(root: @root, env: {}, out: StringIO.new)

    assert_equal "one\ntwo\nthree",
                 manager.send(:join_output, "one", "", nil, "two", "three")
  end

  def test_incompatible_native_bundle_is_repaired_before_boot
    responses = [
      [true, "The Gemfile's dependencies are satisfied", ""],
      [false, "", "linked to incompatible /opt/homebrew/Cellar/ruby/4.0.5/lib/libruby.4.0.dylib"],
      [true, "Bundle pristine", ""],
      [true, "", ""],
    ]
    manager = fake_manager(responses)
    FileUtils.mkdir_p(manager.send(:bundle_gems_path))

    result = manager.send(:ensure_bundle)

    assert result.success?
    assert result.changed
    assert_equal ["check"], @commands[0].first[1..]
    assert_equal [RbConfig.ruby, "-rbundler/setup", "-rjson", "-e", "exit"], @commands[1].first
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands[2].first[1..]
    assert_equal [RbConfig.ruby, "-rbundler/setup", "-rjson", "-e", "exit"], @commands[3].first
  end

  def test_stale_native_bundle_is_moved_aside_without_losing_bytes
    manager = MANAGER.new(
      root: @root,
      env: { "PATH" => "/bin", "MASTER_AUTO_INSTALL" => "1", "MASTER_AUTO_BUNDLE" => "1" },
      out: StringIO.new,
      home: @root,
    )
    path = manager.send(:bundle_gems_path)
    FileUtils.mkdir_p(path)
    marker = File.join(path, "stale.bundle")
    File.write(marker, "homebrew")

    assert manager.send(:discard_stale_native_bundle!)
    refute Dir.exist?(path)
    stale_path = Dir.glob("#{path}.stale-*").fetch(0)
    assert_equal "homebrew", File.read(File.join(stale_path, "stale.bundle"))
  end

  def test_non_abi_native_probe_failure_keeps_the_private_store
    manager = fake_manager([
      [true, "dependencies satisfied", ""],
      [false, "", "No such file or directory"],
    ])
    path = manager.send(:bundle_gems_path)
    FileUtils.mkdir_p(path)
    marker = File.join(path, "preserve.bundle")
    File.write(marker, "keep me")

    result = manager.send(:ensure_bundle)

    refute result.success?
    assert_match(/no ABI-stale evidence/, result.message)
    assert_equal "keep me", File.read(marker)
    assert_equal 2, @commands.length
  end

  def test_native_install_failure_without_abi_evidence_is_refused_cleanly
    manager = fake_manager([
      [false, "", "the lockfile is out of date"],
      [false, "", "Gem::Ext::BuildError: ERROR: Failed to build gem native extension."],
    ])

    result = manager.send(:ensure_bundle)

    refute result.success?
    # A native build failure with no ABI-stale evidence must come back as the
    # refused-message result, not as a NameError from an unaliased constant
    # inside the composed bundle-discovery module.
    assert_match(/native bundle repair refused/, result.message)
    assert_equal 2, @commands.length
  end

  def test_capture_uses_the_shared_process_spawn_environment
    manager = MANAGER.new(root: @root, env: { "PATH" => ENV.fetch("PATH", "") }, out: StringIO.new, home: @root)
    ok, stdout, stderr = manager.send(
      :capture, [RbConfig.ruby, "-e", "print 'spawn-ok'"],
      chdir: @root, env: {}, deadline_seconds: 5
    )

    assert ok, stderr
    assert_equal "spawn-ok", stdout
  end

  def test_capture_kills_a_hung_process_group_at_its_deadline
    manager = MANAGER.new(root: @root, env: { "PATH" => ENV.fetch("PATH", "") }, out: StringIO.new, home: @root)
    ok, _stdout, stderr = manager.send(
      :capture, [RbConfig.ruby, "-e", "sleep 30"],
      chdir: @root, env: {}, deadline_seconds: 0.35
    )

    refute ok
    assert_match(/process group stop confirmed after 0.35s deadline/, stderr)
  end

  def test_capture_confirms_descendant_group_exit_before_returning
    manager = MANAGER.new(root: @root, env: { "PATH" => ENV.fetch("PATH", "") }, out: StringIO.new, home: @root)
    parent_file = File.join(@root, "parent.pid")
    child_file = File.join(@root, "child.pid")
    child_code = "Signal.trap('TERM', 'IGNORE'); File.write(#{child_file.dump}, Process.pid.to_s); sleep 30"
    parent_code = "File.write(#{parent_file.dump}, Process.pid.to_s); Process.spawn(#{RbConfig.ruby.dump}, '-e', #{child_code.dump}); sleep 30"

    ok, _stdout, stderr = manager.send(
      :capture, [RbConfig.ruby, "-e", parent_code],
      chdir: @root, env: {}, deadline_seconds: 0.35
    )

    refute ok
    assert_match(/process group stop confirmed/, stderr)
    group = Integer(File.read(parent_file))
    assert File.file?(child_file), "the descendant never started"
    assert process_group_gone?(group), "capture returned while a descendant still occupied the process group"
  end

  def test_capture_reports_unconfirmed_group_stop_instead_of_claiming_success
    manager = MANAGER.new(root: @root, env: {}, out: StringIO.new, home: @root)
    signals = []
    manager.define_singleton_method(:capture_group_alive?) { |_group| true }
    manager.define_singleton_method(:signal_capture_group) { |signal, _group| signals << signal; true }
    manager.define_singleton_method(:wait_capture_group_exit) { |_group, _timeout| false }

    result = manager.send(:kill_capture_group, 12_345)

    assert_equal :unconfirmed, result
    assert_equal %w[TERM KILL], signals
  end

  def process_group_gone?(group)
    Process.kill(0, -group)
    false
  rescue Errno::ESRCH
    true
  rescue Errno::EPERM
    false
  end

  def test_dependency_lock_wait_is_bounded
    manager = MANAGER.new(root: @root, env: {}, out: StringIO.new, home: @root)
    path = File.join(@root, ".master", "dependency.lock")
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      error = assert_raises(RuntimeError) do
        manager.send(:with_lock, wait_seconds: 0.08) { flunk "must not enter locked body" }
      end
      assert_match(/dependency lock held elsewhere/, error.message)
    end
  end

  def test_bundler_path_rejects_stale_spec_without_executable
    manager = MANAGER.new(root: @root, env: { "PATH" => "/bin" }, out: StringIO.new, home: @root)
    stale = Gem::Specification.new("bundler", Gem::Version.new("4.0.5"))
    stale.define_singleton_method(:full_gem_path) { "/tmp/master-stale-bundler" }

    manager.define_singleton_method(:bundler_spec) { |_version| stale }

    assert_nil manager.send(:bundler_path, "4.0.5")
  end

  def test_bundle_process_uses_the_active_ruby
    manager = MANAGER.new(root: @root, env: { "PATH" => "/usr/bin:/opt/homebrew/bin" }, out: StringIO.new, home: @root)
    env = manager.send(:bundle_env)

    assert_equal RbConfig.ruby, env["RUBY"]
    assert_equal File.dirname(RbConfig.ruby), env["PATH"].split(File::PATH_SEPARATOR).first
  end

  # vps_deploy_master.sh installs MASTER's bundle as the deploy user at the path
  # in MASTER/.bundle/config. The daemon runs as `master`, whose HOME has no
  # private store, so without this it tried a 177-gem install inside a probe
  # timeout (2026-10-12: TTS down, /health 503).
  def with_deploy_bundle(path_dir = Dir.mktmpdir("deploy-bundle-"))
    FileUtils.mkdir_p(File.join(@root, ".bundle"))
    File.write(File.join(@root, ".bundle", "config"), %(---\nBUNDLE_PATH: "#{path_dir}"\n))
    yield path_dir
  ensure
    FileUtils.rm_rf(path_dir)
  end

  def test_a_satisfied_deploy_bundle_is_used_read_only_without_a_private_store
    with_deploy_bundle do |dir|
      manager = fake_manager([[true, "The Gemfile's dependencies are satisfied", ""]])
      result = manager.ensure!

      assert result.success?, result.output.to_s
      refute(@commands.any? { |argv, *| argv.include?("install") }, "must not install")
      env = @commands.first[2]
      assert_equal dir, env["BUNDLE_PATH"]
      assert_equal "true", env["BUNDLE_FROZEN"]
      assert_equal "development:test", env["BUNDLE_WITHOUT"]
      assert_nil env["GEM_HOME"]
      assert env.key?("BUNDLE_APP_CONFIG"), "named with nil so the private app config is unset"
      assert_nil env["BUNDLE_APP_CONFIG"]
      refute(Dir.exist?(File.join(@root, ".master", "bundler")), "no private store may be created")
    end
  end

  # The law-file preflight runs one minitest file in deploy-bundle mode: with
  # the default exclusion it died on Kernel#gem("minitest") on vm23 2026-11-08
  # and vps-deploy refused at preflight-boot. A test boot names its needs, and
  # only :test is kept; development tooling stays out either way.
  def test_a_test_boot_keeps_the_test_group_in_deploy_bundle_mode
    with_deploy_bundle do |dir|
      manager = fake_manager([[true, "The Gemfile's dependencies are satisfied", ""]])
      manager.ensure!

      assert_equal "development:test", manager.send(:bundle_env)["BUNDLE_WITHOUT"],
                   "a runtime boot keeps the default deploy exclusion"

      test_env = manager.send(:bundle_env, without: "development")
      assert_equal "development", test_env["BUNDLE_WITHOUT"],
                   "the test boot keeps :test so minitest is part of the bundle"
      assert_equal dir, test_env["BUNDLE_PATH"], "the deploy bundle is still the read-only source"
    end
  end

  def test_an_unsatisfied_deploy_bundle_the_user_cannot_write_fails_loudly_without_installing
    with_deploy_bundle do |dir|
      manager = fake_manager([[false, "", "Could not find ferrum-0.17.1 in locally installed gems"]])
      File.stub(:writable?, false) do
        result = manager.ensure!

        refute result.success?
        assert_includes result.message, dir
        assert_includes result.message, "run vps-deploy"
        assert_includes result.output, "Could not find ferrum"
        refute(@commands.any? { |argv, *| argv.include?("install") }, "must not install")
      end
    end
  end

  def test_bundle_commands_drop_the_parents_bundler_preload
    manager = fake_manager([[true, "ok", ""]])
    manager.instance_variable_get(:@env).merge!("BUNDLER_SETUP" => "/web/bundler/setup", "BUNDLE_BIN_PATH" => "/web/bundle")
    manager.ensure!

    env = @commands.first[2]
    %w[BUNDLER_SETUP BUNDLE_BIN_PATH BUNDLER_VERSION].each do |key|
      assert env.key?(key) && env[key].nil?, "#{key} must be unset for the child bundle"
    end
  end

  def test_clean_bundle_does_not_install_or_touch_lock
    manager = fake_manager([[true, "The Gemfile's dependencies are satisfied", ""]])
    before = File.read(File.join(@root, "Gemfile.lock"))

    result = manager.ensure!

    assert result.success?
    assert_equal ["check"], @commands.first.first[1..]
    assert_equal [RbConfig.ruby, "-rbundler/setup", "-rjson", "-e", "exit"], @commands.last.first
    assert_equal 2, @commands.length
    assert_equal before, File.read(File.join(@root, "Gemfile.lock"))
  end

  def test_install_rebuilds_native_bundle_before_reporting_success
    responses = [
      [false, "", "dependencies missing"],
      [true, "Bundle complete", ""],
      [false, "", "linked to incompatible libruby"],
      [true, "Installed native extensions", ""],
      [true, "", ""],
    ]
    manager = fake_manager(responses)

    result = manager.ensure!

    assert result.success?
    assert_equal ["check"], @commands[0].first[1..]
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands[1].first[1..]
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands[3].first[1..]
  end

  def test_install_repairs_when_the_install_command_itself_hits_stale_native_code
    responses = [
      [false, "", "dependencies missing"],
      [false, "", "linked to incompatible /opt/homebrew/Cellar/ruby/4.0.5/lib/libruby.4.0.dylib"],
      [true, "Bundle complete", ""],
      [true, "", ""],
    ]
    manager = fake_manager(responses)
    FileUtils.mkdir_p(manager.send(:bundle_gems_path))

    result = manager.ensure!

    assert result.success?
    assert result.changed
    assert_equal ["check"], @commands[0].first[1..]
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands[1].first[1..]
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands[2].first[1..]
  end

  def test_native_abi_repair_failure_does_not_install_os_packages
    responses = [
      [false, "", "dependencies missing"],
      [true, "Bundle complete", ""],
      [false, "", "linked to incompatible libruby"],
      [false, "", "pristine failed"],
    ]
    manager = fake_manager(responses)
    manager.define_singleton_method(:package_commands) do
      raise "OS package recovery must not run for ABI repair failure"
    end

    result = manager.ensure!

    refute result.success?
    assert_includes result.message, "native extension repair failed"
  end

  def test_bundler_path_rejects_an_executable_without_the_pinned_spec
    manager = MANAGER.new(
      root: @root,
      env: { "PATH" => "/bin", "MASTER_AUTO_INSTALL" => "1", "MASTER_AUTO_BUNDLE" => "1" },
      out: StringIO.new,
      home: @root,
    )
    manager.define_singleton_method(:bundler_spec) { |_version| nil }

    assert_nil manager.send(:bundler_path, "4.0.5")
  end

  def test_missing_bundler_installs_into_separate_tool_store
    installed = false
    manager = fake_manager([[true, "installed", ""]], bundler: false)
    manager.define_singleton_method(:bundler_path) do |_version|
      installed ? "/fake/bundle" : nil
    end
    manager.define_singleton_method(:gem_command) { "/fake/gem" }
    commands = @commands
    manager.define_singleton_method(:run) do |command, chdir:, env:|
      commands << [command, chdir, env]
      installed = true
      [true, "installed", ""]
    end

    result = manager.send(:ensure_bundler)

    assert result.success?
    command = @commands.first.first
    assert_equal ["/fake/gem", "install", "bundler", "-v", "4.0.5", "--no-document"], command[0, 6]
    assert_equal "--install-dir", command[6]
    assert_match(%r{/.master/bundler/[0-9a-f]{16}/bundler$}, command[7])
  end

  def test_missing_bundle_installs_bundler_then_rechecks
    installed = false
    responses = [[true, "installed", ""], [true, "The Gemfile's dependencies are satisfied", ""]]
    manager = fake_manager(responses, bundler: false)
    manager.define_singleton_method(:bundler_path) do |_version|
      installed ? "/fake/bundle" : nil
    end
    manager.define_singleton_method(:gem_command) { "/fake/gem" }
    commands = @commands
    manager.define_singleton_method(:run) do |command, chdir:, env:|
      commands << [command, chdir, env]
      installed = true if command.first(2) == ["/fake/gem", "install"]
      responses.shift || [true, "", ""]
    end

    result = manager.ensure!

    assert result.success?
    bundler_command = @commands.find { |row| row.first.first(2) == ["/fake/gem", "install"] }
    refute_nil bundler_command
    assert_equal @root, bundler_command[1]
    assert_includes @commands.map(&:first), ["/fake/bundle", "check"]
  end

  def test_resolver_conflict_fails_with_explicit_non_mutating_message
    manager = fake_manager([
      [false, "", "dependencies missing"],
      [false, "", "Could not find compatible versions for gem 'ruby_llm'"],
    ])

    result = manager.ensure!

    refute result.success?
    assert_includes result.message, "constraints conflict"
    assert_includes result.message, "no automatic lockfile rewrite"
    assert_equal ["check"], @commands.first.first[1..]
    assert_equal ["install", "--jobs", "4", "--retry", "3"], @commands.last.first[1..]
  end

  # Permission errors are not compiler failures. Keep the shared bundle intact
  # and fall back to a user-writable bundle store.
  def test_permission_failure_uses_user_bundle_path_before_native_repair
    bundle_key = [RbConfig::CONFIG.fetch("ruby_version", RUBY_VERSION), RUBY_PLATFORM].join("-")
    user_path = File.join(@root, ".local", "share", "master", "bundles", bundle_key)
    manager = fake_manager([
      [false, "", "Permission denied writing /shared/bundle"],
      [true, "", ""],
      [true, "bundle installed", ""],
    ])

    result = manager.send(:install_bundle)

    assert result.success?, result.message
    assert_equal "bundle installed in user path", result.message
    assert_equal ["/fake/bundle", "config", "set", "--local", "path", user_path], @commands[1].first
    refute @commands.any? { |row| row.first.include?("pkg_add") }
  end

  def test_native_build_failure_requires_explicit_system_package_approval
    manager = fake_manager([
      [false, "", "extconf failed: sqlite3.h not found"],
      [false, "", "extconf failed: sqlite3.h not found"],
    ])
    manager.define_singleton_method(:package_manager_name) { :openbsd }
    manager.define_singleton_method(:package_commands) do
      [[["doas", "-n", "pkg_add", "-I", "pkgconf", "gmake"], "pkg_add"]]
    end

    result = manager.ensure!

    refute result.success?
    assert_match(/explicit approval/, result.output)
    assert_includes result.output, "pkgconf gmake sqlite3 libffi"
    refute @commands.any? { |row| row.first.first == "doas" || row.first.first == "pkg_add" }
  end

  def test_system_package_failure_is_returned_with_its_diagnostic
    manager = fake_manager([])
    bundle = MANAGER::Result.new(
      ok: false, changed: false, bundler: true, bundle: false, system: nil,
      message: "bundle install failed", output: "extconf failed: missing headers",
    )
    manager.define_singleton_method(:ensure_bundler) do
      MANAGER::Result.new(
        ok: true, changed: false, bundler: true, bundle: nil, system: nil,
        message: "bundler ready", output: nil,
      )
    end
    manager.define_singleton_method(:ensure_bundle) { bundle }
    manager.define_singleton_method(:system_recovery_failure?) { |_result| true }
    manager.define_singleton_method(:install_system_packages_for_recovery) do
      { ok: false, changed: false, command: nil, output: "pkg_add: permission denied" }
    end

    result = manager.ensure!

    refute result.success?
    assert_match(/system build dependencies unavailable/, result.message)
    assert_includes result.output, "missing headers"
    assert_includes result.output, "pkg_add: permission denied"
  end

  # Interactive approval is gathered once before OS packages are installed;
  # the native build is then retried through the ordinary locked-bundle verifier.
  def test_native_build_failure_prompts_for_system_packages_and_retries
    responses = [
      [false, "", "extconf failed: sqlite3.h not found"],
      [false, "", "extconf failed: sqlite3.h not found"],
      [true, "system packages installed", ""],
      [true, "The Gemfile's dependencies are satisfied", ""],
    ]
    input = StringIO.new("yes\n")
    input.define_singleton_method(:tty?) { true }
    output = StringIO.new
    output.define_singleton_method(:tty?) { true }
    manager = fake_manager(responses, input:, out: output)
    manager.define_singleton_method(:package_manager_name) { :termux }
    manager.define_singleton_method(:package_commands) do
      [[["pkg", "install", "-y", "sqlite"], "pkg"]]
    end

    result = manager.ensure!

    assert result.success?
    assert_includes output.string, "MASTER needs native build prerequisites"
    assert_includes output.string, "Install these system packages now? [y/N]"
    assert @commands.any? { |row| row.first == ["pkg", "install", "-y", "sqlite"] }
  end

  def test_declining_the_system_package_prompt_does_not_install_os_packages
    responses = [
      [false, "", "extconf failed: sqlite3.h not found"],
      [false, "", "extconf failed: sqlite3.h not found"],
    ]
    input = StringIO.new("no\n")
    input.define_singleton_method(:tty?) { true }
    output = StringIO.new
    output.define_singleton_method(:tty?) { true }
    manager = fake_manager(responses, input:, out: output)
    manager.define_singleton_method(:package_manager_name) { :termux }
    manager.define_singleton_method(:package_commands) do
      [[["pkg", "install", "-y", "sqlite"], "pkg"]]
    end

    result = manager.ensure!

    refute result.success?
    assert_includes result.output, "explicit approval"
    refute @commands.any? { |row| row.first.first == "pkg" }
  end

  # Pre-authorized, unattended hosts can install without an interactive prompt.
  def test_native_build_failure_installs_system_packages_and_retries
    responses = [
      [false, "", "extconf failed: sqlite3.h not found"],
      [false, "", "extconf failed: sqlite3.h not found"],
      [true, "system packages installed", ""],
      [true, "The Gemfile's dependencies are satisfied", ""],
    ]

    manager = fake_manager(responses)
    manager.define_singleton_method(:package_commands) do
      [[["pkg", "install", "-y", "sqlite"], "pkg"]]
    end
    manager.instance_variable_get(:@env)["MASTER_AUTO_SYSTEM_PACKAGES"] = "1"

    result = manager.ensure!

    refute_empty @commands
    assert result.success?
    assert @commands.any? { |row| row.first == ["pkg", "install", "-y", "sqlite"] }
  end

  def test_install_and_update_recovery_require_explicit_package_approval
    bundle_failure = MANAGER::Result.new(
      ok: false, changed: false, bundler: true, bundle: false, system: nil,
      message: "bundle install failed", output: "extconf failed: missing headers",
    )
    bundler_ready = MANAGER::Result.new(
      ok: true, changed: false, bundler: true, bundle: nil, system: nil,
      message: "bundler ready", output: nil,
    )
    denied = {
      ok: false, changed: false, command: nil,
      output: "system build dependency installation requires explicit approval",
    }
    install_manager = fake_manager([])
    install_manager.define_singleton_method(:ensure_bundler) { bundler_ready }
    install_manager.define_singleton_method(:install_bundle) { bundle_failure }
    install_manager.define_singleton_method(:install_system_packages_for_recovery) { denied }

    install_result = install_manager.install!
    refute install_result.success?
    assert_includes install_result.output, "explicit approval"

    update_manager = fake_manager([])
    update_manager.define_singleton_method(:ensure_bundler) { bundler_ready }
    update_manager.define_singleton_method(:run_bundle) { |*| [false, "", "extconf failed: missing headers"] }
    update_manager.define_singleton_method(:install_system_packages_for_recovery) { denied }

    update_result = update_manager.update!
    refute update_result.success?
    assert_includes update_result.output, "explicit approval"
  end

  def test_debian_runs_update_before_install
    manager = fake_manager([
      [true, "Hit", ""],
      [true, "Installed", ""],
    ])
    manager.define_singleton_method(:package_manager_name) { :debian }
    manager.define_singleton_method(:privileged) do |command, label|
      [["sudo", "-n", *command], label]
    end
    manager.define_singleton_method(:run_bundle) do |*args|
      [false, "", "extconf failed: missing compiler"]
    end

    result = manager.send(:install_system_packages)

    assert result[:ok]
    assert_equal [
      ["sudo", "-n", "apt-get", "update"],
      ["sudo", "-n", "apt-get", "install", "-y", *Master::Boot::DependencyManager::SYSTEM_PACKAGES[:debian]],
    ], @commands.map(&:first)
  end

  def test_openbsd_uses_noninteractive_pkg_add_with_privilege
    manager = fake_manager([])
    manager.define_singleton_method(:package_manager_name) { :openbsd }
    manager.define_singleton_method(:root?) { false }
    manager.define_singleton_method(:privileged) do |command, label|
      [[ "doas", "-n", *command ], label]
    end

    argv, label = manager.send(:package_command)
    assert_equal "pkg_add", label
    assert_equal "doas", argv.first
    assert_includes argv, "gmake"
    assert_includes argv, "pkgconf"
  end

  def test_termux_uses_pkg_without_privilege
    manager = fake_manager([])
    manager.define_singleton_method(:package_manager_name) { :termux }

    argv, label = manager.send(:package_command)
    assert_equal "pkg", label
    assert_equal %w[pkg install -y], argv.first(3)
    assert_includes argv, "sqlite"
  end

  def test_system_package_plan_uses_the_canonical_platform_package_list
    manager = fake_manager([])
    manager.define_singleton_method(:package_manager_name) { :termux }
    manager.define_singleton_method(:package_commands) do
      [[["pkg", "install", "-y", "sqlite"], "pkg"]]
    end

    plan = manager.system_package_plan

    assert_equal :termux, plan[:package_manager]
    assert_equal MANAGER::SYSTEM_PACKAGES[:termux], plan[:packages]
    assert_equal ["pkg", "install", "-y", "sqlite"], plan[:commands].first[:argv]
  end

  def test_macos_system_package_plan_uses_homebrew
    manager = fake_manager([])
    manager.define_singleton_method(:package_manager_name) { :macos }

    plan = manager.system_package_plan

    assert_equal :macos, plan[:package_manager]
    assert_equal Master::Boot::DependencyManager::SYSTEM_PACKAGES[:macos], plan[:packages]
    assert_equal ["brew", "install", *Master::Boot::DependencyManager::SYSTEM_PACKAGES[:macos]],
                 plan[:commands].first[:argv]
  end

  # A native gem in a tracked Gemfile needs its shared library, and the Debian
  # plan is what installs it. ruby-vips loads libvips at require time, so a plan
  # without the package reports a healthy deps sweep and boots nothing.
  def test_the_debian_plan_carries_the_shared_library_a_tracked_gemfile_needs
    gemfiles = Dir[File.join(Master::ROOT, "..", "RAILS", "*", "Gemfile")]
    needs_vips = gemfiles.any? { |path| File.read(path).match?(/gem "ruby-vips"/) }

    assert needs_vips, "expected a tracked RAILS Gemfile to require ruby-vips"
    assert_includes MANAGER::SYSTEM_PACKAGES[:debian], "libvips-dev"
  end

  def test_bootstrap_and_master_share_the_same_dependency_preflight
    bootstrap = File.read(File.join(Master::ROOT, "bin", "bootstrap"))
    master = File.read(File.join(Master::ROOT, "bin", "master"))

    assert_includes bootstrap, "Entrypoint.prepare!"
    assert_includes bootstrap, "system_package_plan"
    assert_includes master, "Entrypoint.prepare!"
  end

  def test_boot_probe_uses_the_real_master_boot_path
    source = File.read(File.join(Master::ROOT, "bin", "deps"))

    assert_match(/when "boot"/, source)
    assert_includes source, 'master, "--fast")'
    assert_match(%r{master = File\.join\(ROOT, "bin", "master"\)}, source)
  end

  def test_disabled_automatic_boot_is_a_noop
    manager = fake_manager([])
    manager.instance_variable_get(:@env)["MASTER_AUTO_INSTALL"] = "0"

    result = manager.ensure!

    assert result.success?
    assert_equal "auto-install disabled", result.message
    assert_empty @commands
  end
end

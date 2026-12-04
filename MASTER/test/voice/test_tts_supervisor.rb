# frozen_string_literal: true

require_relative "../test_helper"
require "fileutils"
require "socket"
require "tmpdir"
require "rbconfig"

# Pins the two halves of the 2026-08-01 worker leak: a replacement must retire
# its predecessor, and a merely-busy worker must not be mistaken for a dead one.
#
# What the leak looked like in production: tts-worker is single-threaded, so one
# mid-synthesis cannot answer socket_alive?'s 1s health ping. The supervisor read
# that as death, unlinked the socket and spawned a replacement without stopping
# the original, which then lived forever on an unreachable path. 21 workers were
# holding 309 MB of a 1007 MB box, growing by one a minute — which both starved
# the box into shedding amber/bsdports and forced a cold Ruby+Bundler+EventMachine
# start on nearly every request, so speech took ~20s instead of ~2s.
class TestTtsSupervisor < Minitest::Test
  Sup = Master::Voice::TtsSupervisor

  def setup
    @pids = Sup.instance_variable_get(:@daemon_pids)
    @strikes = Sup.instance_variable_get(:@busy_strikes)
    @saved = [@pids.dup, @strikes.dup]
    @spawned = []
  end

  def teardown
    @spawned.each do |pid|
      # Check child ownership before signalling. A still-unreaped child keeps
      # its PID reserved even when the test has already sent it TERM.
      next if Process.waitpid(pid, Process::WNOHANG)

      Process.kill("KILL", pid)
      Process.waitpid(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @pids.replace(@saved[0])
    @strikes.replace(@saved[1])
  end

  def stub_daemon
    pid = Process.spawn("sleep", "60", out: File::NULL, err: File::NULL)
    @spawned << pid
    pid
  end

  def test_ca_resolution_uses_only_existing_readable_host_paths
    Dir.mktmpdir("master_tts_ca") do |root|
      file = File.join(root, "bundle.pem")
      directory = File.join(root, "certs")
      File.write(file, "test CA fixture")
      Dir.mkdir(directory)

      assert_equal file, Sup.system_ca_file(candidates: [File.join(root, "missing.pem"), file])
      assert_equal directory, Sup.system_ca_dir(candidates: [File.join(root, "missing"), directory])
      assert_nil Sup.system_ca_file(candidates: [File.join(root, "missing.pem")])
      assert_nil Sup.system_ca_dir(candidates: [File.join(root, "missing")])
    end
  end

  def test_worker_tls_environment_never_names_a_missing_ca_path
    env = Sup.tls_environment

    assert env["SSL_CERT_FILE"].nil? || File.file?(env.fetch("SSL_CERT_FILE"))
    assert env["SSL_CERT_DIR"].nil? || File.directory?(env.fetch("SSL_CERT_DIR"))
  end

  def test_daemon_env_carries_the_prepared_master_bundle
    previous = %w[BUNDLE_PATH BUNDLE_APP_CONFIG GEM_HOME GEM_PATH].to_h { |key| [key, ENV[key]] }
    ENV["BUNDLE_PATH"] = "/tmp/master-private-bundle"
    ENV["BUNDLE_APP_CONFIG"] = "/tmp/master-private-app"
    ENV["GEM_HOME"] = "/tmp/master-private-gems"
    ENV["GEM_PATH"] = "/tmp/master-private-gems"

    env = Sup.daemon_env(Master::ROOT)

    assert_equal "/tmp/master-private-bundle", env["BUNDLE_PATH"]
    assert_equal "/tmp/master-private-app", env["BUNDLE_APP_CONFIG"]
    assert_equal "/tmp/master-private-gems", env["GEM_HOME"]
    assert_equal "/tmp/master-private-gems", env["GEM_PATH"]
    assert_equal File.join(Master::ROOT, "Gemfile"), env["BUNDLE_GEMFILE"]
  ensure
    previous&.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
  end

  def test_retire_daemon_stops_the_predecessor
    slot = 99
    pid = stub_daemon
    @pids[slot] = pid
    assert Sup.process_alive?(pid), "stub daemon should be running before retire"

    Sup.retire_daemon(slot)

    refute Sup.process_alive?(pid), "retire_daemon left the old worker running - this is the leak"
    assert_nil @pids[slot], "retired slot must not keep pointing at a dead pid"
  end

  def test_retire_daemon_escalates_and_reaps_a_direct_child_that_ignores_term
    reader, writer = IO.pipe
    pid = Process.spawn(
      RbConfig.ruby, "-e", 'Signal.trap("TERM", "IGNORE"); puts "ready"; STDOUT.flush; sleep 60',
      out: writer, err: File::NULL
    )
    writer.close
    assert_equal "ready\n", reader.gets, "worker must install its TERM handler before retirement"
    @spawned << pid
    slot = 95
    @pids[slot] = pid

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Sup.retire_daemon(slot)

    refute Sup.process_alive?(pid), "retire_daemon must KILL and reap its child when it ignores TERM"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4.0
  ensure
    reader&.close
    writer&.close
  end

  def test_retire_socket_does_not_unlink_or_signal_an_unowned_worker_socket
    Dir.mktmpdir("t", "/tmp") do |root|
      FileUtils.mkdir_p(File.join(root, ".master"))
      Sup.stub(:pool_size, 2) do
        @pids.delete(0)
        path = Sup.socket_path(root, index: 0)
        server = UNIXServer.new(path)

        Master::Io::Exec.stub(:capture2, ->(*_args, **_options) {
          flunk "retire_socket must not search for foreign workers by command line"
        }) do
          refute Sup.retire_socket(path, root:),
                 "a socket without a worker child owned by this process must be left alone"
        end

        assert File.socket?(path), "the foreign worker socket must not be unlinked"
        server.close
      ensure
        server&.close
      end
    end
  end

  def test_replace_worker_refuses_to_clobber_a_foreign_socket
    Dir.mktmpdir("t", "/tmp") do |root|
      FileUtils.mkdir_p(File.join(root, ".master"))
      Sup.stub(:pool_size, 2) do
        @pids.delete(0)
        path = Sup.socket_path(root, index: 0)
        server = UNIXServer.new(path)

        Sup.stub(:spawn_daemon, ->(**_options) { flunk "foreign socket must not be replaced" }) do
          refute Sup.replace_worker(root:, path:, index: 0)
        end
        assert File.socket?(path)
        server.close
      ensure
        server&.close
      end
    end
  end

  def test_replace_worker_recovers_an_unowned_socket_without_a_listener
    Dir.mktmpdir("tts", "/tmp") do |root|
      FileUtils.mkdir_p(File.join(root, ".master"))
      Sup.stub(:pool_size, 2) do
        @pids.delete(0)
        path = Sup.socket_path(root, index: 0)
        server = UNIXServer.new(path)
        server.close
        spawned = false

        Sup.stub(:spawn_daemon, ->(**_options) { spawned = true }) do
          Sup.stub(:wait_for_socket, ->(*) { true }) do
            assert Sup.replace_worker(root:, path:, index: 0)
          end
        end

        assert spawned, "a refused socket is stale and must not block a replacement"
        refute File.exist?(path), "the stale socket path must be removed before replacement"
      ensure
        server&.close
      end
    end
  end

  def test_retire_socket_uses_the_slot_of_its_canonical_owned_path
    seen = []
    Dir.mktmpdir("t", "/tmp") do |root|
      FileUtils.mkdir_p(File.join(root, ".master"))
      pid = stub_daemon
      @pids[1] = pid
      path = Sup.socket_path(root, index: 1)

      Sup.stub(:pool_size, 2) do
        Sup.stub(:retire_daemon, ->(index) { seen << index; true }) do
          Sup.stub(:with_daemon_lock, ->(_root, index: 0, &blk) { blk.call }) do
            assert Sup.retire_socket(path, root:)
          end
        end
      end
    end

    assert_equal [1], seen
  end

  def test_retire_socket_rejects_a_noncanonical_path_without_touching_slot_zero
    Dir.mktmpdir("master_tts_bad_path") do |root|
      FileUtils.mkdir_p(File.join(root, ".master"))
      arbitrary = File.join(root, ".master", "other.sock")

      Sup.stub(:pool_size, 2) do
        refute Sup.retire_socket(arbitrary, root:)
        refute File.exist?(Sup.socket_path(root, index: 0))
      end
    end
  end

  def test_retire_daemon_never_signals_a_pid_it_does_not_own
    pid = Process.spawn("true", out: File::NULL, err: File::NULL)
    waiter = Process.detach(pid)
    waiter.join
    slot = 94
    @pids[slot] = pid

    Process.stub(:kill, ->(*_args) { flunk "an ECHILD PID must never be signalled" }) do
      assert_nil Sup.retire_daemon(slot)
    end
    refute @pids.key?(slot)
  ensure
    if pid && waiter&.alive?
      Process.kill("KILL", pid) rescue nil
      waiter.join(1.0)
    end
  end

  def test_retire_daemon_is_safe_when_nothing_was_spawned
    @pids.delete(98)
    assert_nil Sup.retire_daemon(98)
  end

  def test_busy_worker_is_not_replaced_until_it_stops_answering_repeatedly
    Dir.mktmpdir("master_tts_busy") do |dir|
      path = File.join(dir, "tts-0.sock")
      server = UNIXServer.new(path)   # a socket nobody answers on: "busy"
      slot = 97
      @pids[slot] = stub_daemon
      @strikes.delete(slot)

      # The first probes must read as busy, so the caller queues on the socket
      # instead of throwing away an in-flight synthesis.
      assert Sup.busy_not_dead?(path, slot), "first silent probe must read as busy"
      assert Sup.busy_not_dead?(path, slot), "second silent probe must read as busy"
      # ...but a worker that never answers is genuinely wedged and gets replaced.
      refute Sup.busy_not_dead?(path, slot), "a worker silent #{Sup::BUSY_STRIKES}x must be replaced"
    ensure
      server&.close
    end
  end

  # The 2026-08-09 wedge: .master/tts-worker-0.starting stood for a day after a
  # spawn died between mkdir and rmdir, so slot 0 of the pool answered false after
  # burning START_TIMEOUT_S, on every call, forever.
  def test_with_daemon_lock_breaks_an_abandoned_lock_instead_of_waiting_it_out
    Dir.mktmpdir("master_tts_lock") do |dir|
      lock = Sup.lock_path(dir, index: 0)
      FileUtils.mkdir_p(File.dirname(lock))
      Dir.mkdir(lock, 0o700)
      abandoned = Time.now - (Sup::STALE_LOCK_S + 1)
      File.utime(abandoned, abandoned, lock)

      ran = false
      started = Time.now
      Sup.with_daemon_lock(dir, index: 0) { ran = true }

      assert ran, "an abandoned lock must be broken, not waited out"
      assert_operator Time.now - started, :<, Sup::START_TIMEOUT_S,
                      "breaking an abandoned lock must not cost the full start timeout"
      refute Dir.exist?(lock), "the lock must be released once the block returns"
    end
  end

  def test_a_lock_a_live_holder_just_took_is_left_alone
    Dir.mktmpdir("master_tts_fresh_lock") do |dir|
      lock = Sup.lock_path(dir, index: 0)
      FileUtils.mkdir_p(File.dirname(lock))
      Dir.mkdir(lock, 0o700)

      refute Sup.break_stale_lock(lock), "a lock younger than STALE_LOCK_S belongs to somebody"
      assert Dir.exist?(lock), "a live holder's lock must survive the probe"
    end
  end

  def test_fast_mode_uses_existing_socket_without_health_probe_or_respawn
    # macOS's per-user TMPDIR plus .master/tts.sock outruns the 104-byte sun_path limit; /tmp keeps it short.
    Dir.mktmpdir("tts", "/tmp") do |dir|
      server = nil

      # The socket name depends on the pool size, so it is named under the same stub next_socket sees.
      Sup.stub(:pool_size, 1) do
        socket = Sup.socket_path(dir, index: 0)
        FileUtils.mkdir_p(File.dirname(socket))
        server = UNIXServer.new(socket)

        Master::Voice::Speech.stub(:fast_tts_mode?, true) do
          Sup.stub(:socket_alive?, ->(*) { raise "health probe should not run in fast mode" }) do
            Sup.instance_variable_set(:@pool_rr, 0)
            assert_equal socket, Sup.next_socket(dir)
          end
        end
      end

    ensure
      server&.close
    end
  end

  def test_socket_health_rejects_a_stale_worker_generation
    Dir.mktmpdir("master_tts_generation") do |dir|
      worker = File.join(dir, "bin", "tts-worker")
      FileUtils.mkdir_p(File.dirname(worker))
      File.write(worker, "current worker")
      path = File.join(dir, "tts-0.sock")
      server = UNIXServer.new(path)
      expected = Sup.send(:worker_version, dir)
      received = nil
      thread = Thread.new do
        client = server.accept
        received = client.gets
        client.write("ok #{expected}\n")
        client.close
      end

      assert Sup.socket_alive?(path, root: dir), "current worker generation must pass health"
      thread.join
      assert_equal "{\"health\":true}\n", received
    ensure
      server&.close
      thread&.kill
    end
  end

  def test_socket_health_rejects_the_legacy_unversioned_ok_response
    Dir.mktmpdir("master_tts_legacy") do |dir|
      worker = File.join(dir, "bin", "tts-worker")
      FileUtils.mkdir_p(File.dirname(worker))
      File.write(worker, "current worker")
      path = File.join(dir, "tts-0.sock")
      server = UNIXServer.new(path)
      thread = Thread.new do
        client = server.accept
        client.gets
        client.write("ok\n")
        client.close
      end

      refute Sup.socket_alive?(path, root: dir), "an old unversioned daemon must be rejected"
      thread.join
    ensure
      server&.close
      thread&.kill
    end
  end

  def test_dead_pid_is_never_treated_as_busy
    Dir.mktmpdir("master_tts_dead") do |dir|
      path = File.join(dir, "tts-0.sock")
      server = UNIXServer.new(path)
      slot = 96
      pid = stub_daemon
      Process.kill("KILL", pid)
      # stub_daemon detaches, so a reaper thread collects it — waitpid here would
      # raise ECHILD. Poll for the pid to actually disappear instead.
      50.times { break unless Sup.process_alive?(pid); sleep 0.02 }
      @pids[slot] = pid
      @strikes.delete(slot)

      refute Sup.busy_not_dead?(path, slot), "a dead worker must be replaced immediately"
    ensure
      server&.close
    end
  end
end

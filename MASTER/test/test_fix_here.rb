# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "open3"
require "rbconfig"

class TestFixHere < Minitest::Test
  SCRIPT = File.expand_path("../bin/fix-here", __dir__)

  def test_dry_run_does_not_create_the_worktree_model_directory
    with_worktree do |main, worker, tools_bin|
      write_main_model(main)

      output, status = run_fix_here(worker, tools_bin, "MASTER", "--dry")

      assert status.success?, output
      refute File.exist?(File.join(worker, "MASTER/.master")),
             "--dry must not create a directory while declining to copy the config"
    end
  end

  def test_production_host_refuses_fix_before_disk_probe_or_child_boot
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(
        worker, tools_bin, "MASTER", env: { "PUB5_PRODUCTION_HOST" => "1" }
      )

      refute status.success?
      assert_includes output, "/fix is disabled on production vm23"
      refute_includes output, "cannot read free disk"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_failed_disk_probe_is_reported_as_unreadable
    with_worktree do |_main, worker, tools_bin|
      df = File.join(tools_bin, "df")
      File.write(df, "#!/bin/sh\nexit 1\n")
      FileUtils.chmod(0o755, df)

      output, status = run_fix_here(worker, tools_bin, "MASTER", "--dry")

      refute status.success?
      assert_includes output, "cannot read free disk"
      refute_includes output, "need 2.0"
    end
  end

  def test_malformed_disk_probe_output_is_reported_as_unreadable
    with_worktree do |_main, worker, tools_bin|
      df = File.join(tools_bin, "df")
      File.write(df, "#!/bin/sh\nprintf 'not a df table\\n'\n")
      FileUtils.chmod(0o755, df)

      output, status = run_fix_here(worker, tools_bin, "MASTER", "--dry")

      refute status.success?
      assert_includes output, "cannot read free disk"
      refute_includes output, "need 2.0"
    end
  end

  def test_model_none_clears_an_inherited_model
    with_worktree do |main, worker, tools_bin|
      write_main_model(main)

      output, status = run_fix_here(
        worker, tools_bin, "MASTER", "--model", "none", "--no-probe",
        env: { "MASTER_MODEL" => "inherited-model" }
      )

      assert status.success?, output
      log = fix_log(worker)
      assert_includes log, "child-model=UNSET"
      assert_includes log, "fix-probe=0", "--no-probe must disable the in-process LaneProbe as well"
    end
  end

  def test_no_publish_reaches_the_run_and_is_absent_without_the_flag
    with_worktree do |_main, worker, tools_bin|
      _, held = run_fix_here(worker, tools_bin, "MASTER", "--model", "none", "--no-probe", "--no-publish")
      assert held.success?
      assert_includes fix_log(worker), "no-publish=1"

      _, normal = run_fix_here(worker, tools_bin, "MASTER", "--model", "none", "--no-probe")
      assert normal.success?
      assert_includes fix_log(worker), "no-publish=UNSET"
    end
  end

  def test_lane_flag_requires_a_value
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--lane")

      refute status.success?
      assert_includes output, "--lane requires"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_lane_option_after_the_target_is_normalised_and_forwarded
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--model", "none", "--no-probe", "--lane", "visual")

      assert status.success?, output
      log = fix_log(worker)
      assert_includes log, "args=/fix MASTER --lane=visual"
      refute_includes log, "--apply"
    end
  end

  def test_help_is_handled_before_disk_or_tree_validation
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "--help")

      assert status.success?, output
      assert_includes output, "--model ID"
      assert_includes output, "--lane LANE"
      assert_includes output, "--mode repair|audit|visual|elevate|all"
      assert_includes output, "--apply"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_apply_requires_an_explicit_write_mode_before_starting
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--apply")

      refute status.success?
      assert_includes output, "--apply requires explicit --mode=repair|elevate|all"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_mode_flag_requires_a_value
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--mode")

      refute status.success?
      assert_includes output, "--mode requires repair, audit, visual, elevate or all"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_model_flag_requires_a_value
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--model")

      refute status.success?
      assert_includes output, "--model requires"
      refute File.exist?(File.join(worker, "MASTER/.master"))
    end
  end

  def test_a_child_that_exits_zero_after_an_option_error_fails_the_wrapper
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(
        worker, tools_bin, "MASTER", "--model", "none", "--no-probe",
        env: { "FAKE_FIRST_LINE" => "cli0: option error, invalid option: --max-files=25" }
      )

      assert_equal 70, status.exitstatus, output
      assert_includes output, "rejected an option"
    end
  end

  def test_no_critique_and_the_check_list_reach_the_run
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(worker, tools_bin, "MASTER", "--model", "none", "--no-probe", "--no-critique", "--checks=lexical,sprawl")

      assert_equal 0, status.exitstatus, output
      log = fix_log(worker)
      assert_includes log, "args=/fix MASTER --no-critique"
      refute_includes log, "--apply"
      assert_includes log, "checks=lexical,sprawl"
    end
  end

  # Extra wrapper args => [strings the forwarded command line holds, whether --apply is among them].
  FORWARDING = {
    [] => [["args=/fix MASTER"], false],
    %w[--mode repair --apply] => [["--mode=repair", "--apply"], true],
    %w[--read-only] => [["args=/fix MASTER --read-only"], false],
    %w[--dry-run] => [["args=/fix MASTER --dry-run"], false],
  }.freeze

  def test_default_fix_here_run_is_read_only_and_explicit_apply_is_forwarded
    with_worktree do |_main, worker, tools_bin|
      FORWARDING.each do |extra, (expected, applies)|
        output, status = run_fix_here(worker, tools_bin, "MASTER", "--model", "none", "--no-probe", *extra)
        assert status.success?, output

        log = fix_log(worker)
        assert_empty expected - log.scan(Regexp.union(expected)), extra.inspect
        assert_equal applies, log.include?("--apply"), extra.inspect
      end
    end
  end

  def test_a_child_that_never_starts_fix_fails_the_wrapper
    with_worktree do |_main, worker, tools_bin|
      output, status = run_fix_here(
        worker, tools_bin, "MASTER", "--model", "none", "--no-probe",
        env: { "FAKE_FIRST_LINE" => "master0: booted" }
      )

      assert_equal 70, status.exitstatus, output
      assert_includes output, "never started"
    end
  end

  def test_term_to_the_wrapper_reaches_the_run
    with_worktree do |_main, worker, tools_bin|
      pidfile = File.join(worker, "child.pid")
      env = { "PATH" => "#{tools_bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}", "FAKE_PIDFILE" => pidfile }
      wrapper = Process.spawn(env, RbConfig.ruby, File.join(worker, "MASTER/bin/fix-here"), "MASTER", "--model", "none", "--no-probe",
                              chdir: worker, out: File::NULL, err: File::NULL)
      30.times { break if File.exist?(pidfile) && !File.read(pidfile).empty?; sleep 0.2 }
      child = File.read(pidfile).to_i
      Process.kill("TERM", wrapper)
      Process.wait(wrapper)
      sleep 0.3
      gone = begin
        Process.kill(0, child) && false
      rescue Errno::ESRCH
        true
      end
      Process.kill("KILL", child) unless gone
      assert gone, "the run kept going after the wrapper was terminated"
    end
  end

  def test_a_run_that_ignores_term_is_killed_after_the_grace_period
    with_worktree do |_main, worker, tools_bin|
      pidfile = File.join(worker, "child.pid")
      env = { "PATH" => "#{tools_bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}", "FAKE_PIDFILE" => pidfile,
              "FAKE_IGNORE_TERM" => "1", "FIX_HERE_KILL_AFTER_S" => "2" }
      wrapper = Process.spawn(env, RbConfig.ruby, File.join(worker, "MASTER/bin/fix-here"), "MASTER", "--model", "none", "--no-probe",
                              chdir: worker, out: File::NULL, err: File::NULL)
      30.times { break if File.exist?(pidfile) && !File.read(pidfile).empty?; sleep 0.2 }
      child = File.read(pidfile).to_i
      Process.kill("TERM", wrapper)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Process.wait(wrapper)
      sleep 0.3
      gone = begin
        Process.kill(0, child) && false
      rescue Errno::ESRCH
        true
      end
      Process.kill("KILL", child) unless gone
      assert gone, "a run that ignores TERM outlived the wrapper"
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 15
    end
  end

  def test_invalid_termination_grace_refuses_before_child_spawn
    with_worktree do |_main, worker, tools_bin|
      pidfile = File.join(worker, "child.pid")
      output, status = run_fix_here(
        worker, tools_bin, "MASTER", "--model", "none", "--no-probe",
        env: { "FAKE_PIDFILE" => pidfile, "FIX_HERE_KILL_AFTER_S" => "invalid" }
      )

      refute status.success?
      assert_includes output, "FIX_HERE_KILL_AFTER_S must be a positive integer"
      refute File.exist?(pidfile)
    end
  end

  def test_write_run_without_a_startup_heartbeat_is_stopped
    with_worktree do |_main, worker, tools_bin|
      pidfile = File.join(worker, "child.pid")
      output, status = run_fix_here(
        worker, tools_bin, "MASTER", "--model", "none", "--no-probe", "--mode", "repair", "--apply",
        env: { "FAKE_PIDFILE" => pidfile, "MASTER_FIX_ABORT_S" => "2", "FIX_HERE_KILL_AFTER_S" => "2" }
      )

      assert_equal 75, status.exitstatus, output
      assert_includes output, "transition_missing: no current startup heartbeat"
      assert File.file?(pidfile)
      assert_raises(Errno::ESRCH) { Process.kill(0, Integer(File.read(pidfile))) }
    end
  end

  # The run sits in its own process group; an inherited terminal stdin would stop it with
  # SIGTTIN and hang the wrapper. A held-open pipe stands in for the terminal here.
  def test_the_run_never_reads_the_wrappers_stdin
    with_worktree do |_main, worker, tools_bin|
      reader, writer = IO.pipe
      wrapper = spawn_fix_here(worker, tools_bin, env: { "FAKE_READ_STDIN" => "1" }, in: reader)
      reader.close
      finished = 100.times.any? { sleep 0.1; Process.wait(wrapper, Process::WNOHANG) }
      Process.kill("KILL", wrapper) unless finished
      writer.close

      assert finished, "the run blocked reading the wrapper's stdin"
      assert_includes fix_log(worker), "stdin=empty"
    end
  end

  def test_lane_readiness_is_owned_by_the_single_fix_runtime
    with_worktree do |main, worker, tools_bin|
      write_main_model(main)
      output, status = run_fix_here(worker, tools_bin, "MASTER")

      assert status.success?, output
      log = fix_log(worker)
      assert_includes log, "child-model=saved-model"
      assert_includes log, "fix-probe=UNSET", "the normal /fix preflight owns the request"
      assert_includes log, "args=/fix MASTER"
      refute_includes log, "--apply"
      refute_includes log, "what bug does def total", "the wrapper must not boot a second chat session"
    end
  end

  def test_the_launchers_fall_back_when_the_path_ruby_is_unusable
    Dir.mktmpdir("shim") do |dir|
      File.write(File.join(dir, "ruby"), "#!/bin/sh\necho \"rbenv: version 9.9.9 is not installed\" >&2\nexit 1\n")
      FileUtils.chmod(0o755, File.join(dir, "ruby"))
      env = { "PATH" => "#{dir}:/usr/bin:/bin" }
      %w[fix-here].each do |name|
        out, status = Open3.capture2e(env, File.expand_path("../bin/#{name}", __dir__), "--help")

        refute_includes out, "is not installed", "#{name}: #{out}"
        assert status.exitstatus.is_a?(Integer), name
      end
    end
  end

  private

  # Stands in for bin/master: prints what the wrapper handed it, and can hold, exit or read stdin on cue.
  FAKE_MASTER = <<~'FAKE'
    #!/usr/bin/env ruby
    trap('TERM', 'IGNORE') if ENV['FAKE_IGNORE_TERM']
    puts ENV.fetch('FAKE_FIRST_LINE', 'fix0 fake run')
    $stdout.flush
    exit ENV['FAKE_EXIT'].to_i if ENV['FAKE_EXIT']

    puts 'stdin=' + ($stdin.read.to_s.empty? ? 'empty' : 'data') if ENV['FAKE_READ_STDIN']
    if ENV['FAKE_PIDFILE'] then File.write(ENV['FAKE_PIDFILE'], Process.pid.to_s); sleep 60 end
    puts 'child-model=' + ENV.fetch('MASTER_MODEL', 'UNSET')
    puts 'fix-probe=' + ENV.fetch('MASTER_FIX_PROBE', 'UNSET')
    puts 'no-publish=' + ENV.fetch('MASTER_FIX_NO_PUBLISH', 'UNSET')
    puts 'args=' + ARGV.join(' ')
    puts 'checks=' + ENV.fetch('MASTER_FIX_CHECK_STAGES', 'UNSET')
  FAKE

  def with_worktree
    Dir.mktmpdir("fix-here-test") do |directory|
      main = File.join(directory, "main")
      worker = File.join(directory, "worker")
      tools_bin = File.join(directory, "bin")
      FileUtils.mkdir_p(File.join(main, "MASTER/bin"))
      FileUtils.mkdir_p(tools_bin)
      FileUtils.cp(SCRIPT, File.join(main, "MASTER/bin/fix-here"))
      FileUtils.cp(File.expand_path("../bin/ruby", __dir__), File.join(main, "MASTER/bin/ruby"))
      FileUtils.chmod(0o755, File.join(main, "MASTER/bin/ruby"))
      # fix-here loads the paths, parse sweep, stall watch and fix kernel from lib: link the real one.
      File.symlink(File.expand_path("../lib", __dir__), File.join(main, "MASTER/lib"))
      File.write(
        File.join(main, "MASTER/bin/master"),
        FAKE_MASTER,
      )
      FileUtils.chmod(0o755, File.join(main, "MASTER/bin/fix-here"))
      FileUtils.chmod(0o755, File.join(main, "MASTER/bin/master"))
      File.write(
        File.join(tools_bin, "df"),
        "#!/bin/sh\nprintf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/test 100000000 1 100000000 1%% /\\n'\n",
      )
      FileUtils.chmod(0o755, File.join(tools_bin, "df"))

      git(main, "init", "-q", "--initial-branch=main")
      git(main, "config", "user.name", "MASTER test")
      git(main, "config", "user.email", "master-test@example.invalid")
      git(main, "add", "-A")
      git(main, "commit", "-qm", "test fixture")
      git(main, "worktree", "add", "-q", "-b", "worker", worker, "HEAD")

      yield main, worker, tools_bin
    end
  end

  def fix_log(worker) = File.read(File.join(worker, ".master/fix-MASTER.log"))

  def spawn_fix_here(worker, tools_bin, env: {}, **io)
    path = { "PATH" => "#{tools_bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}" }
    Process.spawn(path.merge(env), RbConfig.ruby, File.join(worker, "MASTER/bin/fix-here"),
                  "MASTER", "--model", "none", "--no-probe", chdir: worker, out: File::NULL, err: File::NULL, **io)
  end

  def write_main_model(main)
    path = File.join(main, "MASTER/.master/config.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "model: saved-model\n")
  end

  def run_fix_here(worker, tools_bin, *args, env: {})
    child_env = {
      "PATH" => "#{tools_bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}",
    }.merge(env)
    Open3.capture2e(child_env, RbConfig.ruby, File.join(worker, "MASTER/bin/fix-here"), *args, chdir: worker)
  end

  def git(root, *args)
    _output, status = Open3.capture2e("git", "-C", root, *args)
    raise "git fixture command failed: #{args.join(' ')}" unless status.success?
  end
end

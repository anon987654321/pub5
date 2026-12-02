# frozen_string_literal: true

ENV["MT_NO_PLUGINS"] = "1"
ENV["MASTER_TTS_MODE"] = "classic"
# The pool's live probes sign-in-check CLIs, ask OpenRouter for a balance and
# knock on local server ports; a suite that did so would grade this machine.
ENV["MASTER_NO_POOL_PROBES"] = "1"
# The suite is the proof: a test that drives a writing /fix pass must not start
# the whole suite again from inside it.
ENV["MASTER_IN_PROOF"] = "1"
# A proof baseline kept on disk by a test would be reused by a real run on the same tree.
ENV["MASTER_PROOF_STORE"] = "0"
# A test run must not leave the next real /fix a residual to resume from.
require "tmpdir"
ENV["MASTER_FIX_RESIDUAL"] = File.join(Dir.tmpdir, "master-test-residual-#{Process.pid}.json")
MASTER_TEST_FIX_RESIDUAL_PATH = ENV.fetch("MASTER_FIX_RESIDUAL").dup.freeze
# The semantic disk cache is a run instrument, not a test instrument: a test
# that judged a file must not hand its verdicts to the next real /fix, and a
# real run's verdicts must not pre-answer a test. Tests that exercise the
# cache itself point MASTER_SEMANTIC_CACHE_PATH at their own tmp file and
# re-enable it locally.
ENV["MASTER_SEMANTIC_CACHE"] = "0"
# Scripted CDP doubles answer only the verbs a test names; stress states and
# extra engines are exercised by their own tests, which switch them on.
ENV["MASTER_VISUAL_STRESS"] = "0"
ENV["MASTER_VISUAL_ENGINES"] = "chrome"
# /fix tries its own instruments (disk, git, patch, linters) before the first file. Tests of the loop run on
# scratch directories and stubbed models; the instrument check has its own test, which switches it back on.
ENV["MASTER_FIX_INSTRUMENT_CHECK"] = "0"
# A test that counts a law's calls must see the law run; the finding cache has its own test.
ENV["MASTER_SCAN_CACHE"] = "0"
# A test that stubs an instrument must not leave its rows for a real measurement to reuse.
ENV["MASTER_RATCHET_CACHE"] = "0"
# A test whose narrator speaks started the bard's music bed through the speakers, mid-suite.
ENV["MASTER_BED"] = "0"
# The machine's own lane state graded routing tests: a real agy quota, a key in
# ~/.config/master/env and the live health log each changed which lane a test
# saw first. The suite routes against empty state of its own.
ENV["MASTER_NO_ENV_FILES"] = "1"
# `bin/fix-here --model` exports the operator's pin, and the proof inherits it: four routing tests
# graded that pin instead of the choice they set up, so every pinned /fix proved red against itself.
ENV.delete("MASTER_MODEL")
ENV.delete("MASTER_MODEL_STRICT")
# A live gateway in the operator's shell decided which lane routing tests saw
# (the OpenHands sandbox auto-wires MASTER_LLM_GATEWAY_URL at boot). Tests that
# exercise the gateway set it themselves; the rest route against empty state.
ENV.delete("MASTER_LLM_GATEWAY_URL")
ENV.delete("MASTER_LLM_GATEWAY_KEY")
ENV.delete("MASTER_LLM_GATEWAY_FOLD_SYSTEM")
ENV.delete("MASTER_LLM_READ_IDLE_S")

LIVE_STATE_DIR = Dir.mktmpdir("master-test-lanes-")
ENV["MASTER_LANE_QUOTA_PATH"] = File.join(LIVE_STATE_DIR, "lane_quota.yml")
# The operator's shared ~/.config/master/config.yml must not decide what a test reads.
ENV["XDG_CONFIG_HOME"] = File.join(LIVE_STATE_DIR, "config-home")
ENV.delete("MASTER_CONFIG")
ENV["MASTER_MODEL_QUOTA_PATH"] = File.join(LIVE_STATE_DIR, "model_quota.json")
ENV["MASTER_PROVIDER_HEALTH_PATH"] = File.join(LIVE_STATE_DIR, "provider_health.ndjson")
# The hosted-listing cache is routing state like the rest: a test must neither
# read the machine's last-known-good listings nor write its own into the
# operator's runtime tree.
ENV["MASTER_CATALOG_CACHE"] = File.join(LIVE_STATE_DIR, "hosted_models.json")
# A crashed /fix on this machine left its loop claim behind and every
# dispatch_fix test failed with "loop slot held by fix pid 26971".
ENV["MASTER_ACTIVE_LOOP_DIR"] = File.join(LIVE_STATE_DIR, "active_loop")
# The suite runner a test drives keeps its logs and its one-suite lock apart from the
# rake test that is running this file and holds .master/check/suite.lock.
ENV["MASTER_CHECK_LOG_DIR"] = File.join(LIVE_STATE_DIR, "check")
# A test that refuses a repair must not add a row to the run's own refusal log.
ENV["MASTER_FIX_REFUSALS_PATH"] = File.join(LIVE_STATE_DIR, "fix_refusals.jsonl")
# Nor a test's deliberate swallow a row in the error log the run summary reads.
ENV["MASTER_SWALLOW_LOG_PATH"] = File.join(LIVE_STATE_DIR, "swallowed_errors.jsonl")

# Direct test entrypoints must use the same pinned, private bundle as bin/master.
# Otherwise RubyGems can select a host-installed Minitest (or a native gem
# built against another Ruby) before the suite has a chance to activate MASTER.
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
# MASTER_TEST_LIGHT=1 skips the dependency install and the bundler activation
# below, for a host that already has the gems (or cannot reach the network) and
# wants one pure-logic test file to run. The pinned private bundle stays the
# default and the only mode CI and `rake test` use; light mode is a debugging
# aid, never proof (2026-11-23: no agent could run a single test without it).
MASTER_TEST_LIGHT = ENV["MASTER_TEST_LIGHT"] == "1"
unless MASTER_TEST_LIGHT
  require_relative "../lib/boot/dependency_manager"
  test_root = File.expand_path("..", __dir__)
  test_boot = Master::Boot::DependencyManager.new(root: test_root, env: ENV, out: $stderr)
  test_result = test_boot.ensure!
  unless test_result.ok
    abort("deps0: #{test_result.message}\n#{test_result.output}".strip)
  end
  # A test boot keeps the :test group even in deploy-bundle mode: this run IS
  # the test, the law-file preflight needs minitest, and without the group the
  # Kernel#gem activation below dies with "minitest is not part of the bundle"
  # on the deploy host exactly once a deploy bundle exists (measured on vm23
  # 2026-11-08, deploy refused at preflight-boot).
  test_boot.activate_environment!(without: "development")
  require "bundler/setup"
end

if ENV["COVERAGE"] == "1"
  require "simplecov"
  SimpleCov.start do
    add_filter "/test/"
    # Each group names a directory that exists: a group over a missing path is an
    # empty pane, and groups shape the report, not the 85% threshold.
    add_group "Scan", "lib/review/scan"
    add_group "Stages", "lib/cli/stages"
    add_group "Council", "lib/review/council"
    minimum_coverage 85
  end
end

gem "minitest", "~> 5.25" unless MASTER_TEST_LIGHT
require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "fileutils"
require "timeout"

# Load MASTER without booting the CLI
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "master"

# Bound individual tests to prevent hangs, while leaving integration fixtures
# enough room on slower local runs.
#
# A test that needs longer says so by overriding `test_timeout`, rather than the
# global number rising to fit its worst case. One test needs it: TestRatchets
# measures every ratchet across the whole 2871-file corpus, which is a minute of
# honest work and not a hang. Raising the default to cover that would stop the
# other 1593 tests from catching a real one.
MASTER_TEST_TIMEOUT = Integer(ENV.fetch("MASTER_TEST_TIMEOUT", "30"))
MASTER_TEST_PID = Process.pid
# The lane-state scratch directory and the residual file are this run's own; a forked child must
# not remove them while the parent is still running.
Minitest.after_run do
  next unless Process.pid == MASTER_TEST_PID

  FileUtils.rm_rf(LIVE_STATE_DIR)
  FileUtils.rm_f(MASTER_TEST_FIX_RESIDUAL_PATH)
end
require "fix/run_budget"

# A test that wants the kill passes its own killer; every other RunBudget
# raises where it would have sent TERM to this worker.
module TestRunBudgetKiller
  def initialize(*args, killer: nil, **options)
    killer ||= ->(reason) { raise "RunBudget would TERM the test worker: #{reason}" }
    super(*args, killer:, **options)
  end
end
Master::Fix::RunBudget.prepend(TestRunBudgetKiller)

Minitest::Test.class_eval do
  alias_method :run_without_timeout, :run

  def test_timeout = MASTER_TEST_TIMEOUT

  # Environment-dependent skips name the missing capability so a supervised
  # suite can separate host limitations from unexplained skipped coverage.
  def skip_for_environment(tag, reason:)
    label = tag.to_s.strip.downcase
    detail = reason.to_s.gsub(/\s+/, " ").strip
    raise ArgumentError, "environment skip tag must be a lowercase identifier" unless label.match?(/\A[a-z][a-z0-9_.-]*\z/)
    raise ArgumentError, "environment skip needs a reason" if detail.empty?

    test_name = "#{self.class.name || self.class}##{name}"
    STDERR.puts "test-environment-skip0: tag=#{label} test=#{test_name} reason=#{detail}"
    skip("environment[#{label}]: #{detail}")
  end

  def run(*args)
    if ENV["MASTER_TEST_START_MARKERS"] == "1"
      STDERR.puts "test-start0: #{self.class}##{name}"
      STDERR.flush
    end
    watchdog = overrun_watchdog(Thread.current)
    Timeout.timeout(test_timeout) { run_without_timeout(*args) }
  # The watcher delivers the raw ExitException token; where it lands depends on whatever
  # frame was executing at expiry, so a caller's `rescue Timeout::Error` can miss it and the
  # test reports a crash mid-run instead of its deadline. Translate both spellings here.
  rescue Timeout::Error => e
    failed_with(e.class.new("timed out after #{test_timeout}s"))
  rescue Timeout::ExitException
    failed_with(Timeout::Error.new("timed out after #{test_timeout}s"))
  # Minitest passes SystemExit through, so a test that reached exit or abort would end the whole
  # run with no report and name no failure.
  rescue SystemExit => e
    # A forked child's exit ends that child: caught there, the child ran the rest of the suite too.
    raise unless Process.pid == MASTER_TEST_PID

    origin = e.backtrace&.find { |line| !line.include?("/gems/") }
    failed_with(RuntimeError.new("called exit(#{e.status}) at #{origin}"))
  ensure
    watchdog&.kill
    release_leaked_run_budget
  end

  # A test that opens a /fix run (RunBudget.begin_run) and never reaches its
  # finish leaves the run's watchdog thread beating on a deleted tmpdir root.
  # Minutes later its stall rule fires, abort_run! asks git about that root
  # ("fatal: cannot change to .../T/d2026..."), and the default killer sends
  # TERM to Process.pid: the test worker itself, mid-suite, with no Minitest
  # summary. The run is stopped here and the test that leaked it is named.
  #
  # RunBudget.watching holds every beating watchdog, also a run a test dropped
  # by setting @current to nil or replaced while finish_run was stubbed.
  #
  # A run's default killer is TERM to Process.pid, which in a suite is the
  # worker. The disk floor (ResourceBudget disk_free_gb crit, 2 GB) trips on
  # this Mac's 5 GB of free disk while three workers write tmpdirs, and a test
  # budget built without a killer then ended its worker silently. In tests the
  # default is a raise that names the reason (TestRunBudgetKiller, below).
  def release_leaked_run_budget
    return unless defined?(Master::Fix::RunBudget)

    runs = Master::Fix::RunBudget.watching
    runs |= [Master::Fix::RunBudget.current].compact
    unless runs.empty?
      STDERR.puts "test0: #{self.class}##{name} left #{runs.size} RunBudget run(s) open; stopped their watchdogs"
      runs.each(&:stop!)
    end
    Master::Fix::RunBudget.instance_variable_set(:@current, nil)
    Master::Fix::RunBudget.instance_variable_set(:@run_owner, nil)
    Master::Fix::RunBudget.instance_variable_set(:@starting, false)
    Thread.current[:master_fix_shared_depth] = 0
    Thread.current[:master_fix_shared_run] = nil
    Master::Review::PassClock.cap_calls!(nil) if defined?(Master::Review::PassClock)
  end

  # A timeout that cannot land (an ensure joining worker threads) let TestRatchets run thirty
  # minutes past its five, in silence. Past its limit, the test says where it is stuck. It writes to
  # STDERR, the process's own: a test that captures $stderr and does not restore it would take the
  # watchdog's words with it.
  def overrun_watchdog(test_thread)
    Thread.new do
      sleep test_timeout + 30
      STDERR.puts "test0: #{self.class}##{name} still running #{test_timeout + 30}s in, past its #{test_timeout}s"
      test_thread.backtrace.to_a.first(12).each { |line| STDERR.puts "test0:   #{line}" }
    end
  end

  # Minitest 5.27 requires run to return a Result; handing back the test itself raised
  # "must return a Result" and ended the run at the first timed-out test.
  def failed_with(error)
    failures << Minitest::UnexpectedError.new(error)
    Minitest::Result.from(self)
  end

  # The canonical registry fills only when something loads law/. A test that
  # reads it must load it itself: under some seeds no earlier test had, and
  # ::Law raised NameError.
  def law_definitions
    require_relative "../lib/review/scan/law_tree"
    Master::Review::Scan::LawTree.load!
  end

  # Run one Law the way the scanner runs it: its detector class bound to it, or
  # the adapter over its `detect` or `check`. Every Law is one ::Law.define, so
  # there is one way to reach it.
  def law_findings(id, code, path:)
    law_definitions
    law = Master::Review::Scan::LawTree.find(id) or raise KeyError, "no Law #{id}"
    law.check(code, path:)
  end

  def rule(id, path: nil)
    law_definitions
    Master::Review::Scan::LawTree.find(id) || flunk("missing law #{id}")
  end

  def assert_finding(law, code, path, message)
    findings = law.check(code, path:)

    refute_empty findings
    assert findings.any? { |finding| finding[:message].include?(message) },
      "expected #{law.id} finding containing #{message.inspect}, got #{findings.inspect}"
  end
end

# Sets environment variables for the block and restores them after; a nil value unsets one.
# Takes a hash, keywords, or one key and value: eighteen test files each kept their own copy.
module TestEnv
  NO_VALUE = Object.new.freeze

  def with_env(pairs = {}, value = NO_VALUE, **keywords)
    pairs = { pairs => value } unless value.equal?(NO_VALUE)
    pairs = pairs.merge(keywords).transform_keys(&:to_s)
    saved = pairs.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    pairs.each { |key, setting| ENV[key] = setting }
    yield
  ensure
    saved&.each { |key, setting| ENV[key] = setting }
  end
end
Minitest::Test.include(TestEnv)

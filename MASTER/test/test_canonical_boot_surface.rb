# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "tmpdir"
require_relative "../lib/ground/library_verify"

class TestCanonicalBootSurface < Minitest::Test
  def test_builder_has_one_build_entrypoint
    assert_respond_to Master::Builder, :build
    refute_respond_to Master::Builder, :build_fast
  end

  def test_master_has_one_boot_entrypoint
    assert_respond_to Master, :boot
    refute_respond_to Master, :boot_fast
  end

  def test_budget_boot_preserves_dispatcher_autoload
    source = <<~RUBY
      require "master"
      require "fix/run_budget"
      abort "budget boot loaded the dispatcher" unless Master::Review.autoload?(:LLMDispatcher)

      dispatcher = Master::Review::LLMDispatcher
      abort "dispatcher did not load fully" unless dispatcher.private_method_defined?(:estimate_cost)
      abort "dispatcher uses a different clock" unless dispatcher::PassClock.equal?(Master::Review::PassClock)
    RUBY
    lib = File.join(Master::ROOT, "lib")
    out, status = Open3.capture2e(RbConfig.ruby, "-rbundler/setup", "-I", lib, "-e", source)

    assert_predicate status, :success?, out
  end
end

# Production Rails eager-loads every Zeitwerk loader at boot, MASTER's included,
# and the tests never did. Six files whose constant did not match their path
# reached main and would have crashed the master app on vm23 (2026-11-03).
class TestZeitwerkEagerLoad < Minitest::Test
  def test_every_autoloaded_file_defines_the_constant_its_path_names
    Master.eager_load!
    pass
  rescue Zeitwerk::NameError, NameError => e
    flunk "eager load failed, as production boot would: #{e.message}"
  end
end

class TestVersion < Minitest::Test
  def test_release_version_comes_from_the_root_version_file
    expected = File.read(File.expand_path("../../VERSION", __dir__), encoding: "UTF-8").strip
    assert_match(/\A\d+\.\d+\.\d+\z/, expected)
    assert_equal expected, Master::VERSION
  end

  def test_gemspec_uses_the_same_release_version
    spec = Gem::Specification.load(File.join(Master::ROOT, "master.gemspec"))
    assert_equal Master::VERSION, spec.version.to_s
  end

  def test_constitution_revision_remains_separate
    soul = Master.load_yaml(Master.data_path("soul.yml"))
    refute_equal Master::VERSION, soul.fetch("version")
  end
end

# A cache keyed on the lock misses when a version moves, not when a constraint is rewritten.
class TestLockedVersions < Minitest::Test
  LOCK = <<~LOCK
    GEM
      specs:
        ruby_llm (1.9.0)
          json (< 3)
        rubocop (1.81.0)
  LOCK

  def digest_of(text)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Gemfile.lock")
      File.write(path, text)
      Master::Ground::LibraryVerify.pinned_digest(path)
    end
  end

  def test_a_constraint_written_differently_keeps_the_digest
    assert_equal digest_of(LOCK), digest_of(LOCK.sub("json (< 3)", "json (< 4)"))
  end

  def test_a_moved_version_changes_the_digest
    refute_equal digest_of(LOCK), digest_of(LOCK.sub("rubocop (1.81.0)", "rubocop (1.82.0)"))
  end
end

# Two merges left dangling requires (core/capabilities) that no unit test saw.
# Landing and finishing a worktree now boot the runtime after the rebase and
# refuse to publish when it does not.
class TestWorktreeBootGuard < Minitest::Test
  SCRIPT = File.expand_path("../../OPENBSD/dev/agent_worktree.sh", __dir__)
  OPERATOR = File.expand_path("../bin/operator", __dir__)

  def git(dir, *args)
    # A bare scratch origin is refused when the caller's environment pins
    # safe.bareRepository to "explicit", which some harnesses do. The repository
    # here is one this test just created, so that guard protects nothing and
    # only makes the probe fail.
    out, status = Open3.capture2e({ "GIT_CONFIG_COUNT" => nil, "GIT_CONFIG_KEY_0" => nil,
                                    "GIT_CONFIG_VALUE_0" => nil, "GIT_CONFIG_KEY_1" => nil },
                                  "git", "-C", dir, *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  # A clone of a bare origin, on agent/x, with a MASTER whose smoke exits as told.
  def with_repo(smoke_exit)
    Dir.mktmpdir do |dir|
      origin = File.join(dir, "origin.git")
      work = File.join(dir, "work")
      git(dir, "init", "-q", "--bare", "--initial-branch=main", origin)
      git(dir, "clone", "-q", origin, work)
      write_boot_fixture(work, smoke_exit)

      git(work, "add", "-A")
      git(work, "commit", "-qm", "base")
      git(work, "push", "-q", "origin", "HEAD:main")
      git(work, "checkout", "-q", "-b", "agent/x")

      yield work, origin
    end
  end

  def write_boot_fixture(work, smoke_exit)
    git(work, "config", "user.email", "t@example.invalid")
    git(work, "config", "user.name", "T")
    FileUtils.mkdir_p(File.join(work, "MASTER", "bin"))
    FileUtils.mkdir_p(File.join(work, "MASTER", "tools"))

    ruby = File.join(work, "MASTER", "bin", "ruby")
    File.write(ruby, "#!/bin/sh\nexec #{RbConfig.ruby} \"$@\"\n")
    FileUtils.chmod(0o755, ruby)
    File.write(File.join(work, "MASTER", "tools", "boot_smoke.rb"), "exit #{smoke_exit}\n")
  end

  def finish(work)
    Open3.capture2e("sh", SCRIPT, "finish", chdir: work)
  end

  def test_finish_refuses_to_push_when_the_runtime_does_not_boot
    with_repo(1) do |work, origin|
      out, status = finish(work)

      refute status.success?, out
      assert_match(/does not boot/, out)
      assert_empty git(origin, "branch", "--list", "agent/x").strip
    end
  end

  def test_finish_pushes_the_branch_when_the_runtime_boots
    with_repo(0) do |work, origin|
      out, status = finish(work)

      assert status.success?, out
      refute_empty git(origin, "branch", "--list", "agent/x").strip
    end
  end

  # land is a Ruby script that cannot be loaded without running it; the order is
  # the contract, so the smoke must sit between the second measure and the push.
  def test_land_boots_the_runtime_after_the_rebase_and_before_the_push
    land = File.read(OPERATOR)[/^when "land"$.*?^when "visual"$/m]
    refute_nil land

    # The branch is named by a variable, not the literal "main": land pushes the
    # branch it is on, which is main in the shared checkout and the topic branch
    # when working on one. Matching HEAD:main asserted a target the source never
    # had, so this test could not pass.
    rebase = land.index('"rebase", "-q", "origin/main"')
    smoke = land.index("boot_smoke.rb")
    push = land.index('"push", "origin", "HEAD:#{current_branch}"')
    assert rebase && smoke && push && rebase < smoke && smoke < push
    assert_match(/does not boot after the rebase; nothing pushed/, land)
  end
end

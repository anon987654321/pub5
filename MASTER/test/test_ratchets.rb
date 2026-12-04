# frozen_string_literal: true

# Through the helper, which boots the bundle: bare minitest is the system 6.x, which has no mock.
require_relative "test_helper"
require "minitest/mock"
require "tmpdir"
require "fileutils"
require "yaml"
require_relative "../lib/operator/ratchets"

# Wish-list items 1 and 2, made executable.
#
# Ten instruments carried a ratchet and each had its own invocation, so the only
# way to know whether any was stale was to run all ten. On 2026-08-11 four were,
# and each was found by accident while doing something else.
#
# And "stale" had no owner. chrome_i18n_lint tested that its baselines had not been
# beaten-and-left; nothing else did, so two of that day's red tests were ceilings
# above the real number — slack the next change grows into without failing anything.
# This makes both directions the contract for every ratchet at once.
class TestRatchets < Minitest::Test
  # Every ratchet over the whole 2871-file corpus. That is a minute of real
  # measurement, not a hang, and the default 30s bound exists to catch hangs.
  def test_timeout = 300

  # Measured once per process. Each of the ten tests reading rows paid for its
  # own two-minute measurement, and the file alone ran past bin/check's 900s
  # step timeout, so check:ci reported `test` failed with no test named.
  #
  # With the finding cache on: test_helper turns it off so a test counting a law's calls sees the law
  # run, and this measurement then scanned all four trees cold for over half an hour. The cache
  # replays only laws that read nothing beyond the file, so the counts are the same.
  #
  # Once only, also when it fails. A measurement cut by the 300 s timeout left @rows unset, so each of
  # the next nine tests started it again and was cut again: 45 minutes in one class, past the
  # worker's 1800 s, and the suite ended with no Minitest summary. The first failure is kept and
  # every later reader fails at once, naming it.
  def self.rows
    raise "ratchet measurement already failed in this process: #{@failed}" if @failed

    @rows ||= with_scan_cache { Operator::Ratchets.all }
  # Timeout's ExitException is not a StandardError, and it is the failure that cascaded.
  rescue StandardError, Timeout::ExitException => e
    @failed ||= "#{e.class}: #{e.message}"
    raise
  end

  def self.with_scan_cache
    previous = ENV.values_at("MASTER_SCAN_CACHE", "MASTER_RATCHET_CACHE")
    ENV["MASTER_SCAN_CACHE"] = "1"
    # The measurement under test is the real one over the real tree; the receipt
    # cache keys on the trees' content, so serving it changes nothing the rows say.
    ENV["MASTER_RATCHET_CACHE"] = "1"
    yield
  ensure
    ENV["MASTER_SCAN_CACHE"], ENV["MASTER_RATCHET_CACHE"] = previous
  end

  def rows = self.class.rows

  def readable = rows.reject { |row| row.current.nil? || row.ceiling.nil? }

  QUIET = %i[spine_rows master_yaml_rows pub5_growth_rows entrypoint_rows command_rows
             name_rows file_length_rows coverage_rows css_budget_rows].freeze
  RAILS_ONLY = %i[rails_lint_rows css_constitution_rows].freeze

  def with_stubs(names, value, &block)
    return block.call if names.empty?

    Operator::Ratchets.stub(names.first, value) { with_stubs(names.drop(1), value, &block) }
  end

  # A MASTER-only check measures no RAILS ceiling: a MASTER proof spent fifteen minutes on them.
  def test_a_tree_scope_leaves_the_rails_rows_unmeasured
    rails_measured = ->(*) { flunk "a RAILS row was measured for a MASTER scope" }

    with_stubs(QUIET, []) do
      with_stubs(RAILS_ONLY, rails_measured) { assert_empty Operator::Ratchets.all(trees: ["MASTER"]) }
    end
  end

  def test_deep_measure_counts_names_once
    calls = 0
    names = -> { calls += 1; [] }
    with_stubs(QUIET - [:name_rows], []) do
      Operator::Ratchets.stub(:name_rows, names) do
        Operator::Ratchets.stub(:cached, []) do
          Operator::Ratchets.stub(:shell_row, nil) do
            Operator::Ratchets.all(deep: true, trees: ["MASTER"])
          end
        end
      end
    end
    assert_equal 1, calls
  end

  # law_trace is a deep row, so it is built here with the rake command unrun.
  def test_shell_measurements_require_a_complete_count_and_matching_exit
    ratchets = Operator::Ratchets
    status = Struct.new(:exitstatus)
    pattern = /^selfcheck: (?:(\d+) violation\(s\) across \d+ rule\(s\)|clean)$/
    cases = [
      ["selfcheck: clean", 0, 0],
      ["selfcheck: 4 violation(s) across 2 rule(s)", 1, 4],
      ["selfcheck: clean", 124, nil],
      ["selfcheck: failed - unavailable", 1, nil],
      ["selfcheck: 4 violation(s) across 2 rule(s)", 0, nil],
      ["selfcheck: clean\nselfcheck: 4 violation(s) across 2 rule(s)", 1, nil],
      ["selfcheck: clean", nil, nil]
    ]
    cases.each do |output, code, expected|
      child = ->(*, **opts) do
        assert_nil opts.fetch(:env).fetch("RATCHET")
        [output, status.new(code)]
      end
      Master::Io::Exec.stub(:capture2e, child) do
        row = ratchets.shell_row("selfcheck", "MASTER", "bundle exec rake selfcheck", pattern, nil)
        if expected.nil?
          assert_nil row.current
          assert row.blocking?(strict: false)
        else
          assert_equal expected, row.current
          assert_equal "observed", row.state
          refute row.blocking?(strict: true)
        end
      end
    end
  end

  def test_required_shell_measurement_rejects_missing_ceiling_and_child_failure
    ratchets = Operator::Ratchets
    status = Struct.new(:exitstatus)
    pattern = /^self-test: (\d+) violations$/
    [[0, 0, 0], [2, 1, 2], [2, 124, nil], [0, 1, nil]].each do |count, code, expected|
      Master::Io::Exec.stub(:capture2e, ["self-test: #{count} violations", status.new(code)]) do
        row = ratchets.shell_row("selftest", "MASTER", "bundle exec rake selftest", pattern, 0)
        expected.nil? ? assert_nil(row.current) : assert_equal(expected, row.current)
        assert_equal expected != 0, row.blocking?(strict: false)
      end
    end
    Master::Io::Exec.stub(:capture2e, ["self-test: 0 violations", status.new(0)]) do
      assert ratchets.shell_row("selftest", "MASTER", "bundle exec rake selftest", pattern, nil).blocking?(strict: false)
    end
  end

  def test_law_trace_reads_the_recorded_ceiling
    unrun = lambda do |name, _dir, _command, _pattern, ceiling|
      Operator::Ratchets::Row.new(name:, current: nil, ceiling:, direction: :down, source: "", note: nil)
    end

    deep = Operator::Ratchets.stub(:shell_row, unrun) do
      Operator::Ratchets.stub(:name_rows, []) { Operator::Ratchets.deep_rows(rails: false) }
    end
    row = deep.find { |candidate| candidate.name == "law_trace" }
    # law_map carries the recorded ceiling and lives beside the Law identities
    # in laws.yml; Master.law reads it from the same file.
    recorded = Master.law("law_map").fetch("law_trace_ceiling")

    assert_equal recorded, row.ceiling,
                 "law_trace must use law_map rather than a stale presentation-layer baseline"
  end

  def test_no_ratchet_is_over_its_ceiling
    over = readable.select(&:blocking?)

    assert_empty over.map { |row| "#{row.name} #{row.current}/#{row.ceiling}" },
                 "new debt against a recorded ceiling"
  end

  def test_missing_rails_lints_are_not_silently_omitted
    notes = with_rails(Dir.mktmpdir) { Operator::Ratchets.rails_lint_rows.map(&:note) }

    assert_equal Operator::Ratchets::RAILS_LINTS.size, notes.size, "every lint keeps its row"
    assert_equal ["unreadable: lint file missing"], notes.uniq
  end

  def test_a_lint_file_without_its_module_is_unreadable
    path = File.join(Operator::Ratchets::RAILS, Operator::Ratchets::RAILS_LINTS.fetch("asset_url"))
    finder = Operator::Ratchets.method(:lint_module)
    Operator::Ratchets.define_singleton_method(:lint_module) { |_path| nil }
    row = Operator::Ratchets.rows_for_lint("asset_url", path)

    assert_nil row.current
    assert_match(/\Aunreadable: .*Operator lint module missing/, row.note)
  ensure
    Operator::Ratchets.define_singleton_method(:lint_module, finder) if finder
  end

  def test_a_spine_reader_that_raises_leaves_one_unreadable_row
    ratchets = Operator::Ratchets
    { spine_rows: "spine", pub5_growth_rows: "growth", name_rows: "name_candidates",
      command_rows: "command_surface", entrypoint_rows: "entrypoints" }.each do |reader, name|
      real = YAML.method(:safe_load_file)
      YAML.define_singleton_method(:safe_load_file) { |*| raise Errno::ENOENT, "spine.yml" }
      row = ratchets.public_send(reader).fetch(0)

      assert_equal name, row.name, reader
      assert_nil row.current
      assert_nil row.ceiling
      assert_equal :down, row.direction
      assert_equal "MASTER/data/spine.yml", row.source
      assert_equal "unreadable: Errno::ENOENT", row.note
    ensure
      YAML.define_singleton_method(:safe_load_file, real)
    end
  end

  def test_css_budget_invokes_the_canonical_check_runner_from_repo_root
    invocations = []
    fake_capture = lambda do |*args, chdir:, **_opts|
      invocations << [args, chdir]
      ["", nil]
    end

    Master::Io::Exec.stub(:capture2e, fake_capture) do
      Operator::Ratchets.css_constitution_rows
    end

    assert_equal 2, invocations.size, "both CSS checks contribute to the shared budget"
    invocations.each do |args, working_dir|
      assert_equal RbConfig.ruby, args.fetch(0)
      assert_equal File.join(Operator::Ratchets::MASTER, "checks", "runner.rb"), args.fetch(1)
      assert_includes %w[css_constitution design_metrics], args.fetch(2)
      assert_equal Operator::Ratchets::ROOT, working_dir
    end
  end

  def test_missing_css_budget_is_not_silently_omitted
    fast, deep = with_master(Dir.mktmpdir) do
      [Operator::Ratchets.css_budget_rows, Operator::Ratchets.css_constitution_rows]
    end

    assert_equal [["css_budget", nil, nil, "unreadable: budget missing"]],
                 fast.map { |row| [row.name, row.current, row.ceiling, row.note] }
    assert_equal [["css_budget", "unreadable: no CSS ceilings available"]],
                 deep.map { |row| [row.name, row.note] }
  end

  def with_master(dir)
    original = Operator::Ratchets::MASTER
    Operator::Ratchets.send(:remove_const, :MASTER)
    Operator::Ratchets.const_set(:MASTER, dir)
    yield
  ensure
    Operator::Ratchets.send(:remove_const, :MASTER)
    Operator::Ratchets.const_set(:MASTER, original)
    FileUtils.remove_entry(dir) if dir != original && File.directory?(dir)
  end

  def with_rails(dir)
    original = Operator::Ratchets::RAILS
    Operator::Ratchets.send(:remove_const, :RAILS)
    Operator::Ratchets.const_set(:RAILS, dir)
    yield
  ensure
    Operator::Ratchets.send(:remove_const, :RAILS)
    Operator::Ratchets.const_set(:RAILS, original)
    FileUtils.remove_entry(dir) if dir != original && File.directory?(dir)
  end

  def test_no_ratchet_is_unreadable
    # Pointer rows (file_length, coverage_ratchet) and the fast css_budget rows
    # carry no number by design; their own tests or --deep measure them. A row
    # whose measurement failed says "unreadable:", as master_row and
    # unreadable_row write it.
    unreadable = rows.select { |row| row.note.to_s.start_with?("unreadable") }

    assert_empty unreadable.map { |row| "#{row.name}: #{row.note}" },
                 "an unreadable ratchet is evidence that measurement failed, not a pass"
  end

  def test_inconclusive_and_not_run_measurements_never_clear_a_ratchet
    %w[INCONCLUSIVE NOT_RUN].each do |outcome|
      row = Operator::Ratchets::Row.new(
        name: "fixture",
        current: nil,
        ceiling: 8,
        direction: :down,
        source: "fixture",
        note: "#{outcome}: measurement unavailable",
      )

      refute row.readable?, outcome
      refute row.ok?, outcome
      assert_equal "unreadable", row.state, outcome
    end
  end

  def test_command_and_name_ratchets_are_in_the_register
    names = rows.map(&:name)

    assert_includes names, "command_surface"
    assert_includes names, "name_candidates"
  end

  def test_silent_law_audit_is_observational
    names = rows.map(&:name)

    refute_includes names, "law_audit.silent",
                    "silence needs review, not a monotonic ceiling"
    assert_equal ["law_audit.saturated"],
                 Operator::Ratchets.law_saturation_and_silent_rows.map(&:name)
  end

  # The half that had one owner and now has all of them.
  #
  # Skipped when the measured trees are dirty, and that is not a loophole. This
  # assertion's advice is "lower the recorded number", which writes a permanent
  # value from a transient measurement — and this repo's working tree is shared
  # by several sessions at once, routinely carrying 30-80 uncommitted files.
  #
  # Measured 2026-08-15: MASTER/lib came to 39,251 code lines in the shared tree
  # and 39,379 on a clean checkout of the same commit, because another session
  # was midway through deleting about 128 lines. The ceiling is 39,258. So the
  # shared tree said "slack, lower it to 39,251" while the committed truth was
  # 121 lines OVER. Following the advice would have recorded a number nobody's
  # checkout agrees with and hidden real growth behind it.
  #
  # Over-ceiling stays a hard failure in either state: over-reporting something
  # to fix is safe, and recording a wrong number is not.
  def test_no_ratchet_is_slack
    if (dirty = uncommitted_measured_paths).any?
      skip "measured trees are dirty (#{dirty.size} file(s), e.g. #{dirty.first}) - " \
           "slack advice writes a permanent number from a transient measurement; " \
           "re-run in a clean checkout"
    end

    slack = readable.select(&:slack?)

    messages = slack.map { |row| "#{row.name} #{row.current}/#{row.ceiling} - lower it in #{row.source}" }
    warn "ratchet advisory: favorable movement:\n#{messages.join("\n")}" if messages.any?
    assert_empty messages if ENV["MASTER_STRICT_RATCHETS"] == "1"
    assert slack.reject { |row| row.direction == :fixed || row.direction == :up }.none?(&:blocking?)
  end

  # Shelling out is fine here and deliberately not in tools/ratchets.rb, whose
  # header promises that fast mode only reads files.
  def uncommitted_measured_paths
    root = Operator::Ratchets::ROOT
    out = `cd #{root.inspect} && git status --porcelain -- MASTER/lib MASTER/data RAILS 2>/dev/null`
    out.to_s.lines.map { |line| line[3..].to_s.strip }.reject(&:empty?)
  rescue StandardError # scan: intentional — unparseable status becomes unreadable rows, which the assertion reports
    []
  end

  # A tool that reports nothing is not a passing tool. This is the guard against
  # the whole file quietly going blind — the failure mode it exists to catch in
  # everything else.
  def test_it_reads_something
    assert_operator readable.size, :>=, 8,
                    "measure reads fewer ratchets than the tree has; a lint was renamed or moved " \
                    "and RAILS_LINTS did not follow"
  end

  # The growth population is git's, not the working tree's. This checkout is
  # shared, and a walk of the disk charged one session for another's uncommitted
  # files: an untracked stems render raised growth.studio against a session that
  # had never opened STUDIO. Both directions, because a census that counted
  # nothing would pass the first assertion on its own.
  def test_growth_counts_tracked_files_and_not_the_working_tree
    intruder = File.join(Operator::Ratchets::ROOT, "MASTER", "test", "untracked_growth_probe.rb")
    before = Operator::Ratchets.tree_source_files("MASTER").size
    File.write(intruder, "# frozen_string_literal: true\n")
    forget_tracked_files

    assert_equal before, Operator::Ratchets.tree_source_files("MASTER").size,
                 "an untracked file is somebody's work in progress, not this tree's growth"
    assert_includes Operator::Ratchets.tracked_source_files, "MASTER/lib/operator/ratchets.rb",
                    "a tracked source file must still be counted"
  ensure
    File.delete(intruder) if intruder && File.exist?(intruder)
    forget_tracked_files
  end

  # A growth row that counted tests taxed coverage at the rate it taxed sprawl.
  def test_growth_counts_source_and_not_tests
    master = Operator::Ratchets.pub5_growth_rows.find { |row| row.name == "growth.master" }

    assert_includes master.members, "MASTER/lib/operator/ratchets.rb", "a source file must still be counted" # source-assertion: ok — a census result, not a source file
    refute_includes master.members, "MASTER/test/test_ratchets.rb", "a test is coverage, not sprawl"
    refute_includes master.members, "MASTER/web/test/test_helper.rb", "a nested test directory is still tests"
  end

  def forget_tracked_files =Operator::Ratchets.instance_variable_set(:@tracked_source_files, nil)

  # The whole value of --why is that the list and the number are the same
  # measurement. A row whose members do not add up to its own count is worse than
  # a row with no members: it reads as attribution and attributes wrongly.
  def test_members_agree_with_the_count_they_stand_behind
    disagreeing = rows.select { |row| row.members && row.members.size != row.current }
    assert_empty disagreeing.map { |row| "#{row.name}: #{row.members.size} members vs #{row.current}" }
  end

  # An integer nobody can decompose is the state this flag exists to end, so most
  # of the register has to be able to answer. Not all of it: file_length and
  # coverage_ratchet are pointers to a test that owns the number.
  def test_most_rows_can_name_their_members
    answerable = rows.count(&:members)
    assert_operator answerable, :>=, (rows.size * 0.7).floor,
                    "only #{answerable} of #{rows.size} rows can say what their number is made of"
  end

  def test_why_names_the_members_and_falls_back_to_an_index
    named = rows.find { |row| row.members&.any? }
    refute_nil named, "no row carries members, so --why has nothing to prove"
    assert_includes Operator::Ratchets.why(rows, named.name), named.members.first.to_s
    assert_includes Operator::Ratchets.why(rows, "no-such-row"), "rows can name their members"
  end

  # --since asks git, not a second census, so it has to work from a worktree and
  # on a tree whose ceilings have not moved.
  def test_since_reads_recorded_ceilings_out_of_git
    report = Operator::Ratchets.since("HEAD", rows)

    assert_includes report, "measure --since HEAD"
    refute_includes report, "unparseable"
  end

  def test_numeric_leaves_keys_by_path
    leaves = Operator::Ratchets.numeric_leaves({ "a" => { "b" => 3 }, "c" => "not a number", "d" => 4 })

    assert_equal({ "a.b" => 3, "d" => 4 }, leaves)
  end

  # Each row must say where its number lives, or a failure is unactionable.
  def test_every_row_names_its_source
    assert_empty rows.reject { |row| row.source.to_s.match?(/\w/) }.map(&:name)
  end

  def test_render_names_the_owner_for_an_off_row
    rows = [
      Operator::Ratchets::Row.new(name: "growth.master", current: 11, ceiling: 10,
                                  direction: :down, source: "MASTER/data/spine.yml"),
      Operator::Ratchets::Row.new(name: "spine.core_files", current: 5, ceiling: 5,
                                  direction: :fixed, source: "MASTER/data/spine.yml"),
    ]

    output = Operator::Ratchets.render(rows)

    assert_includes output, "ratchet0: growth.master; current=11; ceiling=10; state=OVER +1; direction=down; blocking=false; source=MASTER/data/spine.yml"
    refute_includes output, "ratchet0: spine.core_files; current=5; ceiling=5; state=at; source=MASTER/data/spine.yml"
  end
  # The two spine numbers are not the same kind of thing and must not be reported
  # as if they were: one is a budget, one is an invariant (data/spine.yml's header).
  def test_the_spine_invariant_is_marked_as_one
    core = rows.find { |row| row.name == "spine.core_files" }

    refute_nil core
    assert_equal :fixed, core.direction
  end

  def test_the_recursive_spine_invariant_is_marked_as_one
    core = rows.find { |row| row.name == "spine.core_recursive_files" }

    refute_nil core
    assert_equal :fixed, core.direction
  end
  def test_shape_metrics_and_favorable_movement_do_not_veto_repair
    row = ->(name, current, ceiling, direction = :down, note = nil) do
      Operator::Ratchets::Row.new(name:, current:, ceiling:, direction:, note:)
    end
    rows = [row.call("growth.master", 12, 10), row.call("law_reach", 0, 1)]
    assert Operator::Ratchets.ok?(rows, strict: false)
    refute Operator::Ratchets.ok?(rows, strict: true)
    refute Operator::Ratchets.ok?([row.call("law_reach", 2, 1)], strict: false)
    refute Operator::Ratchets.ok?([row.call("coverage", 2, 3, :up)], strict: false)
    assert Operator::Ratchets.ok?([row.call("coverage", 4, 3, :up)], strict: false)
    refute Operator::Ratchets.ok?([row.call("law_reach", nil, 1, :down, "unreadable: missing")], strict: false)
    refute Operator::Ratchets.ok?([row.call("growth.master", nil, 1, :down, "unreadable: missing")], strict: false)
    assert_includes Operator::Ratchets.render(rows, strict: false), "0 blocking, 2 advisory deviations"
  end

  def test_hygiene_rows_measure_each_instrument_without_rebuilding_report
    require_relative "../tools/audit/law_hygiene"
    tool = Operator::LawHygiene
    expected = tool.report
    tool.stub(:report, -> { flunk "rebuilt the complete hygiene report" }) do
      rows = Operator::Ratchets.law_hygiene_rows_a + Operator::Ratchets.law_hygiene_rows_b
      assert_equal expected.transform_keys { |key| "law_hygiene.#{key}" }.transform_values(&:size),
                   rows.to_h { |row| [row.name, row.current] }
      assert_equal expected.transform_keys { |key| "law_hygiene.#{key}" }.transform_values { |value| value.map(&:to_s) },
                   rows.to_h { |row| [row.name, row.members] }
    end
  end

  def test_missing_master_measurement_source_is_not_omitted
    row = Operator::Ratchets.master_row("dup_census", "data/nonexistent-measurement.yml", "test") do
      flunk "missing source must not be measured"
    end
    assert_match(/unreadable: measurement source missing/, row.note)
    refute Operator::Ratchets.ok?([row], strict: false)
  end

  def test_register_covers_standalone_structural_measurements
    require_relative "../lib/operator/sprawl_census"
    require_relative "../tools/audit/dup_census"
    census = Operator::SprawlCensus
    dup = Operator::DupCensus
    ratchets = Operator::Ratchets
    expected = census.counts
    rows = ratchets.sprawl_rows
    assert_equal expected, rows.to_h { |row| [row.name.delete_prefix("sprawl."), row.current] }
    assert_equal census.ceilings.slice(*expected.keys), rows.to_h { |row| [row.name.delete_prefix("sprawl."), row.ceiling] }
    rows.each { |row| assert_equal row.current, row.members.size }
    duplicates = dup.sets
    duplicate_row = ratchets.reach_rows.find { |row| row.name == "dup_census" }
    assert_equal duplicates.size, duplicate_row.current
    assert_equal dup.ceiling, duplicate_row.ceiling
    assert_equal dup.members(duplicates), duplicate_row.members
    assert_equal [], rows.select { |row| row.blocking?(strict: false) }
  end

  def test_register_structural_proof_blocks_missing_anchors_and_duplicate_census_failure
    require_relative "../lib/operator/sprawl_census"
    require_relative "../tools/audit/dup_census"
    ratchets = Operator::Ratchets
    Operator::SprawlCensus.stub(:base_tree_findings, ["MASTER/bin/operator"]) do
      rows = ratchets.sprawl_rows
      assert_match(/missing base tree anchors/, rows.first.note)
      refute ratchets.ok?(rows)
    end
    Operator::DupCensus.stub(:sets, -> { raise "collapsed duplicate census" }) do
      row = ratchets.reach_rows.find { |r| r.name == "dup_census" }
      assert_match(/collapsed duplicate census/, row.note)
      assert row.blocking?(strict: false)
    end
  end

  def test_failed_executable_listing_is_not_a_clean_structural_measurement
    require_relative "../lib/operator/sprawl_census"
    census = Operator::SprawlCensus
    previous = census.instance_variable_get(:@git_executables)
    census.instance_variable_set(:@git_executables, nil)
    original = IO.method(:popen)
    IO.stub(:popen, ->(*) { original.call([RbConfig.ruby, "-e", "exit 1"], &:read) }) do
      error = assert_raises(RuntimeError) { census.git_executables }
      assert_match(/git executable listing failed/, error.message)
    end
  ensure
    census.instance_variable_set(:@git_executables, previous)
  end

  def test_spine_counts_and_members_share_one_observation
    ratchets = Operator::Ratchets
    calls = Hash.new(0)
    ratchets.stub(:lib_code_lines, 1) do
      ratchets.stub(:core_files, -> { calls[:direct] += 1; ["MASTER/lib/core.rb"] }) do
        ratchets.stub(:core_recursive_files, -> { calls[:recursive] += 1; ["MASTER/lib/core/example.rb"] }) do
          rows = ratchets.spine_rows
          assert_equal({ direct: 1, recursive: 1 }, calls)
          assert_equal [1, 1], rows.drop(1).map(&:current)
          assert_equal [1, 1], rows.drop(1).map { |row| row.members.size }
        end
      end
    end
  end

  def test_sprawl_reader_fails_closed_when_the_corpus_collapses
    require_relative "../lib/operator/sprawl_census"
    census = Operator::SprawlCensus
    census.stub(:check_corpus!, -> { raise "collapsed" }) do
      rows = Operator::Ratchets.sprawl_rows
      assert_equal ["sprawl"], rows.map(&:name)
      assert_match(/unreadable:.*collapsed/, rows.first.note)
      refute Operator::Ratchets.ok?(rows, strict: false)
    end
  end

  def test_a_missing_ceiling_is_unreadable
    row = Operator::Ratchets::Row.new(
      name: "test",
      current: 7,
      ceiling: nil,
      direction: :down,
      source: "test",
    )

    assert_equal "unreadable", row.state
    refute row.ok?
  end

  def test_a_missing_current_is_unreadable
    row = Operator::Ratchets::Row.new(
      name: "test",
      current: nil,
      ceiling: 7,
      direction: :down,
      source: "test",
    )

    assert_equal "unreadable", row.state
    refute row.ok?
  end

end

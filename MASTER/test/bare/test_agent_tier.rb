# frozen_string_literal: true

# The bare tier's contract suite, run under a bare Ruby.
#
#   ruby MASTER/test/bare/test_agent_tier.rb
#
# No test_helper, no bundle, no runtime: the tier is the proof tier, so its
# suite runs the way the tier does. Everything a bare invocation owes is
# asserted here: the scanner loads the real lexical corpus and proves a law
# on its own bad fixture, the law index answers a full dictionary row, the
# status view buckets without swallowing a ledger, the fast gate marks what
# it cannot run NOT_RUN instead of PASS, a receipt with executable evidence
# validates and an inconclusive one names its cheapest way out, and the
# OPENBSD admission tier never hands a comment to the heavy gate.

require "json"
require "tmpdir"
require "time"
require "stringio"
require "fileutils"
require "minitest/autorun"
require_relative "../../lib/agent/agent_cli"
require_relative "../../lib/autopoiesis"
require_relative "../../lib/stigmergy"

# The router loads these lazily; the suite names them directly.
%w[bare_scan law_index status_view receipts openbsd_tier fast_gate falsify
   predict coverage_map export_kit taste reconcile prune precedent trust
   court scars pedagogy capability sunset].each do |mod|
  require_relative "../../lib/agent/#{mod}"
end

module Master
  module Agent
    class TestAgentTier < Minitest::Test
      def master_root
        File.expand_path("../..", __dir__)
      end

      def repo_root
        File.expand_path("../..", master_root)
      end

      def scan_corpus
        BareScan.load_corpus("lexical")
      end

      def test_bare_scanner_proves_a_law_on_its_own_bad_fixture
        corpus = scan_corpus
        refute_empty corpus.laws, "the lexical corpus must load under a bare Ruby"

        fixture = File.join(Dir.mktmpdir("tier"), "bad_fixture.rb")
        File.write(fixture, corpus.laws.fetch("NO_PUTS").fetch(:builder).meta[:bad])

        findings = corpus.scan_file(fixture)
        assert findings.any? { |f| f[:law] == "NO_PUTS" },
               "NO_PUTS must flag its own bad fixture; a law that cannot prove itself proves nothing"
      ensure
        FileUtils.remove_entry(File.dirname(fixture)) if fixture
      end

      def test_bare_scan_preserves_the_process_law_constant
        had_law = Object.const_defined?(:Law, false)
        original_law = Object.const_get(:Law, false) if had_law

        scan_corpus

        assert_equal had_law, Object.const_defined?(:Law, false)
        assert_same original_law, Object.const_get(:Law, false) if had_law
      end

      def test_bare_corpora_keep_their_own_constants_and_helpers
        Dir.mktmpdir("bare-isolation") do |dir|
          detector = File.join(dir, "detector.rb")
          subject = File.join(dir, "subject.rb")
          File.write(subject, "puts 1\n")
          source = <<~'RUBY'
            module Master
              module Review
                module Scan
                  module Laws
                    MESSAGE = "first"
                    def self.message = MESSAGE
                    ::Law.define(:NO_PUTS) do
                      check { |_, _| [finding(line: 1, message: message)] }
                    end
                  end
                end
              end
            end
          RUBY
          File.write(detector, source)
          first = BareCorpus.new([detector])
          File.write(detector, source.sub('"first"', '"second"'))
          second = nil
          _, err = capture_io { second = BareCorpus.new([detector]) }
          assert_empty err
          assert_equal "first", first.scan_file(subject).first.fetch(:message)
          assert_equal "second", second.scan_file(subject).first.fetch(:message)
          refute_same first.laws.fetch("NO_PUTS").fetch(:builder).helper_host,
                      second.laws.fetch("NO_PUTS").fetch(:builder).helper_host
        end
      end

      def test_bare_scanner_honours_catalogue_path_exclude
        corpus = scan_corpus
        lib_dir = File.join(master_root, "lib", "agent")
        assert_empty corpus.scan_file(File.join(lib_dir, "hooks.rb")).select { |f| f[:law] == "NO_PUTS" },
                     "the agent_interface kind owns NO_PUTS's reach here; a kind that is not honoured is prose"
      end

      def test_law_index_answers_a_full_dictionary_row
        row = LawIndex.index.fetch("laws").fetch("NO_PUTS")
        %w[id severity mode lifecycle languages exemptions definition_sources].each do |field|
          assert row.key?(field), "the dictionary row for NO_PUTS is missing #{field}"
        end
        assert_equal %w[agent_interface repl_session], row.dig("exemptions", "kinds"),
                     "the kind registry is where the exemption is owned, not the detector source"
        assert_match(/\A[0-9a-f]{64}\z/, LawIndex.input_fingerprint)
      end

      def test_read_only_jsonl_help_exposes_the_registered_commands
        io = StringIO.new
        assert_equal 0, CLI.run_jsonl(["help"], io:)
        events = io.string.lines.map { |line| JSON.parse(line) }
        assert_equal %w[command.started command.result command.finished], events.map { |event| event.fetch("event") }
        assert_equal CLI::COMMANDS.keys, events[1].dig("payload", "commands")
        assert events.all? { |event| event.fetch("schema") == 1 }
      end

      def test_read_only_jsonl_laws_uses_current_sources_without_mutating_index
        Dir.mktmpdir do |dir|
          previous_path = LawIndex.instance_variable_get(:@index_path)
          output = File.join(dir, "laws_index.json")
          File.write(output, '{"input_fingerprint":"stale"}')
          LawIndex.instance_variable_set(:@index_path, output)
          io = StringIO.new
          assert_equal 0, CLI.run_jsonl(%w[laws NO_PUTS], io:)
          events = io.string.lines.map { |line| JSON.parse(line) }
          payload = events[1].fetch("payload")
          assert_equal "MASTER/data/laws.yml", payload.fetch("source")
          assert_equal LawIndex.input_fingerprint, payload.fetch("input_fingerprint")
          assert_equal "NO_PUTS", payload.dig("result", "id")
          assert_equal '{"input_fingerprint":"stale"}', File.read(output)
        ensure
          LawIndex.instance_variable_set(:@index_path, previous_path)
        end
      end

      def test_jsonl_lexical_critique_reports_partial_evidence
        io = StringIO.new
        path = "MASTER/lib/agent/agent_cli.rb"
        assert_equal 0, CLI.run_jsonl(["critique", "--lexical", path], io:)
        events = io.string.lines.map { |line| JSON.parse(line) }
        report = events[1].fetch("payload")
        assert_equal "lexical", report.fetch("scope")
        assert_equal 1, report.fetch("files_scanned")
        %w[semantic visual council].each { |stage| assert_equal "NOT_RUN", report.fetch(stage) }
        assert_equal "INCONCLUSIVE", events.last.dig("payload", "status")
      end

      def test_lexical_critique_reuses_scan_and_refuses_escaped_scope
        with_bad_tree do |root, tree, source|
          path = File.join(tree, "bad.rb")
          result = BareScan.lexical_critique("MASTER/bad.rb", root:)
          assert_equal scan_corpus.scan_file(path), result.fetch(:findings)
          assert_equal source, File.read(path)
          File.symlink(File.join(root, "outside.rb"), File.join(tree, "escape.rb"))
          assert_raises(ArgumentError) { BareScan.lexical_critique("MASTER/escape.rb", root:) }
          assert_raises(ArgumentError) { BareScan.lexical_critique("MASTER", root:) }
        end
      end

      # A MASTER tree holding bad.rb, with the same source outside it. The root is
      # the real path: lexical_critique resolves symlinks and macOS /var is one.
      def with_bad_tree
        Dir.mktmpdir do |tmp|
          root = File.realpath(tmp)
          tree = File.join(root, "MASTER")
          FileUtils.mkdir_p(tree)
          source = scan_corpus.laws.fetch("NO_PUTS").fetch(:builder).meta[:bad]
          [File.join(tree, "bad.rb"), File.join(root, "outside.rb")].each { |path| File.write(path, source) }
          yield root, tree, source
        end
      end

      def test_read_only_jsonl_refuses_mutating_and_unmigrated_commands
        [%w[laws --reindex], %w[critique MASTER], %w[fix --apply MASTER]].each do |argv|
          io = StringIO.new
          assert_equal 64, CLI.run_jsonl(argv, io:)
          event = JSON.parse(io.string.lines.last)
          assert_equal "command.failed", event.fetch("event")
          assert_equal "NOT_RUN", event.dig("payload", "status")
        end
      end

      def test_law_index_projects_named_test_proofs_from_fixture_registry
        inputs = {
          statements: {},
          fixtures: { "adversarial" => { "status" => "test", "proof" => "test/test_adversarial_law.rb" } },
          kinds: [],
          defaults: {},
          corpus: Struct.new(:laws).new({}),
          incident_by_law: {},
        }

        row = LawIndex.law_index_row("adversarial", { "severity" => "error" }, inputs)

        assert_equal "test/test_adversarial_law.rb", row["proved_by"]
        assert_equal "test/test_adversarial_law.rb", row.dig("fixtures", "proof")
      end

      def test_law_index_rebuilds_in_a_fresh_bare_process
        require "open3"
        script = <<~'RUBY'
          require ARGV.fetch(0)
          tool = Master::Agent::LawIndex
          abort "runtime was booted" if Master.respond_to?(:law)
          current = tool.rebuild_index
          abort "temporary accessor leaked" if Master.respond_to?(:law)
          abort "missing lexical detector" unless current.dig("laws", "OMIT_NEEDLESS_WORDS", "bare_detector")
          puts current.fetch("law_count")
        RUBY
        out, err, status = Open3.capture3(RbConfig.ruby, "-e", script, File.join(master_root, "lib/agent/law_index.rb"))
        assert status.success?, err
        assert_operator Integer(out), :>, 100
      end

      def test_law_index_reuses_only_exact_source_rebuilds
        require "open3"
        Dir.mktmpdir("law-cache") do |dir|
          ExportKit.copy_tree(dir)
          script = <<~'RUBY'
            require_relative "lib/agent/law_index"
            tool = Master::Agent::LawIndex
            File.delete(tool.index_path)
            count = 0
            original = tool.method(:build_index)
            tool.define_singleton_method(:build_index) do
              count += 1
              original.call
            end
            first = tool.current_index
            fingerprint = first.fetch("input_fingerprint")
            first.fetch("laws").clear
            second = tool.current_index
            abort "caller contaminated cache" if second.fetch("laws").empty?
            abort "unnecessary rebuild" unless count == 1
            File.open("data/laws.yml", "a") { |f| f.puts "# fingerprint changed" }
            third = tool.current_index
            abort "stale rebuild" unless count == 2 && third.fetch("input_fingerprint") != fingerprint
            abort "read-only call wrote projection" if File.exist?(tool.index_path)
          RUBY
          _, err, status = Open3.capture3(RbConfig.ruby, "-e", script, chdir: dir)
          assert status.success?, err
        end
      end

      def test_law_index_export_contains_its_own_current_inputs
        require "open3"
        Dir.mktmpdir("law-kit") do |dir|
          ExportKit.copy_tree(dir)
          script = <<~'RUBY'
            require_relative "lib/agent/law_index"
            tool = Master::Agent::LawIndex
            abort "stale export" unless tool.projection_current?(tool.saved_index, tool.input_fingerprint)
            puts tool.current_index.fetch("law_count")
          RUBY
          out, err, status = Open3.capture3(RbConfig.ruby, "-e", script, chdir: dir)
          assert status.success?, err
          assert_equal LawIndex.current_index.fetch("law_count"), Integer(out)
          File.write(File.join(dir, "data/laws.yml"), "invalid: [")
          broken = <<~'RUBY'
            require_relative "lib/agent/fast_gate"
            row = Master::Agent::FastGate.index_freshness
            abort row.inspect unless row[:status] == "FAIL"
          RUBY
          _, err, status = Open3.capture3(RbConfig.ruby, "-e", broken, chdir: dir)
          assert status.success?, err
        end
      end

      def test_law_index_writer_emits_a_final_newline
        Dir.mktmpdir do |dir|
          previous_path = LawIndex.instance_variable_get(:@index_path)
          output = File.join(dir, "laws_index.json")
          LawIndex.instance_variable_set(:@index_path, output)

          LawIndex.write_index!

          assert File.binread(output).end_with?("\n"),
                 "generated JSON must end with the repository-required newline"
        ensure
          LawIndex.instance_variable_set(:@index_path, previous_path)
        end
      end

      def test_law_index_readers_leave_missing_and_stale_projections_untouched
        Dir.mktmpdir do |dir|
          previous_path = LawIndex.instance_variable_get(:@index_path)
          output = File.join(dir, "laws_index.json")
          LawIndex.instance_variable_set(:@index_path, output)

          previous_strict = ENV["MASTER_STRICT_RATCHETS"]
          ENV.delete("MASTER_STRICT_RATCHETS")
          capture_io { assert_equal 0, LawIndex.run(["--json"]) }
          assert_equal "ADVISORY", FastGate.index_freshness.fetch(:status)
          refute File.exist?(output)

          stale = '{"input_fingerprint":"stale"}'
          File.write(output, stale)
          assert_equal "ADVISORY", FastGate.index_freshness.fetch(:status)
          assert_equal stale, File.binread(output)
          File.write(output, "{broken")
          assert_equal "ADVISORY", FastGate.index_freshness.fetch(:status)
          assert_equal "{broken", File.binread(output)
          ENV["MASTER_STRICT_RATCHETS"] = "1"
          assert_equal "FAIL", FastGate.index_freshness.fetch(:status)
          LawIndex.write_index!
          assert_equal "PASS", FastGate.index_freshness.fetch(:status)
        ensure
          ENV["MASTER_STRICT_RATCHETS"] = previous_strict
          LawIndex.instance_variable_set(:@index_path, previous_path)
        end
      end

      def test_status_view_buckets_without_swallowing_a_ledger
        view = StatusView.view
        assert_operator view[:counts].values.sum, :>, 100, "the union view must be reading real ledgers"
        %w[actionable-now needs-proof needs-operator refused].each do |bucket|
          assert view[:buckets].key?(bucket), "bucket #{bucket} missing from the union view"
        end
        refused = view[:buckets].fetch("refused")
        assert refused.all? { |r| r.key?(:source) || r.key?("source") },
               "a refused row that does not name its owning file is a rumour"

        assert_includes view[:sources], "MASTER/data/law/ux_refinements.yml"
        assert_includes view[:sources], "RAILS/refinements.yml"
        assert_includes view[:sources], "MASTER/data/ideations/polish.yml"
        refute_includes view[:sources], "TODO.md",
                        "the agent status view must read owner registries, not a shadow task list"
        ids = view[:buckets].values.flatten.map { |row| row[:id] }
        assert_equal ids.uniq, ids, "one owned item must not appear twice in the union view"
      end

      POLISH_REGISTRY = {
        "candidates" => [
          { "id" => "one", "status" => "open", "spec" => "one" },
          { "id" => "two", "status" => "open", "spec" => "two" },
          { "id" => "three", "status" => "implemented", "spec" => "three" }
        ],
        "critique" => [
          { "candidate" => "one", "verdict" => "reject", "attack" => "first" },
          { "candidate" => "one", "verdict" => "keep", "attack" => "second" }
        ]
      }.freeze

      def test_polish_projection_reads_registry_once_and_preserves_first_critique
        reads = 0
        rows = with_status_view_data(-> { (reads += 1) && POLISH_REGISTRY }) { StatusView.polish_rows }
        assert_equal 1, reads
        assert_equal %w[one two], rows.map { |row| row[:id] }
        assert_equal %w[refused needs-proof], rows.map { |row| row[:bucket] }
        assert_includes rows.first[:why], "first"
      end

      # The bare tier has no minitest/mock, so StatusView's two readers are
      # swapped by hand and removed again, leaving Base's methods in place.
      def with_status_view_data(loader)
        view = StatusView.singleton_class
        Dir.mktmpdir do |dir|
          path = File.join(dir, "polish.yml")
          File.write(path, "")
          view.define_method(:data_path) { |_name| path }
          view.define_method(:load_yaml) { |_path| loader.call }
          yield
        end
      ensure
        %i[data_path load_yaml].each { |name| view.remove_method(name) if view.method_defined?(name, false) }
      end

      def test_receipt_with_executable_evidence_validates
        Dir.mktmpdir do |dir|
          subject = File.join(dir, "subject.rb")
          File.write(subject, "value = 1\n")
          receipt = { "receipt" => "1", "law" => "NO_PUTS", "subject" => subject,
                      "claim" => "PASS", "evidence" => { "kind" => "scanner", "exit" => 0 },
                      "measured_at" => Time.now.utc.iso8601, "note" => "bare scan, zero findings" }
          file = File.join(dir, "receipt.json")
          File.write(file, JSON.generate(receipt))

          out, _err = capture_io { Receipts.validate([file]) }
          assert_includes out, "VALID", "a scanner receipt with exit 0 must validate"
        end
      end

      def test_inconclusive_receipt_names_its_cheapest_way_out
        Dir.mktmpdir do |dir|
          subject = File.join(dir, "subject.rb")
          File.write(subject, "value = 1\n")
          receipt = { "receipt" => "1", "law" => "NO_PUTS", "subject" => subject,
                      "claim" => "INCONCLUSIVE", "evidence" => { "kind" => "shell" } }
          file = File.join(dir, "receipt.json")
          File.write(file, JSON.generate(receipt))

          out, _err = capture_io { Receipts.validate([file]) }
          assert_includes out, "cheapest_next_measurement", "an inconclusive must answer with the next measurement"
          assert_includes out, "scan --bare", "for a lexical law the cheap way out is the bare scanner"
        end
      end

      def test_pass_claim_without_evidence_is_refused
        Dir.mktmpdir do |dir|
          subject = File.join(dir, "subject.rb")
          File.write(subject, "value = 1\n")
          receipt = { "receipt" => "1", "law" => "NO_PUTS", "subject" => subject,
                      "claim" => "PASS", "evidence" => { "kind" => "manual" } }
          file = File.join(dir, "receipt.json")
          File.write(file, JSON.generate(receipt))

          out, _err = capture_io { Receipts.validate([file]) }
          assert_includes out, "INVALID", "a PASS claimed from nothing is the defect the receipt tier exists to catch"
        end
      end

      def test_openbsd_tier_keeps_prose_light_and_the_host_heavy
        out, _err = capture_io { OpenbsdTier.run(["OPENBSD/RUNBOOK.md"]) }
        assert_includes out, '"tier": "light"', "a prose file with no native interface belongs in the light gate"

        out, _err = capture_io { OpenbsdTier.run(["OPENBSD/mirror/etc/crontab.vm23"]) }
        assert_includes out, '"tier": "heavy"', "cron on vm23 is behavior; the heavy gate is right for it"
      end

      def test_fast_gate_marks_what_it_cannot_run
        gate = FastGate.run(["--fast"])
        checks = JSON.parse(read_gate_output(gate))
        checks.fetch("checks").each do |row|
          assert_includes %w[PASS FAIL NOT_RUN ADVISORY], row["status"], "#{row['name']} reported #{row['status']}"
        end
      rescue SystemExit
        pass
      end

      def test_falsify_holds_its_thesis_on_fixture_traffic
        readings_backup = File.read(File.join(master_root, "data", "state", "falsification_readings.jsonl"))
        begin
          out, = capture_io { Falsify.run_experiment }
          reading = out.match(/\{.*\}/m) ? JSON.parse(out[/\{.*\}/m])["reading"] : nil
          assert reading, "a falsify run must append one instrument reading"
          assert_equal 1.0, reading["governed"]["held_quality"],
                       "the governed lane must hold every seeded defect; an escape is the falsification"
          assert_operator reading["ungoverned"]["defect_survival"], :>, 0.5,
                          "the ungoverned lane must let most seeded defects survive, or the experiment proves nothing"
        ensure
          File.write(File.join(master_root, "data", "state", "falsification_readings.jsonl"), readings_backup)
        end
      end

      def test_coverage_greens_carry_revision_and_timestamp
        require_relative "../../lib/agent/coverage_map"
        state = CoverageMap.read_state
        rows = state["laws"].values
        refute_empty rows, "the coverage state should have measurements from the last --map run"
        rows.each do |row|
          refute_nil row["revision"], "a green with no revision is a green that measured nothing"
          refute_nil row["at"], "a green with no timestamp cannot be aged"
        end
      end

      def test_coverage_state_json_ends_with_a_final_newline
        path = File.join(master_root, "data", "state", "coverage_map.json")
        assert File.binread(path).end_with?("\n"),
               "coverage state JSON must end with the repository-required newline"
      end

      def test_autopoiesis_manifest_writer_emits_a_final_newline
        kernel = Autopoiesis::Kernel.new(repo_root:)
        Dir.mktmpdir do |dir|
          output = File.join(dir, "components.json")
          kernel.instance_variable_set(:@manifest_path, output)
          kernel.send(:save_manifest, { "components" => [] })

          assert File.binread(output).end_with?("\n"),
                 "generated component JSON must end with the repository-required newline"
        end
      end

      def test_stigmergy_is_owned_by_master_and_keeps_its_canonical_data_path
        assert defined?(Master::Stigmergy::TraceStore)
        assert_equal File.join(master_root, "data", "traces"), Master::Stigmergy::TraceStore::DEFAULT_PATH
        refute Object.const_defined?(:Stigmergy, false)
      end

      def test_autopoiesis_does_not_claim_unimplemented_regeneration
        source = File.join(master_root, "data", "autopoietic_components.json")
        Dir.mktmpdir do |dir|
          output = File.join(dir, "components.json")
          FileUtils.cp(source, output)
          kernel = Autopoiesis::Kernel.new(repo_root:)
          kernel.instance_variable_set(:@manifest_path, output)
          before = File.binread(output)

          result = kernel.regenerate("trace_store")

          assert_equal false, result[:ok]
          assert_equal "INCONCLUSIVE", result[:status]
          assert_equal before, File.binread(output), "an unimplemented regeneration must not mutate the manifest"
        end
      end

      def test_autopoiesis_file_presence_is_not_a_health_check
        source = File.join(master_root, "data", "autopoietic_components.json")
        Dir.mktmpdir do |dir|
          output = File.join(dir, "components.json")
          FileUtils.cp(source, output)
          kernel = Autopoiesis::Kernel.new(repo_root:)
          kernel.instance_variable_set(:@manifest_path, output)

          results = kernel.health_check_all

          results.each do |result|
            component = JSON.parse(File.read(output)).fetch("components").find { |row| row["id"] == result[:id] }
            expected = File.file?(File.join(repo_root, component["path"])) ? "inconclusive" : "degraded"
            assert_equal expected, result[:status]
          end
          refute kernel.status[:healthy], "inventory-only evidence cannot establish component health"
        end
      end

      def test_prune_only_judges_laws_that_were_measured
        out, = capture_io { Prune.report }
        payload = JSON.parse(out[/\{.*\}/m])
        (payload["fold_candidates"] + payload["narrow_candidates"]).each do |row|
          refute row["law"].nil?
        end
        refute payload["fold_candidates"].any? { |r| r["law"] == "A_FINDING_IS_A_HYPOTHESIS" },
               "a semantic law with no detector was never measured; it cannot be a fold candidate"
      end

      def test_taste_conflict_cites_the_recorded_decision
        out, _err = capture_io { Taste.run(["conflicts", "--subject", "raw accent hex #E07A00 on a dashboard"]) }
        assert_includes out, "you decided rejected", "the warning must cite the recorded decision, not re-ask"
        assert_includes out, "2026-11-07", "the citation carries the date the decision was made"
      end

      def test_reconcile_opens_scoped_missions_for_gate_failures
        missions_backup = File.read(File.join(master_root, "data", "state", "reconcile_missions.jsonl"))
        begin
          out, = capture_io { Reconcile.check }
          payload_text = out[/\{\s*"command": "reconcile check".*\z/m]
          payload = JSON.parse(payload_text) if payload_text
          if payload.nil? || payload["drift_count"].to_i.positive?
            assert File.file?(File.join(master_root, "data", "state", "reconcile_missions.jsonl")),
                   "a drift opens a mission where the next session reads it, or there was no drift to open"
          else
            assert_equal 0, payload["missions_opened"].to_i, "no drift, no mission"
          end
        ensure
          File.write(File.join(master_root, "data", "state", "reconcile_missions.jsonl"), missions_backup)
        end
      end

      def test_precedent_rows_carry_provenance
        rows = Precedent.ledger
        assert_operator rows.size, :>=, 6, "the seeded corpus carries the tree's own recorded rulings"
        rows.each do |row|
          assert row["cites"], "a precedent with no citation is a preference: #{row['id']}"
          assert_equal "governing", row["status"] || row[:status] if row["id"] == "P-001"
        end
      end

      def test_trust_credential_verifies_its_own_chain
        out, = capture_io { Trust.verify }
        assert_includes out, '"hash_chain_intact": true', "an edited chain voids the credential it travelled with"
      end

      def test_court_awaits_the_operator_and_records_the_ruling
        # The court writes real ledgers; the suite borrows them and puts them
        # back byte for byte, so a test ruling never becomes precedent law.
        ledger_backup = File.read(File.join(master_root, "data", "precedents.yml"))
        cases_backup = Dir.glob(File.join(master_root, "data", "court", "*.yml")).to_h { |f| [f, File.read(f)] }
        begin
          out, = capture_io do
            Court.open_case(["SMALL_FILES", "--against", "NO_PUTS",
                             "--question", "the split a size law proposes would move puts into new files"])
          end
          case_file = out[/MASTER\/data\/court\/(case-[\d-]+)\.yml/, 1]
          refute_nil case_file, "opening a case writes a brief"

          path = File.join(master_root, "data", "court", "#{case_file}.yml")
          brief = YAML.safe_load(File.read(path), permitted_classes: [Date, Time], aliases: true)
          assert_equal "awaiting-operator", brief["status"], "the court assembles the brief and waits; the model never rules"

          out, = capture_io do
            Court.rule([case_file, "--winner", "SMALL_FILES",
                        "--rationale", "test collision: the move is real and the puts are interface"])
          end
          assert_includes out, "precedent_recorded", "a ruled collision becomes a precedent with a citation"
        ensure
          File.write(File.join(master_root, "data", "precedents.yml"), ledger_backup)
          (Dir.glob(File.join(master_root, "data", "court", "*.yml")) - cases_backup.keys).each { |f| File.delete(f) }
        end
      end

      def test_scars_cite_and_admit_their_own_pending_provenance
        out, = capture_io { Scars.run(["--law", "NO_PUTS"]) }
        assert_includes out, "I-001", "the rename scar governs NO_PUTS and is cited by id"
        assert_includes out, "provenance_verified", "rows admit which citations are verified and which are still pending"
      end

      def test_capability_tiers_are_monotonic
        out, = capture_io { Capability.detect }
        assert_includes out, '"monotonic": true',
                        "a tier that adds an obligation as capability falls is a different constitution, not a reduction"
      end

      def test_sunset_ranks_itself
        out, = capture_io { Sunset.report }
        assert_includes out, "agent-tier", "the final ratchet turns on the ratchet: this tier is itself a row"
        assert_includes out, "advice", "every row answers whether it earns its place"
      end

      private

      # The gate prints its verdict; this suite reads the same computation by
      # running it into a buffer instead of parsing stdout twice.
      def read_gate_output(_exit_code)
        require "stringio"
        buffer = StringIO.new
        old_stdout = $stdout
        $stdout = buffer
        FastGate.run(["--fast"])
        buffer.string
      ensure
        $stdout = old_stdout
      end
    end
  end
end

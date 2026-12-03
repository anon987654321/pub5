# frozen_string_literal: true

require_relative "test_helper"

# Every repo path a document cites must exist.
#
# Prose goes stale silently. RUNBOOK.md taught `MASTER/lib/reach/base.rb` for
# months after lib/reach became lib/io; CLAUDE.md was once deleted wholesale for
# describing a DEPLOY/ tree that no longer existed; bin/ci pointed at
# core/spec/core_smoke.rb for eleven days after core/ was folded into lib/.
# Each was found by a person tripping over it.
#
# Only backticked paths that look like repo paths are checked — a path is
# claimed here when it starts with a known tree or a known root file and carries
# a slash or a known extension. Prose about a path ("the lib/ folder") is not a
# citation and is not checked; neither is anything under a directory this repo
# does not track.
class TestDocPaths < Minitest::Test
  REPO = File.expand_path("../..", __dir__)

  # Docs an agent is actually pointed at. Adding one here is the point: a
  # document nobody reads does not need this guard, and a document that teaches
  # a path does.
  # The documentation ledger includes historical references to removed artifacts.
  # This is deliberately broader than live path validation: archaeology must be
  # able to name a deleted path without requiring that path to reappear.
  DOCS = %w[
    CLAUDE.md
    AGENTS.md
    GEMINI.md
    .cursorlaws
    MASTER/README.md
    MASTER/AGENTS.md
    BIZ/README.md
    OPENBSD/README.md
    OPENBSD/CLAUDE.md
    OPENBSD/RUNBOOK.md
    RAILS/README.md
    RAILS/CLAUDE.md
    RAILS/__shared/README.md
    RAILS/amber/README.md
    RAILS/brgen/README.md
    RAILS/bsdports/README.md
    RAILS/hjerterom/README.md
    RAILS/mrdamascy/README.md
    RAILS/mytoonz/README.md
    STUDIO/README.md
    STUDIO/dilla/README.md
    STUDIO/lora/README.md
    STUDIO/postpro/README.md
    STUDIO/replicate/README.md
  ].freeze

  def test_execution_owners_are_live_ruby_implementations
    owners = {
      "MASTER/lib/core/fold.rb" => /class Fold/,
      "MASTER/lib/core/constitution.rb" => /class Constitution/,
      "MASTER/lib/core/world.rb" => /class World/,
      "MASTER/lib/fix/mission.rb" => /class Mission/,
      "MASTER/lib/fix/restructure.rb" => /class Restructure/,
      "MASTER/lib/fix/watch_loop.rb" => /class WatchLoop/,
      "MASTER/lib/fix/improve/engine.rb" => /class Engine/,
      "MASTER/lib/fix/improve/restructure.rb" => /class Restructure/,
      "MASTER/lib/fix/restructure_sweep.rb" => /class RestructureSweep/,
      "MASTER/lib/fix/governor.rb" => /class Governor/,
      "MASTER/lib/review/llm_dispatcher.rb" => /class LLMDispatcher/,
      "MASTER/lib/ground/redactor.rb" => /class Redactor/,
      "MASTER/lib/fix/kernel/lifecycle.rb" => /class Kernel/,
      "MASTER/lib/fix/kernel/repair_adapter.rb" => /class RepairAdapter/,
    }

    owners.each do |path, declaration|
      source_path = File.join(REPO, path)
      assert File.file?(source_path), "missing execution owner: #{path}"
      assert_match declaration, File.read(source_path), "#{path} must declare its owner"
    end

    refute File.exist?(File.join(REPO, "MASTER/lib/fix/README.md"))
  end

  # The pub5-admin broker and its one-time bootstrap were retired (3fc99d43b);
  # a mirror-only change is still planned, applied and verified by hand.
  def test_openbsd_runbook_explains_the_mirror_only_plan_apply_verify
    runbook = File.read(File.join(REPO, "OPENBSD/RUNBOOK.md"))

    assert_includes runbook, "retired `pub5-admin` broker"
    %w[--plan --apply --verify].each { |step| assert_includes runbook, "OPENBSD/OPERATOR.sh #{step}" }
  end

  def test_fix_workflow_is_consolidated_in_master_readme
    readme = File.read(File.join(REPO, "MASTER/README.md"))

    assert_includes readme, "bundle exec ruby checks/runner.rb --scan-only architecture layout_suite"
    assert_includes readme, "bin/operator check --scan-only --tree=RAILS"
    assert_includes readme, "constitutional_scan"
  end

  # The operator's root TODO.md (2026-12-03) lives exactly as long as it holds
  # unchecked work; once every item is checked it must be deleted.
  def root_todo_open?
    path = File.join(REPO, "TODO.md")
    File.file?(path) && File.read(path).match?(/^\s*- \[ \]/)
  end

  def test_no_markdown_backlog_files_are_tracked
    forbidden = tracked.select do |path|
      %w[todo.md backlog.md backlogs.md tasks.md].include?(File.basename(path).downcase)
    end
    forbidden -= ["TODO.md"] if root_todo_open?

    assert_empty forbidden, "open work belongs in the existing owner registries: #{forbidden.join(", ")}"
  end

  def test_existing_owner_registries_cover_each_cross_tree_work_class
    require "yaml"
    owners = {
      "MASTER/convergence.yml" => "workstreams",
      "MASTER/data/gaps.yml" => "gaps",
      "MASTER/data/operator_seams.yml" => "seams",
      "MASTER/data/law/ux_refinements.yml" => "refinements",
      "RAILS/refinements.yml" => "items",
      "MASTER/data/ideations/polish.yml" => "candidates",
      "MASTER/data/proposals.yml" => "proposals",
    }

    owners.each do |relative, collection|
      data = YAML.safe_load_file(File.join(REPO, relative), permitted_classes: [], aliases: false)
      rows = data.fetch(collection)
      ids = rows.map { |row| row.fetch("id").to_s }
      refute_empty ids, "#{relative} must own #{collection}"
      assert_equal ids.uniq, ids, "#{relative} contains duplicate owner IDs"
    end

    require_relative "../lib/agent/status_view"
    sources = Master::Agent::StatusView.view.fetch(:sources)
    assert_equal owners.keys.sort, sources.sort
    refute_includes sources, "TODO.md"
  end

  def test_design_authority_is_laws_yml_without_a_parallel_architecture_document
    refute File.exist?(File.join(REPO, "ARCHITECTURE.md"))
    refute File.exist?(File.join(REPO, "README.md")), "the root front door retired; AGENTS.md routes"
  end

  def test_source_authority_places_soul_before_laws_and_execution
    docs = %w[CLAUDE.md MASTER/AGENTS.md RAILS/CLAUDE.md OPENBSD/CLAUDE.md]
    docs.each do |doc|
      body = File.read(File.join(REPO, doc))
      soul = body.index("MASTER/data/soul.yml")
      laws = body.index("MASTER/data/laws.yml")
      assert soul && laws && soul < laws, "#{doc} must put soul.yml before laws.yml"
      # Each names MASTER/law/ as the Ruby that enforces the catalogue, below it.
      enforcement = body.index(%r{(?:executable law|ruby)\b[^\n]*MASTER/law/}i)
      assert enforcement && enforcement > laws, "#{doc} must name MASTER/law/ as enforcement after laws.yml"
    end

    root = File.read(File.join(REPO, "AGENTS.md"))
    master = File.read(File.join(REPO, "MASTER/AGENTS.md"))
    expected = /soul\.yml > laws\.yml > executable laws and gates > tree contracts > Git history/
    assert_match expected, root
    assert_match expected, master

    claude = File.read(File.join(REPO, "CLAUDE.md"))
    refute_match(/MASTER\/data\/rules\.yml`? > this file >.*executable law/i, claude)
    assert_includes claude, "`MASTER/data/law/TREE_CONTRACTS.md`"
    refute_match(/live in `TREE_CONTRACTS\.md`/, claude)
  end

  # AGENTS.md is generated from MASTER/AGENTS.md. Gemini and Cursor have
  # short pointer files; GLM.md renders the glm-contract session brief from
  # the same source. Codex and Copilot read AGENTS.md directly.
  HARNESS_FILES = %w[AGENTS.md GEMINI.md GLM.md .cursorlaws].freeze

  PROJECT_READMES = %w[
    BIZ/README.md
    MASTER/README.md
    OPENBSD/README.md
    RAILS/README.md
    RAILS/__shared/README.md
    RAILS/amber/README.md
    RAILS/brgen/README.md
    RAILS/bsdports/README.md
    RAILS/hjerterom/README.md
    RAILS/mrdamascy/README.md
    RAILS/mytoonz/README.md
    STUDIO/README.md
    STUDIO/dilla/README.md
    STUDIO/lora/README.md
    STUDIO/postpro/README.md
    STUDIO/replicate/README.md
  ].freeze

  # Non-entry Markdown survives only when an active boundary has a distinct job.
  # Historical research, app ledgers and design experiments remain in Git history.
  # Runtime behavior and recovery contracts now live in Ruby or YAML. TREE_CONTRACTS.md is the one
  # tree-contract file, consolidated beside the rest of the normative corpus in
  # MASTER/data/law/; the per-tree CLAUDE.md contracts folded into it by
  # operator order, so the boundary rule below must admit it.
  # Non-README Markdown is admitted only for a distinct contract, record,
  # legal notice, research source or deliverable. Project instructions belong
  # in the owning README; agent harness files remain separate entrypoints.
  MARKDOWN_REFERENCE_EXCEPTIONS = %w[
    BIZ/RESTORATION_REPORT.md
    BIZ/fetat/research.md
    BIZ/research/aerospace-additive-manufacturing.md
    BIZ/research/bringhurst-strunk-research.md
    BIZ/research/business-plan-quality.md
    BIZ/research/husleieloven-2026.md
    BIZ/research/studio-replicate-growth-revenue-research.md
    BIZ/research/typographic-styles.md
    BIZ/tools/fetat_proposal.md
    BIZ/tools/future_healthcare_os_proposal.md
    BIZ/tools/future_nato_weapons_proposal.md
    BIZ/tools/neolimb_proposal.md
    BIZ/tools/nordvakt_proposal.md
    BIZ/tools/norwegianfinancial_proposal.md
    MASTER/data/law/PUB5_PERMISSION_MATRIX.md
    MASTER/data/law/TREE_CONTRACTS.md
    MASTER/data/law/ad_creative_governance.md
    MASTER/data/law/bergen_brand_systems.md
    MASTER/data/receipts/fix-session-2026-11-19-grok.md
    MASTER/data/receipts/fix-session-2026-11-22-glm.md
    MASTER/data/receipts/fix-session-2026-11-22-qoder.md
    MASTER/lib/cli/face/contract.md
    SECURITY.md
    STUDIO/dilla/vendor/tone/LICENSE.md
    STUDIO/lora/APPARATUS.md
    STUDIO/lora/merethe/sources/additional/SOURCES.md
    STUDIO/lora/receipts/unblock-receipt-2026-11-22.md
    STUDIO/replicate/agent-guidance/claude/agents/rails-layout-refiner.md
  ].freeze

  # README.md is the human entry point at each tree/project boundary. Other
  # Markdown survives only when it has a distinct runtime, archive, or recovery job.
  def test_keep_markers_only_preserve_empty_directories
    markers = tracked.grep(%r{(?:\A|/)\.keep\z})
    redundant = markers.select do |marker|
      directory = File.dirname(marker)
      tracked.any? do |path|
        path != marker && path.start_with?("#{directory}/")
      end
    end

    assert_empty redundant,
                 ".keep markers are redundant when their directory already has tracked contents:\n  #{redundant.join("\n  ")}"
  end

  def test_no_docs_directories_remain
    files = tracked.grep(%r{(?:\A|/)docs/})
    assert_empty files, "docs folders are retired; keep live contracts beside their owners: #{files.join(", ")}"
  end

  # Folder anchors that keep a LoRA subject's preserved sources, dataset, weights
  # and cache folders in Git (b7646094a); they describe a folder, not a project.
  LORA_ANCHOR = %r{\ASTUDIO/lora/[^/]+/(?:\.cache|dataset|sources|weights)(?:/[^/]+)*/README\.md\z}

  def test_each_project_has_one_readme_at_its_project_root
    readmes = tracked.select { |path| File.basename(path) == "README.md" && !path.match?(LORA_ANCHOR) }.sort

    assert_equal PROJECT_READMES.sort, readmes,
                 "keep one README per project; move useful content into its owner README:\n" \
                 "missing: #{(PROJECT_READMES - readmes).sort.join(", ")}\n" \
                 "extra: #{(readmes - PROJECT_READMES).sort.join(", ")}"
  end

  def standing_markdown?(path)
    name = File.basename(path)
    name == "README.md" || name.match?(/\A(?:AGENTS|CLAUDE|GEMINI|GLM)\.md\z/) ||
      path == "OPENBSD/RUNBOOK.md" || path.match?(%r{\AMASTER/data/(?:SOUL|IDENTITY|CANON)\.md\z}) ||
      (path == "TODO.md" && root_todo_open?) || MARKDOWN_REFERENCE_EXCEPTIONS.include?(path)
  end

  def test_markdown_stays_at_meaningful_boundaries
    stale_exceptions = MARKDOWN_REFERENCE_EXCEPTIONS - tracked
    assert_empty stale_exceptions,
                 "remove retired Markdown reference exceptions: #{stale_exceptions.join(", ")}"

    extras = tracked.select { |path| path.end_with?(".md") }.reject { |path| standing_markdown?(path) }
    assert_empty extras,
                 "non-README Markdown needs a documented exception: #{extras.join(", ")}"
  end

  # The canonical generated AGENTS.md carries the workflow; other vendor
  # harnesses are short pointers rather than duplicate policy copies.
  def test_agent_contract_teaches_the_single_checkout_workflow
    source = File.read(File.join(REPO, "MASTER/AGENTS.md"))
    block = source[/<!-- agent-contract:begin -->\n(.*?)<!-- agent-contract:end -->/m, 1]
    refute_nil block
    assert_includes block, "commit straight to `main`"
    refute_match(/managed worktrees|topic branch/, block)

    canonical = File.read(File.join(REPO, "AGENTS.md"))
    assert_includes canonical, "commit straight to `main`"
    assert_includes canonical, "MASTER/data/laws.yml"
    assert_includes canonical, "ruby MASTER/tools/agent_context.rb --json"
    refute_match(/managed worktrees|topic branch/, canonical)

    HARNESS_FILES.drop(1).each do |relative|
      body = File.read(File.join(REPO, relative))
      assert_match(/\]\((?:\.\.\/)?AGENTS\.md\)/, body, "#{relative} does not route to AGENTS.md")
      refute_includes body, "commit straight to `main`", "#{relative} duplicates workflow policy"
    end
  end

  def test_every_harness_file_points_at_the_law
    missing = HARNESS_FILES.reject { |relative| File.file?(File.join(REPO, relative)) }
    assert_empty missing, "no entry file for an agent that reads it: #{missing.join(', ')}"

    canonical = File.read(File.join(REPO, "AGENTS.md"))
    %w[MASTER/AGENTS.md MASTER/data/soul.yml MASTER/data/laws.yml].each do |path|
      assert_includes canonical, path, "AGENTS.md does not route agents to #{path}"
    end

    HARNESS_FILES.drop(1).each do |relative|
      body = File.read(File.join(REPO, relative))
      assert_includes body, "AGENTS.md", "#{relative} is not a pointer"
      assert_includes body, "canonical", "#{relative} does not identify the canonical entry"
    end
  end

  # The one an agent reading CLAUDE.md must not miss: this file is not the
  # authority, and it has to say so where it is read rather than in a commit.
  def test_claude_md_says_master_outranks_it
    body = File.read(File.join(REPO, "CLAUDE.md"))

    # source-assertion: ok — a document has no behaviour but its text
    assert_includes body, "MASTER is Claude's #1 primary configuration"
    # It points at the soul and the Law catalogue rather than restating them.
    %w[MASTER/data/soul.yml MASTER/data/laws.yml].each do |path|
      # source-assertion: ok — a document has no behaviour but its text
      assert_includes body, path
    end
  end

  # Read from the source that owns the list rather than restating it. This
  # constant named four trees and was silently one behind: BIZ joined on
  # 2026-11-07, and a BIZ citation that should have been checked fell through to
  # the "head resolves nowhere, so it is prose" branch below and was dropped.
  # bin/ moved under MASTER and dotfiles/ under OPENBSD, so neither is a
  # top-level tree any more.
  TREES = MasterPaths::TREES
  # Paths that name a thing on the VPS, not a thing in the repo.
  ABSOLUTE_OR_REMOTE = %r{\A(/|~|https?:|[a-z]+@)}

  # Deliberately absent, and named on purpose. A changelog that records a
  # deletion has to be able to say what was deleted.
  KNOWN_ABSENT = %w[
    bin/snapshot
    MASTER/output/
    MASTER/knowledge/
    MASTER/.tools
  ].freeze

  def repo_path?(candidate)
    return false if candidate.match?(ABSOLUTE_OR_REMOTE)
    return false unless candidate.include?("/") || candidate.match?(/\.\w{1,5}\z/)

    head = candidate.split("/").first
    return true if TREES.include?(head) || File.exist?(File.join(REPO, head))

    # A head that exists beside the document. MASTER/README.md writes
    # `data/laws.yml` and means MASTER's, which resolves against the repo root
    # as a `data` tree that does not exist — so without this every citation a
    # MASTER or OPENBSD document makes of its own subdirectory is dropped before
    # it is checked.
    dir = File.dirname(@current_doc.to_s)
    return true if dir != "." && File.exist?(File.join(REPO, dir, head))

    # A head that resolves nowhere is usually prose — but it is also exactly what
    # a deleted directory leaves behind, and that is when this check matters
    # most. `docs/SEVERANCE.md` was cited as a source of truth by two governing
    # documents for weeks: docs/ had been deleted, so the token was dropped as
    # "not a path" before anything looked for the file. The check written to catch
    # a stale citation was blind to the one kind of staleness it cannot recover
    # from.
    #
    # An extension is what separates the two. This repo's own file kinds only:
    # a mime type in prose (application/json) carries none, and a bare word with
    # a slash is not a citation.
    CITED_EXTENSIONS.include?(File.extname(candidate))
  end

  CITED_EXTENSIONS = %w[.md .rb .yml .yaml .scss .css .js .erb .rake .sh].freeze

  # Per-document exemptions, each with the argument for it, in
  # MASTER/data/doc_baselines.yml under `doc_paths:`. KNOWN_ABSENT above is
  # repo-wide and needs no reason — there is nothing to say about output/ and
  # knowledge/ — while a path one document may cite and another may not is a
  # judgement somebody has to defend.
  #
  # That file had no reader. `data_reach` reported `doc_baselines.yml#doc_paths`
  # as a key no code names and was right: this test carried its own list and
  # three careful paragraphs governed nothing. The rows are still correct — a
  # public key .gitignore explicitly un-ignores and has not been added yet, and
  # a worked example naming the design_laws.yml whose folding it teaches.
  BASELINE = File.expand_path("../data/doc_baselines.yml", __dir__)

  def exempt_for(doc)
    @exempt ||= YAML.safe_load_file(BASELINE)["doc_paths"] || {}
    Array(@exempt[doc]).filter_map { |row| row["path"] }
  end

  def cited_paths(doc)
    @current_doc = doc
    exempt = KNOWN_ABSENT + exempt_for(doc)
    File.read(File.join(REPO, doc))
        .scan(/`([^`\s]+)`/).flatten
        .map { |c| c.sub(/[.,;:)]+\z/, "") }
        # `lib/builder.rb:165` cites lib/builder.rb. Without this the trailing
        # line number makes the extension unrecognisable, so the whole citation
        # is dropped as prose — and the file:line form is how this repo's
        # documents point at code, which left the commonest citation shape
        # outside the check written to check citations.
        .map { |c| c.sub(/:\d+(?:-\d+)?\z/, "") }
        # `data/laws.yml#visual_identity_contract` cites the file; the fragment names a key in it.
        .map { |c| c.sub(/#[^\/]*\z/, "") }
        .reject { |c| c.match?(/[*${}<]/) }
        .reject { |c| exempt.include?(c) }
        .select { |c| repo_path?(c) }
        .uniq
  end

  # An exemption for a document nobody checks governs nothing, and an exemption
  # naming a path that has appeared is one the tree has outgrown. Both are how
  # the baseline stopped being read in the first place.
  def test_every_exemption_still_has_a_subject
    baseline = YAML.safe_load_file(BASELINE)["doc_paths"] || {}
    stale = baseline.flat_map do |doc, rows|
      Array(rows).filter_map do |row|
        next "#{doc}: no such document" unless File.exist?(File.join(REPO, doc))

        "#{doc}: #{row["path"]} exists now - drop the exemption" if resolves?(row["path"], doc)
      end
    end

    assert_empty stale.uniq, "doc_baselines.yml doc_paths entries with nothing to exempt:\n  #{stale.uniq.join("\n  ")}"
  end

  # A citation resolves from the repo root, from the document's own directory,
  # or as the tail of a tracked path — because `bin/ci` in OPENBSD/CLAUDE.md
  # means the one in RAILS, and spelling full paths everywhere would cost the
  # reader clarity for the test's convenience.
  def resolves?(candidate, doc)
    return true if File.exist?(File.join(REPO, candidate))
    return true if File.exist?(File.expand_path(candidate, File.join(REPO, File.dirname(doc))))
    return true if tracked.any? { |t| t.end_with?("/#{candidate}") || t == candidate }

    generated?(candidate, doc)
  end

  # A path the repo ignores is generated, and a clean checkout is entitled not to
  # have it. `web/storage/` and `web/log/` are Rails' own runtime directories and
  # MASTER/README.md lists them under "Local/generated", which is the citation this
  # check is least able to check and most likely to punish: the prose is correct
  # and the directory only appears after the app has run once.
  #
  # A live query rather than another allow-list entry, because an exemption whose
  # subject no longer exists is a hole nobody can see — this one goes stale the
  # day the ignore rule does, on its own.
  #
  # From the document's own directory only, which is the reading `resolves?`
  # already takes of a citation. The repo-root reading would be wrong in one case
  # that matters: `.gitignore` excludes `priv/ssh/` and then un-excludes
  # `!priv/ssh/*.pub`, but git cannot re-include a file inside an excluded
  # directory, so the root form of that public key reads as ignored while
  # `OPENBSD/priv/ssh/…` does not. The operator's decision there is that the file
  # is missing and should be added, which is a citation this check must keep.
  #
  # A candidate that already carries a tree prefix (`STUDIO/lora/.cache/…` from
  # STUDIO/README.md) is root-relative by construction — the doc-relative join
  # would read `STUDIO/STUDIO/…` — so it is checked raw. That is what keeps a
  # local cache ledger citable on a clean checkout: the path is ignored, so a
  # clone is entitled not to have it.
  def generated?(candidate, doc)
    relative = File.join(File.dirname(doc), candidate)
    raw = TREES.any? { |tree| candidate.start_with?("#{tree}/") } ? candidate : nil
    Dir.chdir(REPO) do
      system("git", "check-ignore", "-q", relative) ||
        (raw && system("git", "check-ignore", "-q", raw))
    end
  end

  def tracked
    @tracked ||= Dir.chdir(REPO) { `git ls-files`.lines.map(&:strip) }
  end

  # Both directions, because a predicate that answered true for everything would
  # switch this check off while reading exactly like a fix.
  def test_only_an_ignored_path_counts_as_generated
    assert generated?("storage/", "MASTER/web/README.md"),
           "MASTER/web/.gitignore names storage, so a clean checkout cannot be asked for it"
    refute generated?("nowhere/", "MASTER/web/README.md"),
           "a path nothing ignores is a citation this check must still check"
    refute generated?("priv/ssh/id_ed25519_brgen.pub", "OPENBSD/RUNBOOK.md"),
           "the root reading of that path is ignored and the document's reading is not"
  end

  def test_every_repo_path_a_doc_cites_exists
    missing = DOCS.each_with_object({}) do |doc, acc|
      next unless File.exist?(File.join(REPO, doc))

      gone = cited_paths(doc).reject { |c| resolves?(c, doc) }
      acc[doc] = gone if gone.any?
    end

    assert_empty missing,
                 "these documents cite repo paths that do not exist - fix the path or the prose:\n" +
                 missing.map { |doc, paths| "  #{doc}\n    #{paths.join("\n    ")}" }.join("\n")
  end

  # The list above is only useful if it names documents that are there.
  def test_the_document_list_is_not_stale
    absent = DOCS.reject { |doc| File.exist?(File.join(REPO, doc)) }

    assert_empty absent, "DOCS names documents that no longer exist: #{absent.join(', ')}"
  end

  # The entry documents are interfaces: a broken local link is a dead control.
  # External availability is not claimed by this deterministic, offline check.
  def test_local_markdown_links_resolve
    broken = DOCS.each_with_object([]) do |doc, errors|
      next unless doc.end_with?(".md") && File.file?(File.join(REPO, doc))

      body = File.read(File.join(REPO, doc))
      body.scan(/!?\[[^\]]*\]\(\s*(?:<([^>\n]+)>|([^\s)]+))/).each do |angled, bare|
        target = angled || bare
        next if target.match?(/\A(?:https?:|mailto:|tel:|data:|\/\/)/i) || target.start_with?("/")

        path = target.split(/[?#]/, 2).first
        next if path.empty?

        errors << "#{doc}: broken local Markdown link #{target.inspect}" unless resolves?(path, doc)
      end
    end

    assert_empty broken, "maintained entry documents contain broken local links:\n  #{broken.join("\n  ")}"
  end

  def test_fenced_markdown_blocks_are_balanced
    broken = DOCS.filter_map do |doc|
      next unless doc.end_with?(".md") && File.file?(File.join(REPO, doc))

      opened = unclosed_fence(File.read(File.join(REPO, doc), encoding: "UTF-8"))
      next unless opened

      "#{doc}: unclosed #{opened[:fence].inspect} fence opened on line #{opened[:line]}"
    end

    assert_empty broken,
                 "maintained entry documents contain unclosed fenced code blocks:\n  #{broken.join("\n  ")}"
  end

  def test_fence_checker_matches_marker_and_opening_length
    assert_nil unclosed_fence("~~~text\n\x60\x60\x60 is content, not a tilde fence\n~~~~\n")
    assert_nil unclosed_fence("\x60\x60\x60ruby\nputs :ok\n\x60\x60\x60\n")

    opened = unclosed_fence("\x60\x60\x60\x60ruby\n\x60\x60\x60\n")
    assert_equal "\x60\x60\x60\x60", opened[:fence]
    assert_equal 1, opened[:line]
  end

  def unclosed_fence(body)
    opening = nil
    body.each_line.with_index(1) do |raw_line, number|
      line = raw_line.chomp
      if opening
        closer = /\A {0,3}#{Regexp.escape(opening[:marker])}{#{opening[:length]},}[ \t]*\z/
        opening = nil if line.match?(closer)
      elsif (match = line.match(/\A {0,3}(\x60{3,}|~{3,})(.*)\z/))
        # CommonMark forbids a backtick in a backtick fence's info string.
        next if match[1].start_with?("\x60") && match[2].include?("\x60")

        opening = { marker: match[1][0], length: match[1].length, line: number, fence: match[1] }
      end
    end
    opening
  end

end

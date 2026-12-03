# frozen_string_literal: true

require "fileutils"
require_relative "test_helper"

class TestSkills < Minitest::Test
  def test_frontmatter_parses_skill_metadata
    parsed = Master::Ground::Frontmatter.parse(<<~MD)
      ---
      name: alpha
      description: first skill
      ---
      body
    MD

    assert_equal "alpha", parsed[:meta]["name"]
    assert_equal "first skill", parsed[:meta]["description"]
    assert_equal "body", parsed[:body]
  end

  def test_trigger_for_non_string_input_returns_no_match
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: alpha
              description: first skill
              triggers: ["alpha"]
              body: alpha body
      YAML

      skills = Master::CLI::Skills.new(root:)
      skills.discover!

      assert_empty skills.trigger_for(nil)
      assert_empty skills.trigger_for(Object.new)
    end
  end

  def test_discover_loads_registry_skills
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        ---
        skills_registry:
          skills:
            - name: alpha
              description: first skill
              triggers: ["alpha"]
              body: alpha body
            - name: beta
              description: second skill
              triggers: ["beta"]
              body: beta body
      YAML

      skills = Master::CLI::Skills.new(root:)
      loaded = skills.discover!

      assert_equal %w[alpha beta], loaded.map { |skill| skill[:name] }
      assert_equal "alpha body", skills.body_for("alpha")
      assert_match(/\A[0-9a-f]{64}\z/, skills.find("alpha")[:revision])
      refute_equal skills.find("alpha")[:revision], skills.find("beta")[:revision]
    end
  end

  # The three design skills live in the real registry, not a fixture: the
  # routing and the house prohibitions are properties of the shipped text.
  DESIGN_SKILLS = {
    "algorithmic-art" => [
      "make a flow field from the git log", "generative art for the cover",
      "create a procedural sketch", "show me a particle system"
    ],
    "brand" => [
      "is this on-brand", "update the visual identity", "apply our branding",
      "follow the brand guidelines"
    ],
    "canvas" => [
      "design a poster for the release", "an og image for the post",
      "make album cover art", "prepare a print design"
    ],
  }.freeze

  def registry = Master.load_yaml(File.join(Master::ROOT, "data", "patterns.yml")).fetch("skills_registry")

  def shipped_skills = @shipped_skills ||= Master::CLI::Skills.new(root: Master::ROOT).tap(&:discover!)

  def test_design_skills_route_from_plain_requests
    DESIGN_SKILLS.each do |name, requests|
      requests.each do |request|
        assert_includes shipped_skills.trigger_for(request).map { |skill| skill[:name] }, name, request
      end
    end
  end

  # body_for cuts at 4000 characters, so the registry text is what must fit.
  def test_design_skill_bodies_fit_the_injection_and_keep_the_house_prohibitions
    DESIGN_SKILLS.each_key do |name|
      body = registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body")
      assert_operator body.length, :<=, 4000, "#{name} is cut by the injection"
      refute_match(/poppins|lora|georgia|times/i, body, "#{name} names a face the house forbids")
    end
  end

  def test_registry_count_matches_the_skills_it_lists
    assert_equal registry.dig("meta", "count"), registry.fetch("skills").size
  end

  # data/ holds no markdown but SOUL, CANON, IDENTITY and principles/, and
  # RUNTIME_DOCS_YAML refuses the rest at error severity, so a skill written as
  # data/skills/*.md or data/skills/*/SKILL.md is not a skill.
  # These methods are first-class registry routes, not copied third-party skills.
  SPECIALIST_SKILLS = {
    "security" => ["run a security audit on RAILS"],
    "affiliate" => ["design an affiliate program"],
    "monetization" => ["evaluate our monetization strategy"],
    "studio-production" => ["write a chord progression for a hip-hop beat"],
    "cinema" => ["plan a music video"],
    "mobile-web" => ["review the mobile web UX"],
    "pwa" => ["audit service worker offline support"],
    "typography" => ["review font rendering and typography"],
    "conversation" => ["improve conversation flow"],
    "social" => ["plan a social media calendar"],
    "music-theory" => ["write a melody with smooth voice leading"],
    "open-resources" => ["find free open-source music tools"],
    "agent-evaluation" => ["benchmark agent skill routing", "evaluate agent skills"],
    "memory-context" => ["improve context engineering", "audit memory hygiene"],
    "observability-reliability" => ["investigate CPU spike and swap pressure", "review observability"],
    "rails-engineering" => ["review Active Record query performance", "audit Rails migrations"],
    "openbsd-operations" => ["review OpenBSD rcctl and pledge usage", "harden vm23 OpenBSD"],
    "media-review" => ["critique audio mix", "review video continuity"],
    "studio-3d" => ["prepare a 3D print", "create an OpenSCAD model"],
    "pixel-face" => ["improve MASTER pixel face animation", "design speech synchronized face"],
    "aerospace-engineering" => ["plan spacecraft additive manufacturing", "review satellite bus architecture"],
    "engineering-methods" => ["debug systematically", "use test-driven development"],
    "accessibility" => ["audit WCAG accessibility", "review screen reader keyboard navigation"],
  }.freeze

  def test_specialist_skills_route_from_plain_requests
    SPECIALIST_SKILLS.each do |name, requests|
      requests.each do |request|
        assert_includes shipped_skills.trigger_for(request).map { |skill| skill[:name] }, name, request
      end
    end
  end

  def test_specialist_skill_bodies_fit_the_injection_limit
    SPECIALIST_SKILLS.each_key do |name|
      body = registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body")
      assert_operator body.length, :<=, 4_000, "#{name} is cut by the injection"
    end
  end

  def test_earlier_skill_boundaries_are_explicit
    skills = registry.fetch("skills")
    body = ->(name) { skills.find { |skill| skill["name"] == name }.fetch("body") }

    assert_match(/Do not introduce React, React Native, Expo/, body.call("rails-engineering"))
    assert_match(/Do not introduce Expo, React Native/, body.call("mobile-web"))
    assert_match(/BIZ owns aerospace programme scope/, body.call("aerospace-engineering"))
    assert_match(/Never describe a printed part, simulation or prototype as flight-qualified/, body.call("aerospace-engineering"))
    assert_match(/pledge and unveil/, body.call("openbsd-operations"))
    assert_match(/optional adapters, not assumed dependencies/, body.call("media-review"))
    assert_match(/Never start a physical print/, body.call("studio-3d"))
  end

  def test_new_skill_boundaries_are_explicit
    skills = registry.fetch("skills")
    body = ->(name) { skills.find { |skill| skill["name"] == name }.fetch("body") }

    assert_match(/Do not introduce React, React Native, Expo/, body.call("rails-engineering"))
    assert_match(/Do not introduce Expo, React Native/, body.call("mobile-web"))
    assert_match(/BIZ owns aerospace programme scope/, body.call("aerospace-engineering"))
    assert_match(/flight-qualified/, body.call("aerospace-engineering"))
    assert_match(/pledge and unveil/, body.call("openbsd-operations"))
    assert_match(/dilla_stem_analyze\.js/, body.call("media-review"))
    assert_match(/optional adapters, not assumed dependencies/, body.call("media-review"))
    assert_match(/Never start a physical print/, body.call("studio-3d"))
    assert_match(/test-driven development/, body.call("engineering-methods"))
    assert_match(/keyboard/, body.call("accessibility"))
  end

  def test_discover_ignores_skill_markdown_under_data
    Dir.mktmpdir do |root|
      skills_dir = File.join(root, "data", "skills")
      FileUtils.mkdir_p(File.join(skills_dir, "lint"))
      File.write(File.join(skills_dir, "scan.md"), <<~MD)
        ---
        name: scan
        description: scan files and directories
        ---
      MD
      File.write(File.join(skills_dir, "lint", "SKILL.md"), <<~MD)
        ---
        name: lint
        description: lint staged lines
        ---
      MD
      File.write(File.join(root, "data", "patterns.yml"), <<~YAML)
        ---
        skills_registry:
          skills:
            - name: registry_only
              description: registry authority
              triggers: ["registry"]
              body: from registry
      YAML

      skills = Master::CLI::Skills.new(root:)
      loaded = skills.discover!

      assert_equal ["registry_only"], loaded.map { |skill| skill[:name] }
    end
  end

  def test_recently_used_skills_sort_first
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        ---
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
            - name: beta
              description: beta
              triggers: ["beta"]
      YAML

      skills = Master::CLI::Skills.new(root:)
      skills.discover!
      skills.record_used("beta")
      reloaded = Master::CLI::Skills.new(root:)

      assert_equal "beta", reloaded.discover!.first[:name]
    end
  end
  def test_malformed_trigger_does_not_disable_valid_trigger
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: bad
              description: bad trigger
              triggers: ["["]
              body: bad
            - name: good
              description: good trigger
              triggers: ["alpha"]
              body: good
      YAML

      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new

      skills = Master::CLI::Skills.new(root:, event_bus: bus)
      skills.discover!
      matches = skills.trigger_for("alpha")

      assert_equal ["good"], matches.map { |skill| skill[:name] }
      event = bus.events.find { |name, _| name == "skills:trigger_invalid" }
      refute_nil event
      assert_equal "bad", event.last[:skill]
      assert_equal "[", event.last[:trigger]
    end
  end

  def test_trigger_emits_revision
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
              body: alpha body
      YAML

      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new

      skills = Master::CLI::Skills.new(root:, event_bus: bus)
      skills.discover!
      skills.trigger_for("alpha")
      event = bus.events.find { |name, _| name == "skills:triggered" }
      assert_equal "alpha", event.last[:skill]
      assert_match(/\A[0-9a-f]{64}\z/, event.last[:revision])
    end
  end

  def test_execution_contract_changes_skill_revision
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      path = File.join(data_dir, "patterns.yml")
      common = <<~YAML
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
              body: alpha body
              execution_contract:
                schema_version: 1
                version: "1.0.0"
                status: candidate
                risk: low
                required_capabilities: [read]
                laws: [ROBUSTNESS]
                fixtures: [test/test_skills.rb]
      YAML
      File.write(path, common)
      approval_path = File.join(root, "skill_approvals.yml")
      first = Master::CLI::Skills.new(root:, approval_path:).tap(&:discover!).find("alpha")

      File.write(path, common.sub('version: "1.0.0"', 'version: "1.0.1"'))
      second = Master::CLI::Skills.new(root:, approval_path:).tap(&:discover!).find("alpha")

      refute_equal first[:revision], second[:revision]
      assert_equal :candidate, first[:contract].status
      assert_predicate first[:contract], :promotable?
      assert_equal ["ROBUSTNESS"], first[:contract].law_ids
      assert_equal ["test/test_skills.rb"], first[:contract].fixture_refs
      refute_predicate first[:contract], :permitted_for_trigger?
      skills = Master::CLI::Skills.new(root:, approval_path:).tap(&:discover!)
      refute_includes skills.trigger_for("alpha").map { |skill| skill[:name] }, "alpha"
      assert_nil skills.body_for("alpha")
    end
  end

  def test_blocked_skill_contract_prevents_trigger_and_body_injection
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: blocked_skill
              description: blocked
              triggers: ["blocked phrase"]
              body: private skill instructions
              execution_contract:
                schema_version: 1
                version: "1.0.0"
                status: blocked
                risk: high
                required_capabilities: [write]
                laws: [ROBUSTNESS]
                fixtures: [test/test_skills.rb]
      YAML

      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new
      skills = Master::CLI::Skills.new(root:, event_bus: bus)
      skills.discover!

      assert_empty skills.trigger_for("please use blocked phrase")
      assert_nil skills.body_for("blocked_skill")
      assert_equal :blocked, skills.contract_for("blocked_skill")[:status]
      event = bus.events.find { |name, _| name == "skills:contract_refused" }
      refute_nil event
      assert_equal :blocked, event.last[:status]
      refute_includes bus.events.inspect, "private skill instructions"
    end
  end

  def test_invalid_skill_contract_is_quarantined_explicitly
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: malformed
              description: malformed metadata
              triggers: ["quarantined phrase"]
              body: should not inject
              execution_contract:
                version: "not-a-version"
                status: self_approved
                mystery_field: value
      YAML

      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new
      skills = Master::CLI::Skills.new(root:, event_bus: bus)
      skills.discover!

      assert_equal :invalid, skills.contract_for("malformed")[:status]
      assert_empty skills.trigger_for("quarantined phrase")
      assert_nil skills.body_for("malformed")
      assert bus.events.any? { |name, _| name == "skills:contract_invalid" }
    end
  end

  def test_declared_skill_requires_exact_external_revision_approval
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      registry_path = File.join(data_dir, "patterns.yml")
      approval_path = File.join(root, "operator", "skill_approvals.yml")
      registry = <<~YAML
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
              body: alpha body
              execution_contract:
                schema_version: 1
                version: "1.0.0"
                status: candidate
                risk: low
                required_capabilities: [read]
                laws: [ROBUSTNESS]
                fixtures: [test/test_skills.rb]
      YAML
      File.write(registry_path, registry)

      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new
      unapproved = Master::CLI::Skills.new(root:, event_bus: bus, approval_path:)
      skill = unapproved.discover!.fetch(0)
      assert_empty unapproved.trigger_for("alpha")
      assert_nil unapproved.body_for("alpha")
      inspection = unapproved.contract_for("alpha")
      refute inspection[:operator_approved]
      refute inspection[:active_for_trigger]
      assert_equal "revision_not_approved", bus.events.find { |name, _| name == "skills:contract_refused" }.last[:reason]

      FileUtils.mkdir_p(File.dirname(approval_path))
      File.write(approval_path, <<~YAML)
        schema_version: 1
        approvals:
          - name: alpha
            revision: "#{skill[:revision]}"
            approved_by: test-operator
            approved_at: "2026-10-26T12:00:00Z"
      YAML
      approved = Master::CLI::Skills.new(root:, approval_path:).tap(&:discover!)
      assert_equal ["alpha"], approved.trigger_for("alpha").map { |row| row[:name] }
      assert_equal "alpha body", approved.body_for("alpha")
      inspection = approved.contract_for("alpha")
      assert inspection[:operator_approved]
      assert inspection[:active_for_trigger]
      assert_equal "test-operator", inspection.dig(:approval, :approved_by)
      assert_equal "2026-10-26T12:00:00Z", inspection.dig(:approval, :approved_at)
      assert_equal "alpha", approved.contract_inventory.fetch(0)[:name]

      File.write(registry_path, registry.sub("body: alpha body", "body: changed content"))
      changed = Master::CLI::Skills.new(root:, approval_path:).tap(&:discover!)
      refute_equal skill[:revision], changed.find("alpha")[:revision]
      assert_empty changed.trigger_for("alpha"), "a changed revision requires a fresh operator approval"
    end
  end

  def test_invalid_operator_approval_manifest_fails_closed_for_declared_skills
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
              body: alpha body
              execution_contract:
                version: "1.0.0"
                status: candidate
                risk: low
                required_capabilities: [read]
                laws: [ROBUSTNESS]
                fixtures: [test/test_skills.rb]
      YAML
      approval_path = File.join(root, "skill_approvals.yml")
      File.write(approval_path, "schema_version: 9\napprovals: []\n")
      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new

      skills = Master::CLI::Skills.new(root:, event_bus: bus, approval_path:)
      skills.discover!
      assert_empty skills.trigger_for("alpha")
      assert bus.events.any? { |name, _| name == "skills:approval_manifest_invalid" }
    end
  end

  def test_symlinked_operator_approval_manifest_fails_closed
    Dir.mktmpdir do |root|
      data_dir = File.join(root, "data")
      FileUtils.mkdir_p(data_dir)
      File.write(File.join(data_dir, "patterns.yml"), <<~YAML)
        skills_registry:
          skills:
            - name: alpha
              description: alpha
              triggers: ["alpha"]
              body: alpha body
              execution_contract:
                version: "1.0.0"
                status: candidate
                risk: low
                required_capabilities: [read]
                laws: [ROBUSTNESS]
                fixtures: [test/test_skills.rb]
      YAML
      valid_path = File.join(root, "valid-approvals.yml")
      File.write(valid_path, "schema_version: 1\napprovals: []\n")
      link_path = File.join(root, "skill_approvals.yml")
      File.symlink(valid_path, link_path)
      bus = Class.new do
        attr_reader :events
        def initialize = @events = []
        def publish(name, payload = {}) = @events << [name, payload]
      end.new

      skills = Master::CLI::Skills.new(root:, event_bus: bus, approval_path: link_path)
      skills.discover!
      assert_empty skills.trigger_for("alpha")
      assert(bus.events.any? do |name, payload|
        name == "skills:approval_manifest_invalid" && payload[:reason] == "symlink"
      end)
    end
  end

  REPAIR_SKILLS = {
    "codebase-auditor" => ["audit the codebase", "map the codebase"],
    "diagnose" => ["diagnose the failure", "reproduce the bug"],
    "regression-proof" => ["prove the regression", "test catches the bug"],
    "verification-before-completion" => ["verify before claiming", "completion evidence"],
    "independent-code-review" => ["review the full diff", "independent code review"],
  }.freeze

  def test_repair_skills_route_from_plain_requests
    REPAIR_SKILLS.each do |name, requests|
      requests.each do |request|
        assert_includes shipped_skills.trigger_for(request).map { |skill| skill[:name] }, name, request
      end
    end
  end

  def test_repair_skill_bodies_fit_injection_limit_and_keep_evidence_contracts
    REPAIR_SKILLS.each do |name, _requests|
      body = registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body")
      assert_operator body.length, :<=, 4_000, "#{name} is cut by the injection"
    end
    assert_match(/Start read-only/, registry.fetch("skills").find { |s| s["name"] == "codebase-auditor" }.fetch("body"))
    assert_match(/Three unsuccessful repair attempts/, registry.fetch("skills").find { |s| s["name"] == "diagnose" }.fetch("body"))
    assert_match(/fail because the reported defect is present/, registry.fetch("skills").find { |s| s["name"] == "regression-proof" }.fetch("body"))
    assert_match(/NOT_RUN/, registry.fetch("skills").find { |s| s["name"] == "verification-before-completion" }.fetch("body"))
    assert_match(/complete diff against its parent/, registry.fetch("skills").find { |s| s["name"] == "independent-code-review" }.fetch("body"))
  end

  NEW_GUARDRAIL_SKILLS = {
    "simplicity" => [
      "simplify the current diff", "remove unnecessary abstractions", "apply KISS without changing behavior"
    ],
    "likeness-consent" => [
      "check LoRA consent", "prepare my friend's likeness consent for training",
      "why is selfie generation blocked by consent"
    ],
  }.freeze

  def test_simplicity_and_likeness_consent_skills_route_from_plain_requests
    NEW_GUARDRAIL_SKILLS.each do |name, requests|
      requests.each do |request|
        assert_includes shipped_skills.trigger_for(request).map { |skill| skill[:name] }, name, request
      end
    end
  end

  def test_new_guardrail_skills_preserve_repository_and_consent_boundaries
    body = ->(name) { registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body") }
    simplicity = body.call("simplicity")
    consent = body.call("likeness-consent")

    assert_operator simplicity.length, :<=, 4_000
    assert_operator consent.length, :<=, 4_000
    assert_match(/Never bypass a Law, test, consent gate/, simplicity)
    assert_match(/preserve each product's existing brand/i, simplicity)
    assert_match(/actual evidence and exact scope/, consent)
    assert_match(/model_training and model_retention/, consent)
    assert_match(/Publication and distribution each need their own explicit/, consent)
    assert_match(/One blocked person must not block another/, consent)
    assert_match(/human must inspect the evidence content/, consent)
  end

  # /fix is write-enabled by default (operator, 2026-12-03).
  FIX_REPAIRS_BY_DEFAULT = /repair \(the default\).*writes by default on the named governed target/

  MASTER_WORKFLOW_SKILLS = {
    "master-authority-chain" => [
      "check the source authority chain", "who owns this path and its canonical source"
    ],
    "master-law-measurement" => [
      "measure the law and record PASS or INCONCLUSIVE", "prepare the Law × stream × surface assessment"
    ],
    "master-fix-pipeline" => [
      "/fix --mode=repair", "explain the governed fix pipeline and apply gate"
    ],
    "bounded-implementation-planning" => [
      "plan a multi-step implementation", "execute the bounded implementation plan"
    ],
    "skill-authoring-evaluation" => [
      "write a new MASTER skill", "create skill pressure scenarios"
    ],
    "differential-security-review" => [
      "differential security review of the changes", "audit this commit range for vulnerabilities"
    ],
    "security-finding-verification" => [
      "is this vulnerability a false positive", "search for sibling vulnerabilities"
    ],
    "secure-interface-design" => [
      "pit of success review", "review unsafe defaults"
    ],
    "rails-code-review" => [
      "review the Rails diff", "strong-parameters audit"
    ],
  }.freeze

  def test_master_workflow_skills_route_from_plain_requests
    MASTER_WORKFLOW_SKILLS.each do |name, requests|
      requests.each do |request|
        assert_includes shipped_skills.trigger_for(request).map { |skill| skill[:name] }, name, request
      end
    end
  end

  def test_master_workflow_skill_bodies_fit_and_preserve_authority_and_tool_contracts
    body = ->(name) { registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body") }
    MASTER_WORKFLOW_SKILLS.each_key do |name|
      assert_operator body.call(name).length, :<=, 4_000, "#{name} is cut by the injection"
    end

    assert_match(/MASTER\/data\/soul.yml/, body.call("master-authority-chain"))
    assert_match(/MASTER\/data\/laws.yml/, body.call("master-authority-chain"))
    assert_match(/EXTERNAL_RESEARCH_IS_EVIDENCE_NOT_AUTHORITY/, body.call("master-authority-chain"))
    assert_match(FIX_REPAIRS_BY_DEFAULT, body.call("master-fix-pipeline"))
    assert_match(/audit and visual modes remain read-only/i, body.call("master-fix-pipeline"))
    assert_match(/one writer at a time/, body.call("master-fix-pipeline"))
    assert_match(/applicability is neither compliance PASS/i,body.call("master-law-measurement"))
    assert_match(/required gate/, body.call("master-law-measurement"))
    assert_match(/No parallel subagents, competing writers or Git worktrees/, body.call("bounded-implementation-planning"))
    assert_match(/a routing test proves discovery/, body.call("skill-authoring-evaluation"))
    assert_match(/written authorization and exact target/, body.call("differential-security-review"))
    assert_match(/INCONCLUSIVE/, body.call("security-finding-verification"))
    assert_match(/Missing credentials must not silently select a weaker identity/, body.call("secure-interface-design"))
    assert_match(/RAILS\/apps.yml/, body.call("rails-code-review"))
    assert_match(/Do not introduce React, React Native, Expo/, body.call("rails-code-review"))
    assert_match(/depth at a clean seam/, body.call("simplicity"))
  end

  def test_master_workflow_skills_do_not_activate_for_unrelated_personal_writing
    matched = shipped_skills.trigger_for("write an email asking my friend to fix the broken heater")
    refute matched.any? { |skill| MASTER_WORKFLOW_SKILLS.key?(skill[:name]) }
  end

  MATTPOCOCK_SKILL_NAMES = %w[
    grill-me grill-with-docs improve-codebase-architecture tdd setup-matt-pocock-skills
    handoff grilling prototype triage domain-modeling codebase-design teach diagnosing-bugs
    code-review implement ask-matt wayfinder to-spec to-tickets research wizard
    to-questionnaire writing-for-agents git-guardrails-claude-code setup-pre-commit
    writing-beats writing-shape writing-fragments scaffold-exercises wait-what
    migrate-to-shoehorn resolving-merge-conflicts loop-me claude-handoff setup-ts-deep-modules
    implement-spec retro to-prd to-issues writing-great-skills pr diagnose write-a-skill
    zoom-out caveman design-an-interface request-refactor-plan qa ubiquitous-language
    obsidian-vault edit-article chief-of-staff review batch-grill-me decision-mapping
    software-factory
  ].freeze

  MATTPOCOCK_SKILL_ROUTES = {
    "grill-me" => "/grill-me", "grill-with-docs" => "/grill-with-docs",
    "grilling" => "run a grilling session",
    "improve-codebase-architecture" => "/improve-codebase-architecture",
    "tdd" => "/tdd", "diagnosing-bugs" => "/diagnosing-bugs",
    "code-review" => "/code-review", "wayfinder" => "/wayfinder",
    "to-spec" => "/to-spec", "to-tickets" => "/to-tickets",
    "chief-of-staff" => "/chief-of-staff", "software-factory" => "/software-factory",
    "batch-grill-me" => "/batch-grill-me", "to-prd" => "/to-prd",
    "to-issues" => "/to-issues", "obsidian-vault" => "/obsidian-vault"
  }.freeze

  def test_matt_pocock_catalogue_is_complete_and_revision_pinned
    skills = registry.fetch("skills")
    names = skills.map { |skill| skill.fetch("name") }
    assert_equal 115, skills.size
    assert_equal 115, registry.dig("meta", "count")
    assert_equal names.size, names.uniq.size
    assert_empty MATTPOCOCK_SKILL_NAMES - names
    assert_equal 56, registry.dig("meta", "matt_pocock", "skills_sh_listing_count")
    assert_equal "abeeaf95660ba9e8b7c753eb38f441ca707a8823",
                 registry.dig("meta", "matt_pocock", "revision")
    MATTPOCOCK_SKILL_NAMES.each do |name|
      row = skills.find { |skill| skill["name"] == name }
      refute_nil row, name
      refute_empty row.fetch("body"), name
      assert_operator row.fetch("body").length, :<=, 4_000, name
    end
  end

  def test_matt_pocock_routes_cover_key_workflows
    MATTPOCOCK_SKILL_ROUTES.each do |name, prompt|
      assert_includes shipped_skills.trigger_for(prompt).map { |skill| skill[:name] }, name, prompt
    end
  end

  def test_matt_pocock_historical_names_are_aliased_or_explicitly_retired
    body = ->(name) { registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body") }
    {
      "to-prd" => /to-spec/, "to-issues" => /to-tickets/,
      "writing-great-skills" => /writing-for-agents/, "write-a-skill" => /writing-for-agents/,
      "design-an-interface" => /codebase-design/,
      "request-refactor-plan" => /improve-codebase-architecture/, "qa" => /triage/,
      "ubiquitous-language" => /domain-modeling/, "decision-mapping" => /wayfinder/,
      "batch-grill-me" => /grilling/, "diagnose" => /diagnosing-bugs/, "review" => /code-review/
    }.each { |name, replacement| assert_match replacement, body.call(name), name }
    %w[resolving-merge-conflicts zoom-out caveman obsidian-vault edit-article].each do |name|
      assert_match(/retired|removed|personal|no replacement|never meant/i, body.call(name), name)
    end
  end

  def test_matt_pocock_workflows_obey_pub5_boundaries
    body = ->(name) { registry.fetch("skills").find { |skill| skill["name"] == name }.fetch("body") }
    assert_match(/prohibits parallel subagents, parallel implementers, branches and worktrees/,
                 body.call("implement-spec"))
    assert_match(/Ruby or zsh/, body.call("wizard"))
    assert_match(/Do not install Husky/, body.call("setup-pre-commit"))
    assert_match(/Preserve authorized fast-forward pushes to main/, body.call("git-guardrails-claude-code"))
    assert_match(/Do not dispatch subagents, parallel writers or background work/, body.call("chief-of-staff"))
    assert_match(/Do not create GLOSSARY.md/, body.call("grill-with-docs"))
    assert_match(/Do not launch background agents or create a research Markdown file/, body.call("research"))
  end

end

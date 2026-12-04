# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require_relative "../lib/fix/visual_custody"
require_relative "../checks/support/geometry_probe"

class TestVisualCustody < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def surface
    Deploy::GeometryProbe::Surface.new(
      app: "brgen",
      label: "messenger",
      host: "messenger.brgen.no",
      path: "/",
      viewport: "desktop",
      width: 1440,
      height: 900,
      snapshot: true,
      port: nil,
      profile: nil,
    )
  end

  def capture(payload, on: surface)
    { surface: on, payload: }
  end

  def raw_payload
    data = baseline
    {
      "title" => data["title"],
      "vw" => data.fetch("viewport").fetch(0),
      "vh" => data.fetch("viewport").fetch(1),
      "scroll_width" => data["scroll_width"],
      "client_width" => data.fetch("viewport").fetch(0),
      "h1_count" => data["h1_count"],
      "landmarks" => data["landmarks"],
      "first_screen" => data["first_screen"],
      "elements" => data.fetch("elements").map do |element|
        # The snapshot keeps neither visibility nor role: distill() dropped them
        # when it wrote the baseline and reads them back from the probe. A
        # generic role stands in for the one the probe reports on elements that
        # are not structural tags, which distill keeps only by role.
        element.merge("visible" => true, "onscreen" => true, "role" => "generic")
      end,
      "status" => 200,
      "composition" => { "state" => "resting" },
    }
  end

  def baseline
    check = Deploy::LayoutSnapshotCheck.new
    check.baselines.read(check.baseline_reference(surface))
  end

  def test_equivalent_routes_share_one_baseline_without_skipping_either_surface
    previous = ENV.delete("CHECK_SURFACES")
    surfaces = Deploy::GeometryProbe.surfaces
    check = Deploy::LayoutSnapshotCheck.new
    aliases = {
      "bsdports/ports_index/mobile" => "bsdports/home/mobile",
      "bsdports/ports_index/desktop" => "bsdports/home/desktop",
      "brgen/conversations/desktop" => "brgen/messenger/desktop",
    }

    aliases.each do |alias_id, canonical_id|
      assert_baseline_alias(check, surfaces, alias_id:, canonical_id:)
    end
  ensure
    ENV["CHECK_SURFACES"] = previous unless previous.nil?
  end

  def assert_baseline_alias(check, surfaces, alias_id:, canonical_id:)
    aliased = surfaces.find { |row| row.id == alias_id }
    canonical = surfaces.find { |row| row.id == canonical_id }
    refute_nil aliased, "missing independently measured alias surface #{alias_id}"
    refute_nil canonical, "missing canonical surface #{canonical_id}"

    reference = check.baseline_reference(canonical)
    assert_equal reference, check.baseline_reference(aliased)
    assert check.baselines.read(reference), "canonical baseline missing: #{canonical_id}"
  end

  def test_retired_alias_files_are_absent
    %w[
      bsdports-ports_index-mobile.json
      bsdports-ports_index-desktop.json
      brgen-conversations-desktop.json
    ].each do |name|
      refute File.exist?(File.join(ROOT, "checks", "data", "layout_snapshots", name)),
             "duplicate snapshot survived canonicalization: #{name}"
    end
  end

  def test_catalog_updates_preserve_distinct_surfaces_in_the_same_file
    with_layout_catalog do |store, left, right|
      changes = { left => change("left", "new left"), right => change("right", "new right") }
      store.with_write_lock { store.write(changes) }

      assert_equal({ "title" => "new left" }, store.read(left))
      assert_equal({ "title" => "new right" }, store.read(right))
      assert_equal left.path, right.path
      refute_equal left, right
    end
  end

  def test_conflicting_aliases_withhold_updates_to_the_catalog
    Dir.mktmpdir do |directory|
      store = Deploy::LayoutBaselines.new(directory:)
      check = Deploy::LayoutSnapshotCheck.new(baselines: store)
      result = record_layout_check(check, conflicting_alias_rows)

      refute result.ok?
      assert_match(/for shared baseline/, result.failures.first.to_s)
      refute File.exist?(check.baseline_reference(surface).path)
    end
  end

  def conflicting_alias_rows
    aliased = surface.dup.tap { |row| row.label = "conversations" }
    payload = raw_payload
    [[surface, payload], [aliased, payload.merge("title" => "Different title")]]
  end

  def record_layout_check(check, rows)
    collect = ->(_surfaces, &receive) { rows.each { |surface, payload| receive.call(surface, payload) } }
    Deploy::LayoutSnapshotCheck.stub(:update?, true) do
      check.stub(:reachable_surfaces, rows.map(&:first)) do
        Deploy::GeometryProbe.stub(:each_payload, collect) { check.run }
      end
    end
  end

  def test_stale_entry_refuses_the_entire_catalog_update
    with_layout_catalog do |store, left, right|
      changes = { left => change("left", "new left"), right => change("stale", "new right") }
      before = File.binread(left.path)

      assert_raises(IOError) { store.with_write_lock { store.write(changes) } }
      assert_equal before, File.binread(left.path)
    end
  end

  def test_failed_transaction_observation_restores_the_catalog_bytes
    with_layout_catalog do |store, left, _right|
      before = File.binread(left.path)

      assert_raises(IOError) do
        store.with_write_lock do
          store.write(left => change("left", "new left")) { raise IOError, "observation failed" }
        end
      end
      assert_equal before, File.binread(left.path)
    end
  end

  def test_existing_individual_snapshot_remains_readable_and_writable
    Dir.mktmpdir do |directory|
      store = Deploy::LayoutBaselines.new(directory:)
      previous = File.join(directory, "brgen-core-mobile.json")
      File.write(previous, JSON.generate("title" => "first"))
      reference = store.reference("brgen/core/mobile")

      assert_equal previous, reference.path
      assert_equal({ "title" => "first" }, store.read(reference))
      store.with_write_lock { store.write(reference => change("first", "second")) }
      assert_equal({ "title" => "second" }, JSON.parse(File.read(previous)))
    end
  end

  def with_layout_catalog
    Dir.mktmpdir do |directory|
      store = Deploy::LayoutBaselines.new(directory:)
      left = store.reference("brgen/core/mobile")
      right = store.reference("brgen/messenger/mobile")
      store.with_write_lock { store.write(left => change(nil, "left"), right => change(nil, "right")) }
      yield store, left, right
    end
  end

  def change(before, after)
    Deploy::LayoutBaselines::Change.new(before && { "title" => before }, { "title" => after })
  end

  def test_matching_snapshot_is_preserved
    payload = raw_payload
    custody = Master::Fix::VisualCustody.new(root: ROOT, surfaces: [surface])

    result = custody.preflight!([capture(payload)])

    assert result.ok?, (result.message unless result.ok?)
  end

  def test_one_pixel_beyond_snapshot_tolerance_is_blocked
    payload = raw_payload
    payload["elements"] = payload["elements"].map do |element|
      next element unless element["key"] == "#main-content"

      element.merge("rect" => element.fetch("rect").merge("x" => element.fetch("rect").fetch("x") + 3))
    end
    custody = Master::Fix::VisualCustody.new(root: ROOT, surfaces: [surface])

    result = custody.preflight!([capture(payload)])

    refute result.ok?
    assert_includes result.message, "visual custody"
    assert_includes result.message, "nudge: #main-content: x 0->3"
  end

  def test_missing_baseline_is_inconclusive_not_clean
    other_surface = surface.dup.tap { |row| row.label = "does-not-exist" }
    payload = raw_payload
    custody = Master::Fix::VisualCustody.new(root: ROOT, surfaces: [other_surface])

    result = custody.preflight!([capture(payload, on: other_surface)])

    refute result.ok?
    assert_equal :inconclusive, result.category
    assert_includes result.message, "missing committed baseline"
  end
end

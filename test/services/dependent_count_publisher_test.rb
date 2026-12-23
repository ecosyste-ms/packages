require "test_helper"

class DependentCountPublisherTest < ActiveSupport::TestCase
  def package(eco, count)
    registry = Registry.create!(name: "#{eco}.example", url: "https://#{eco}.example", ecosystem: eco)
    registry.packages.create!(name: "example", ecosystem: eco, dependent_packages_count: count)
  end

  def run_counts(first, last, **options)
    DependentCountPublisher.new.run(first.id, last.id, **options)
  end

  def stub_counts(rows, *generations)
    ClickhouseDependents.stubs(:query).with(regexp_matches(/system.tables/))
                         .returns(*generations.map { |uuid| [{ "uuid" => uuid }] })
    ClickhouseDependents.stubs(:query).with(regexp_matches(/SELECT target AS id, registry_id, historical FROM serving/), anything)
                         .returns(rows.map { |pkg, count| { "id" => pkg.id.to_s, "registry_id" => pkg.registry_id, "historical" => count.to_s } })
  end

  test "dry run and replay distinguish missing counts, zero and registry-specific counts" do
    first = package("npm", 0)
    reset = package("go", 12)
    missing = package("gem", 99)
    distro_packages = %w[Alpine Conda postmarketOS].map { |eco| package(eco, 1) }
    stub_counts([[first, 501], [reset, 0]] + distro_packages.map { |pkg| [pkg, 20] }, "generation")

    report = run_counts(first, distro_packages.last)
    assert_equal 1, report[:groups]["eligible"][:missing]
    assert_equal 1, report[:groups]["eligible"][:reached_500]
    assert_equal 1, report[:groups]["eligible"][:resets]
    assert_equal 4, report[:groups]["eligible"][:increases]
    assert_equal [0, 12], [first.reload.dependent_packages_count, reset.reload.dependent_packages_count]

    assert_equal 5, run_counts(first, distro_packages.last, apply: report[:serving_uuid])[:written]
    assert_equal [501, 0, 99, 20, 20, 20], [first, reset, missing, *distro_packages].map { |pkg| pkg.reload.dependent_packages_count }
    assert_equal 0, run_counts(first, distro_packages.last, apply: "generation")[:written]
  end

  test "a refresh during comparison prevents publication" do
    pkg = package("npm", 8)
    stub_counts([[pkg, 12]], "before", "after")
    assert_raises(RuntimeError) { run_counts(pkg, pkg, apply: "before") }
    assert_equal 8, pkg.reload.dependent_packages_count
  end

  test "concurrent count changes are preserved" do
    pkg = package("npm", 8)
    publisher = DependentCountPublisher.new
    publisher.stubs(:serving_uuid).returns("generation")
    ClickhouseDependents.expects(:query).with do |sql, params|
      pkg.update_column(:dependent_packages_count, 11)
      true
    end.returns([{ "id" => pkg.id, "registry_id" => pkg.registry_id, "historical" => 17 }])
    assert_equal 1, publisher.run(pkg.id, pkg.id, apply: "generation")[:conflicts]
    assert_equal 11, pkg.reload.dependent_packages_count
  end
end

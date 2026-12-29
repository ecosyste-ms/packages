class DependentPackageRequirements
  def initialize(target)
    @target = target
  end

  def for_page(packages, kind: nil)
    releases = packages.filter_map do |package|
      [package.id, package.latest_release_number] if package.latest_release_number.present?
    end
    return {} if releases.empty?

    versions = Version.where([:package_id, :number] => releases)
    scope = Dependency.joins(:version).merge(versions)
    scope = scope.where(kind: kind) if kind.present?
    # ClickHouse also resolves missing and cross-registry links by name.
    scope = scope.left_joins(:package).where(
      "dependencies.package_id = ? OR packages.registry_id IS DISTINCT FROM ?", @target.id, @target.registry_id
    )
    rows = scope.order(:id).pluck("versions.package_id", :package_id, :ecosystem, :package_name, :requirements, :kind, :optional)
    rows.each_with_object({}) do |(source, linked, ecosystem, name, requirement, type, optional), result|
      next unless linked == @target.id || matches_name?(ecosystem, name)

      (result[source] ||= []) << { requirements: requirement, kind: type, optional: optional }
    end
  end

  def matches_name?(ecosystem, name)
    return false unless name.present? && ecosystem&.casecmp?(@target.ecosystem)
    return true if name == @target.name

    case ecosystem.downcase
    when "pypi"
      base = name[PypiExtraLinks::DECLARATION, 1] || name
      base.downcase.gsub(/[-_.]+/, "-") == @target.name.downcase.gsub(/[-_.]+/, "-")
    when "cocoapods"
      Ecosystem::Cocoapods.normalized_package_name(name) == @target.name
    when "swiftpm"
      Ecosystem::Swiftpm.normalized_package_name(name) == @target.name.downcase
    else
      false
    end
  end
end

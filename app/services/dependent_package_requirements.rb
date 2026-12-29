class DependentPackageRequirements
  PYPI_NAME = '[a-z0-9]([a-z0-9._-]*[a-z0-9])?'
  PYPI_EXTRAS = "^#{PYPI_NAME}\\[#{PYPI_NAME}(,#{PYPI_NAME})*\\]$"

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
    foreign_source_ids = packages.filter_map { |package| package.id if package.registry_id != @target.registry_id }
    scope = matching_declarations(scope, foreign_source_ids)
    rows = scope.order(:id).pluck("versions.package_id", :requirements, :kind, :optional)
    rows.each_with_object({}) do |(source, requirement, type, optional), result|
      (result[source] ||= []) << { requirements: requirement, kind: type, optional: optional }
    end
  end

  def matching_declarations(scope, foreign_source_ids)
    ecosystem = @target.ecosystem.to_s.downcase
    binds = { target: @target.id, registry: @target.registry_id, name: @target.name, ecosystem: ecosystem }
    requested = "dependencies.package_name"
    if ecosystem == "pypi"
      binds[:extras] = PYPI_EXTRAS
      requested = <<~SQL.squish
        CASE WHEN dependencies.package_name ~* :extras THEN split_part(dependencies.package_name, '[', 1)
             ELSE dependencies.package_name END
      SQL
      scope = scope.where("versions.package_id <> :target OR dependencies.package_name !~* :extras", binds)
    end
    # Match the rebuild's precedence: same-registry link, exact spelling, then unique alias.
    spelling = "#{requested} = :name"
    if (fallback = alias_match(ecosystem, requested, binds))
      spelling = <<~SQL
        #{spelling} OR (#{fallback} AND NOT EXISTS (
          SELECT 1 FROM packages exact WHERE exact.registry_id = :registry AND exact.name = #{requested}
        ))
      SQL
    end
    fallback_scope = scope.where.not(versions: { package_id: foreign_source_ids })
    by_name = fallback_scope.where(<<~SQL, binds)
      lower(dependencies.ecosystem) = :ecosystem AND (#{spelling})
      AND NOT EXISTS (
        SELECT 1 FROM packages linked WHERE linked.id = dependencies.package_id AND linked.registry_id = :registry
      )
    SQL
    scope.where(package_id: @target.id).or(by_name)
  end

  def alias_match(ecosystem, requested, binds)
    case ecosystem
    when "pypi"
      canonical = @target.name.downcase.gsub(/[-_.]+/, "-")
      match = "regexp_replace(lower(#{requested}), '[-_.]+', '-', 'g') = :canonical"
    when "swiftpm"
      canonical = Ecosystem::Swiftpm.normalized_package_name(@target.name)
      return unless canonical

      match = "lower(#{requested}) = :canonical"
    when "cocoapods"
      return "split_part(#{requested}, '/', 1) = :name"
    else
      return
    end

    binds[:canonical] = canonical
    return match if canonical == @target.name

    other = "lower(name) = :canonical"
    if ecosystem == "pypi" && canonical.include?("-")
      # Use the lower(name) index even for packages without normalized metadata.
      prefix = canonical.partition("-").first
      binds.merge!(dash: "#{prefix}-%", dot: "#{prefix}.%", underscore: "#{prefix}\\_%")
      other = <<~SQL
        (lower(name) LIKE :dash OR lower(name) LIKE :dot OR lower(name) LIKE :underscore)
        AND regexp_replace(lower(name), '[-_.]+', '-', 'g') = :canonical
      SQL
    end
    "#{match} AND NOT EXISTS (SELECT 1 FROM packages WHERE registry_id = :registry AND id <> :target AND #{other})"
  end
end

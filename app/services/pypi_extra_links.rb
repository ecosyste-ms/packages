class PypiExtraLinks
  IDENTIFIER = Ecosystem::Pypi::PEP_508_NAME_REGEX
  DECLARATION = /\A(#{IDENTIFIER})\[#{IDENTIFIER}(?:,#{IDENTIFIER})*\]\z/

  def self.resolve(registry_id, names)
    bases = {}
    names.uniq.each do |name|
      next unless name&.include?('[')
      base = name[DECLARATION, 1]
      bases[name] = base if base
    end
    return {} if bases.empty?

    normalized = bases.transform_values { |base| base.downcase.gsub(/[-_.]+/, '-') }
    packages = Package.where(registry_id: registry_id)
    exact = packages.where(name: (bases.values + normalized.values).uniq).pluck(:name, :id).to_h
    links = {}
    bases.each do |name, base|
      id = exact[base] || exact[normalized[name]]
      links[name] = id if id
    end

    missing = normalized.except(*links.keys)
    return links if missing.empty?

    aliases = packages.where("metadata->>'normalized_name' IN (?)", missing.values.uniq)
                      .pluck(Arel.sql("metadata->>'normalized_name'"), :id).group_by(&:first)
    missing.each do |name, key|
      matches = aliases[key]
      links[name] = matches.first.last if matches&.one?
    end
    links
  end

  def self.assign(registry_id, rows)
    links = resolve(registry_id, rows.pluck(:package_name))
    return if links.empty?

    # insert_all requires the same keys even for declarations without extras.
    rows.each { |row| row[:package_id] ||= links[row[:package_name]] }
  end

  def self.backfill(ids, apply: false)
    # The mirror supplies candidate IDs only. Recheck ownership and names in PostgreSQL.
    scope = Dependency.without_package.where(id: ids).joins(version: { package: :registry })
                      .where("lower(dependencies.ecosystem) = 'pypi' AND lower(registries.ecosystem) = 'pypi'")
                      .order('dependencies.id')
    Dependency.transaction do
      scope = scope.lock('FOR UPDATE OF dependencies') if apply
      rows = scope.pluck('dependencies.id', 'dependencies.package_name', 'packages.registry_id')
      links = {}
      rows.group_by(&:last).each do |registry_id, group|
        targets = resolve(registry_id, group.map(&:second))
        group.each { |id, name, _| links[id] = targets[name] if targets.key?(name) }
      end
      updated = 0
      if apply && links.any?
        cases = links.map { |id, target| "WHEN #{Integer(id)} THEN #{Integer(target)}" }.join(' ')
        updated = Dependency.without_package.where(id: links.keys).update_all("package_id = CASE id #{cases} END")
      end
      { matched: links.size, updated: updated }
    end
  end
end

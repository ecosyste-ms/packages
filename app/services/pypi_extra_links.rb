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
    resolve_bases(registry_id, bases)
  end

  def self.resolve_bases(registry_id, bases)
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

  def self.assign(package, rows)
    links = resolve(package.registry_id, rows.pluck(:package_name))
    links.delete_if { |_, id| id == package.id }
    return if links.empty?

    # insert_all requires the same keys even for declarations without extras.
    rows.each { |row| row[:package_id] ||= links[row[:package_name]] }
  end

  def self.mirror_ids
    return enum_for(__method__) unless block_given?

    high = mirror_query("SELECT max(id) FROM peerdb.dependencies") { |file| Integer(file.read.strip, 10) }
    query = Rails.root.join("lib/dependents/pypi_extra_ids.sql").read
    range_size = 260_000_000
    1.step(high, range_size) do |first|
      last = [first + range_size - 1, high].min
      mirror_query("#{query} AND id BETWEEN #{first} AND #{last} ORDER BY id") do |file|
        file.each_line { |line| yield Integer(line.strip, 10) }
      end
    end
  end

  def self.mirror_query(sql)
    uri = URI(ENV.fetch("CLICKHOUSE_URL"))
    uri.query = URI.encode_www_form(readonly: 1, wait_end_of_query: 1)
    request = Net::HTTP::Post.new(uri)
    request.basic_auth(ENV.fetch("PYPI_REPAIR_CLICKHOUSE_USER"), ENV.fetch("PYPI_REPAIR_CLICKHOUSE_PASSWORD"))
    request.body = "#{sql} FORMAT TSV"
    # Finish the mirror read before throttling PostgreSQL writes.
    Tempfile.create("pypi-extra-ids", anonymous: true) do |ids|
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 600) do |http|
        http.request(request) do |response|
          response.value
          response.response_byte_limit = BoundedArchive::MAX_STREAM_BYTES
          response.read_body { |chunk| ids.write(chunk) }
        end
      end
      ids.rewind
      yield ids
    end
  end

  def self.matches(ids, lock: false)
    # The mirror supplies candidate IDs only. Recheck ownership and names in PostgreSQL.
    scope = Dependency.without_package.where(id: ids).joins(version: { package: :registry })
                      .where("lower(dependencies.ecosystem) = 'pypi' AND lower(registries.ecosystem) = 'pypi'")
                      .order('dependencies.id')
    scope = scope.lock('FOR UPDATE OF dependencies') if lock
    rows = scope.pluck('dependencies.id', 'dependencies.package_name', 'versions.package_id', 'packages.registry_id')
    links = {}
    rows.group_by(&:last).each do |registry_id, group|
      targets = resolve(registry_id, group.map(&:second))
      group.each do |id, name, source_id, _|
        target = targets[name]
        links[id] = target if target && target != source_id
      end
    end
    links
  end

  def self.backfill(ids, apply: false)
    candidates = matches(ids)
    return { matched: candidates.size, updated: 0 } unless apply && candidates.any?

    Dependency.transaction do
      links = matches(candidates.keys, lock: true).select { |id, target| candidates[id] == target }
      updated = 0
      if links.any?
        cases = links.map { |id, target| "WHEN #{Integer(id)} THEN #{Integer(target)}" }.join(' ')
        updated = Dependency.without_package.where(id: links.keys).update_all("package_id = CASE id #{cases} END")
      end
      { matched: links.size, updated: updated }
    end
  end
end

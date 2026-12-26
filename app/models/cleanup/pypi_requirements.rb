module Cleanup
  class PypiRequirements
    OPERATOR = /(?:===|==|!=|~=|<=|>=|<|>)/
    CLAUSE = /#{OPERATOR}[A-Za-z0-9*+!._-]+/
    SPECIFIER = /\A#{CLAUSE}(?:,#{CLAUSE})*\z/

    def self.run(version_id, apply: false)
      version = Version.includes(package: :registry).find_by(id: version_id)
      package = version&.package
      registry = package&.registry
      return { status: 'outside_pypi' } unless registry&.ecosystem&.casecmp?('pypi') && registry.url == 'https://pypi.org'

      candidates = version.dependencies.without_package.where(requirements: '*', optional: false)
                          .where("lower(ecosystem) = 'pypi' AND package_name ~ '[<>=!~]'").to_a
      return { status: 'no_candidates' } if candidates.empty?

      parser = registry.ecosystem_instance
      info = parser.fetch_version(package.name, version.number)&.dig('info')
      unless info && info['version'] == version.number && info['name']&.casecmp?(package.name) &&
             info['requires_dist'].is_a?(Array) && info['requires_dist'].all?(String)
        return { status: 'unverified_release', candidates: candidates.size }
      end

      changes = corrections(parser, candidates, info['requires_dist'])
      bases = changes.values.to_h { |row| [row[:package_name], row[:package_name].split('[').first] }
      targets = PypiExtraLinks.resolve_bases(registry.id, bases)
      changes.each_value do |row|
        target = targets[row[:package_name]]
        row[:package_id] = target if target && target != package.id
      end
      updated = apply && changes.any? ? write(version, changes) : 0
      { status: 'verified', candidates: candidates.size, matched: changes.size, updated: updated }
    end

    def self.corrections(parser, candidates, declarations)
      # Older imports removed quotes, spaces and extra== from markers.
      sources = declarations.group_by do |raw|
        spec, marker = raw.split(';', 2)
        [spec.strip, marker.presence&.delete(%q{ '"})&.gsub('extra==', '') || 'runtime']
      end
      changes = {}
      candidates.group_by { |dep| [dep.package_name, dep.kind] }.each do |key, rows|
        matches = sources[key]
        next unless rows.one? && matches&.one? && matches.first.count(';') <= 1

        row = parser.dependency_metadata(matches.first)
        next unless SPECIFIER.match?(row[:requirements])
        next unless row[:package_name] + row[:requirements] == key.first

        changes[rows.first] = row.except(:ecosystem)
      end
      changes
    end

    def self.write(version, changes)
      Version.transaction do
        identity = version.attributes.slice('id', 'package_id', 'number')
        locked = Version.lock.find_by(identity)
        next 0 unless locked
        updated = 0
        changes.each do |dep, fields|
          original = dep.attributes.slice('id', 'version_id', 'package_id', 'package_name', 'requirements', 'kind', 'optional', 'ecosystem')
          updated += Dependency.where(original).update_all(fields)
        end
        locked.touch if updated.positive?
        updated
      end
    end
  end
end

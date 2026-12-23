class DistroLifecycleSync
  def call
    errors = {}
    sync_read_only_registries(errors)
    checker = DistroReleaseChecker.new
    DistroReleaseChecker.tracked_releases.each_key do |ecosystem|
      registries = Registry.where('LOWER(ecosystem) = ?', ecosystem).where.not(version: nil)
      rolling, numbered = registries.partition { |registry| DistroReleaseChecker::ROLLING.include?(registry.version) }
      rolling.each { |registry| store(registry, 'config/distro_releases.yml', rolling: true) }
      next if numbered.empty?

      releases = checker.published_releases(ecosystem).index_by { |release| release.fetch('name') }
      source = DistroReleaseChecker.feed_url(ecosystem)
      Registry.transaction do
        numbered.each do |registry|
          # FreeBSD point releases have shorter support windows than their major branch.
          name = checker.version(ecosystem, registry.version).to_s
          store(registry, source, rolling: false, release: releases[name])
        end
      end
    rescue StandardError => e
      errors[ecosystem] = e.message
    end
    errors
  end

  def read_only_entries
    entries = YAML.safe_load_file(Rails.root.join('config/read_only_registries.yml'))
    raise 'Expected a registry mapping' unless entries.is_a?(Hash)

    entries.each do |name, entry|
      raise 'Invalid registry name' unless name.is_a?(String) && name.present? && name == name.strip
      raise "Invalid advisory for #{name}" unless entry.is_a?(Hash)
      raise "Missing source for #{name}" unless entry['source'].is_a?(String) && entry['source'].present?
      raise "Invalid replacement for #{name}" if entry.key?('replacement') && !entry['replacement'].is_a?(String)

      Time.iso8601(entry.fetch('checked_at'))
    end
    entries.transform_keys(&:downcase)
  end

  def sync_read_only_registries(errors)
    entries = read_only_entries
    configured = Registry.where('LOWER(name) IN (?)', entries.keys)
    published = Registry.where("metadata -> 'lifecycle' ->> 'status' = 'read_only'")
    configured.or(published).each do |registry|
      registry.with_lock do
        metadata = registry.metadata.to_h
        if (entry = entries[registry.name.downcase])
          snapshot = entry.slice('source', 'checked_at', 'replacement').merge(
            'status' => 'read_only', 'rolling' => false, 'release_date' => nil,
            'support_end' => nil, 'extended_support_end' => nil
          )
          registry.update!(metadata: metadata.merge('lifecycle' => snapshot))
        elsif metadata.dig('lifecycle', 'status') == 'read_only'
          registry.update!(metadata: metadata.except('lifecycle'))
        end
      end
    rescue StandardError => e
      errors[registry.name] = e.message
    end
  rescue StandardError => e
    errors['read_only_registries'] = e.message
  end

  def store(registry, source, rolling:, release: nil)
    snapshot = {
      rolling: rolling, source: source, checked_at: Time.current.utc.iso8601,
      release_date: release&.fetch('releaseDate'),
      support_end: date(release&.fetch('eolFrom', nil)),
      extended_support_end: date(release&.fetch('eoesFrom', nil))
    }
    registry.with_lock do
      metadata = registry.metadata.to_h
      if !rolling && !release
        previous = metadata['lifecycle']
        next if previous&.key?('missing_since')

        warn "No release for #{registry.name} in #{source}"
        snapshot = (previous || snapshot).merge('missing_since' => snapshot[:checked_at])
      end

      registry.update!(metadata: metadata.merge('lifecycle' => snapshot))
    end
  end

  def date(value)
    Date.iso8601(value).iso8601 unless value.nil?
  end
end

class DistroLifecycleSync
  RPM_PRODUCTS = {
    'amazonlinux' => 'amazon-linux', 'opensuse' => 'opensuse',
    'mageia' => 'mageia', 'openmandriva' => 'openmandriva', 'openeuler' => :manual,
    'fedora' => 'fedora', 'centos' => 'centos-stream', 'almalinux' => 'almalinux',
    'rocky' => 'rocky-linux', 'ubi' => 'rhel', 'epel' => 'rhel'
  }.freeze
  DEB_PRODUCTS = {
    'devuan' => 'devuan', 'kali' => 'kali',
    'raspbian' => :manual, 'pureos' => :manual, 'parrot' => :manual
  }.freeze

  def call
    errors = {}
    tracked = DistroReleaseChecker.tracked_releases.keys + %w[rpm deb]
    groups = Registry.where('LOWER(ecosystem) IN (?)', tracked).where.not(version: nil).group_by do |registry|
      ecosystem = registry.ecosystem.downcase
      next ecosystem unless %w[rpm deb].include?(ecosystem)

      products = ecosystem == 'rpm' ? RPM_PRODUCTS : DEB_PRODUCTS
      products[registry.metadata['distro'].to_s.downcase] if registry.metadata.is_a?(Hash)
    end
    Array(groups.delete(nil)).each do |registry|
      errors["#{registry.ecosystem.downcase}/#{registry.name}"] = 'Missing or unmapped distribution'
    end
    sync_read_only_registries(errors, groups.values.flatten.map(&:id))
    sync_manual_releases(groups.delete(:manual), errors)
    checker = DistroReleaseChecker.new
    groups.each do |ecosystem, registries|
      rolling, numbered = registries.partition { |registry| DistroReleaseChecker::ROLLING.include?(registry.version) }
      rolling.each do |registry|
        family = registry.ecosystem.downcase
        source = %w[deb rpm].include?(family) ? "config/#{family}.yml" : 'config/distro_releases.yml'
        store(registry, source, rolling: true)
      end
      next if numbered.empty?

      releases = checker.published_releases(ecosystem).index_by { |release| release.fetch('name') }
      source = DistroReleaseChecker.feed_url(ecosystem)
      Registry.transaction do
        numbered.each do |registry|
          # FreeBSD point releases have shorter support windows than their major branch.
          name = checker.version(ecosystem, registry.version).to_s
          release = releases[name]
          # UBI and EPEL follow RHEL maintenance, without its launch date or extended support.
          release = release.merge('releaseDate' => nil, 'eoesFrom' => nil) if release && ecosystem == 'rhel'
          store(registry, source, rolling: false, release: release)
        end
      end
    rescue StandardError => e
      errors[ecosystem] = e.message
    end
    errors
  end

  def sync_manual_releases(registries, errors)
    return if registries.blank?

    entries = manual_entries
    registries.each do |registry|
      key = "#{registry.metadata.fetch('distro').downcase}-#{registry.version}"
      entry = entries.fetch(key)
      raise "Expected a mapping for #{key}" unless entry.is_a?(Hash)
      unknown = entry.keys - %w[source checked_at release_date support_end]
      raise "Unknown fields for #{key}: #{unknown.join(', ')}" if unknown.any?
      raise "Missing source for #{key}" unless entry['source'].is_a?(String) && entry['source'].present?

      checked_at = DateTime.rfc3339(entry.fetch('checked_at'))
      raise "Future verification time for #{key}" if checked_at > Time.current

      released = date(entry['release_date'])
      support_end = date(entry['support_end'])
      raise "Future release for #{key}" if released && released > Date.current.iso8601
      raise "Support ends before release for #{key}" if released && support_end && support_end < released

      release = { 'releaseDate' => released, 'eolFrom' => support_end }
      store(registry, entry.fetch('source'), rolling: false, release: release, checked_at: checked_at)
    rescue StandardError => e
      errors["distro_lifecycles/#{registry.name}"] = e.message
    end
  rescue StandardError => e
    errors['distro_lifecycles'] = e.message
  end

  def manual_entries
    yaml = Rails.root.join('config/distro_lifecycles.yml').read
    entries = YAML.safe_load(yaml)
    raise 'Expected a distribution mapping' unless entries.is_a?(Hash)

    # The loaded hash has already lost duplicate keys.
    root = YAML.parse(yaml).root
    reject_duplicate_keys(root, 'distributions')
    root.children.each_slice(2) do |key, entry|
      reject_duplicate_keys(entry, key.value) if entry.mapping?
    end
    entries
  end

  def reject_duplicate_keys(mapping, label)
    keys = mapping.children.each_slice(2).map { |key, _| key.value }
    raise "Duplicate key in #{label}" unless keys.uniq.size == keys.size
  end

  def read_only_entries
    yaml = Rails.root.join('config/read_only_registries.yml').read
    entries = YAML.safe_load(yaml)
    raise 'Expected a registry mapping' unless entries.is_a?(Hash)

    # YAML loading silently keeps the last value for repeated keys.
    names = YAML.parse(yaml).root.children.each_slice(2).map { |key, _| key.value.downcase }
    raise 'Duplicate registry name' unless names.uniq.size == names.size

    entries.each do |name, entry|
      raise 'Invalid registry name' unless name.is_a?(String) && name.present? && name == name.strip
      raise "Invalid advisory for #{name}" unless entry.is_a?(Hash)
      unknown = entry.keys - %w[source checked_at replacement]
      raise "Unknown fields for #{name}: #{unknown.join(', ')}" if unknown.any?
      raise "Missing source for #{name}" unless entry['source'].is_a?(String) && entry['source'].present?
      if entry.key?('replacement') && !(entry['replacement'].is_a?(String) && entry['replacement'].present?)
        raise "Invalid replacement for #{name}"
      end

      checked_at = DateTime.rfc3339(entry.fetch('checked_at'))
      raise "Future verification time for #{name}" if checked_at > Time.current
    end
    entries.transform_keys(&:downcase)
  end

  def sync_read_only_registries(errors, managed_ids)
    entries = read_only_entries
    configured = Registry.where('LOWER(name) IN (?)', entries.keys)
    conflict = configured.where(id: managed_ids).pick(:name)
    raise "Distribution feed already manages #{conflict}" if conflict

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
      errors["read_only_registries/#{registry.name}"] = e.message
    end
  rescue StandardError => e
    errors['read_only_registries'] = e.message
  end

  def store(registry, source, rolling:, release: nil, checked_at: Time.current)
    snapshot = {
      rolling: rolling, source: source, checked_at: checked_at.to_time.utc.iso8601,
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

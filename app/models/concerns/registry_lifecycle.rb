module RegistryLifecycle
  extend ActiveSupport::Concern

  READ_ONLY_NAMES = DistroLifecycleSync.new.read_only_entries.keys.freeze
  ARCHIVED_RELEASES = DistroReleaseChecker.tracked_releases.filter_map do |ecosystem, releases|
    next unless releases.is_a?(Hash)

    versions = releases.select { |_, entry| entry.is_a?(Hash) && entry['archived'] }.keys
    [ecosystem.downcase, versions] if versions.any?
  end.to_h.freeze

  included do
    scope :supports_scheduled_sync, -> {
      excluded = Ecosystem::Base.list.reject(&:scheduled_sync?).map(&:lowercase_name)
      where.not('LOWER(registries.ecosystem) IN (?)', excluded)
    }

    scope :frequently_synced, -> {
      eligible = supports_scheduled_sync
        .where("registries.metadata -> 'lifecycle' ->> 'status' IS DISTINCT FROM 'read_only'")
      eligible = eligible.where.not('LOWER(registries.name) IN (?)', READ_ONLY_NAMES) if READ_ONLY_NAMES.any?
      ARCHIVED_RELEASES.each do |ecosystem, versions|
        eligible = eligible.where.not("LOWER(registries.ecosystem) = ? AND COALESCE(registries.version, '') IN (?)", ecosystem, versions)
      end
      eligible
    }
  end

  def read_only?
    READ_ONLY_NAMES.include?(name.to_s.downcase) ||
      metadata&.dig('lifecycle', 'status') == 'read_only' ||
      ARCHIVED_RELEASES.fetch(ecosystem.to_s.downcase, []).include?(version)
  end
end

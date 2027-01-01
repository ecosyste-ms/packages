module RegistryLifecycle
  extend ActiveSupport::Concern

  def self.read_only_names
    @read_only_names ||= load_mapping('read_only_registries').keys.map(&:downcase).freeze
  end

  def self.archived_releases
    @archived_releases ||= load_mapping('distro_releases').filter_map do |ecosystem, releases|
      next unless releases.is_a?(Hash)

      versions = releases.select { |_, entry| entry.is_a?(Hash) && entry['archived'] == true }.keys
      [ecosystem.downcase, versions] if versions.any?
    end.to_h.freeze
  end

  def self.load_mapping(name)
    entries = YAML.safe_load_file(Rails.root.join("config/#{name}.yml"))
    raise ArgumentError, 'Expected a named mapping' unless entries.is_a?(Hash) && entries.keys.all?(String)

    entries
  rescue SystemCallError, Psych::Exception, ArgumentError => error
    Rails.logger.error("Cannot load #{name}: #{error.message}")
    {}
  end

  included do
    scope :supports_scheduled_sync, -> {
      excluded = Ecosystem::Base.list.reject(&:scheduled_sync?).map(&:lowercase_name)
      excluded.any? ? where.not('LOWER(registries.ecosystem) IN (?)', excluded) : all
    }

    scope :frequently_synced, -> {
      eligible = supports_scheduled_sync
        .where("registries.metadata -> 'lifecycle' ->> 'status' IS DISTINCT FROM 'read_only'")
      names = RegistryLifecycle.read_only_names
      eligible = eligible.where.not('LOWER(registries.name) IN (?)', names) if names.any?
      RegistryLifecycle.archived_releases.each do |ecosystem, versions|
        eligible = eligible.where.not("LOWER(registries.ecosystem) = ? AND COALESCE(registries.version, '') IN (?)", ecosystem, versions)
      end
      eligible
    }
  end

  class_methods do
    def find_for_sync(id)
      registry = find_by_id(id)
      registry unless registry&.read_only?
    end
  end

  def read_only?
    RegistryLifecycle.read_only_names.include?(name.to_s.downcase) ||
      metadata&.dig('lifecycle', 'status') == 'read_only' ||
      RegistryLifecycle.archived_releases.fetch(ecosystem.to_s.downcase, []).include?(version)
  end
end

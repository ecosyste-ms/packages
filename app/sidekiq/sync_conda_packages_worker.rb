class SyncCondaPackagesWorker
  include Sidekiq::Worker
  sidekiq_options queue: :critical

  def perform(registry_id, names, digest)
    registry = Registry.find_for_sync(registry_id)
    return unless registry&.ecosystem == 'conda'

    registry.ecosystem_instance.index.prepare_changes(names, digest)
    failures = {}
    names.each do |name|
      result = registry.sync_package(name, force: true)
      raise 'Package sync returned false' if result == false
    rescue StandardError => error
      Rails.logger.warn("Conda sync failed for #{registry.name}/#{name}: #{error.class}: #{error.message}")
      failures[name] = error
    end
    return if failures.empty?

    raise failures.values.first if failures.size == names.size
    raise failures.values.first unless self.class.perform_in(1.minute, registry_id, failures.keys, digest)
  end
end

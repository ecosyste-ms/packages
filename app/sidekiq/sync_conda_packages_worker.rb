class SyncCondaPackagesWorker
  include Sidekiq::Worker
  sidekiq_options queue: :critical

  def perform(registry_id, names, digest)
    registry = Registry.find_by(id: registry_id, ecosystem: 'conda')
    return unless registry

    registry.ecosystem_instance.index.prepare_changes(names, digest)
    failures = {}
    names.each do |name|
      registry.sync_package(name, force: true)
    rescue StandardError => error
      failures[name] = error
    end
    return if failures.empty?

    raise failures.values.first if failures.size == names.size
    raise failures.values.first unless self.class.perform_async(registry_id, failures.keys, digest)
  end
end

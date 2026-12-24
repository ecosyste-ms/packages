YAML.safe_load_file(Rails.root.join('config/deb.yml')).each do |distro, config|
  version = config.fetch('version')
  registry = Registry.seed(
    name: "#{distro}-#{version}",
    url: "#{config.fetch('mirror')}/dists/#{config.fetch('codename')}",
    ecosystem: 'deb',
    version: version,
    metadata: config.except('version').merge('distro' => distro)
  )
  raise ActiveRecord::RecordInvalid, registry if registry.errors.any?
end

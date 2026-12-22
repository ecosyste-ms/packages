YAML.safe_load_file(Rails.root.join('config/rpm.yml')).each do |distro, config|
  config.fetch('versions').each do |version|
    repositories = config.fetch('repositories').transform_values { |url| format(url, version: version) }
    registry = Registry.seed(
      name: "#{config.fetch('name', distro)}-#{version}",
      url: repositories.values.first,
      ecosystem: 'rpm',
      github: config.fetch('github'),
      version: version,
      metadata: { distro: distro, repositories: repositories }
    )
    raise ActiveRecord::RecordInvalid, registry if registry.errors.any?
  end
end

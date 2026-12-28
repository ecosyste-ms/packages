registries = {}
json.array! packages_for_rendering(@packages) do |package|
  json.partial! 'api/v1/packages/package', package: package

  registry = package.registry
  registries[registry.id] ||= begin
    base = api_v1_registry_url(id: registry.name)
    registry.slice(:name, :url, :ecosystem, :default, :packages_count, :maintainers_count, :namespaces_count,
                   :keywords_count, :github, :metadata, :icon_url, :created_at, :updated_at)
            .merge(packages_url: "#{base}/packages", maintainers_url: "#{base}/maintainers", namespaces_url: "#{base}/namespaces")
  end
  json.registry registries[registry.id]
end

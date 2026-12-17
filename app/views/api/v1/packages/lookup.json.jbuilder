json.array! @packages do |package|
  json.partial! 'api/v1/packages/package', package: package

  json.registry do
    json.extract!package.registry, :name, :url, :ecosystem, :default, :packages_count, :maintainers_count, :namespaces_count, :keywords_count, :github, :metadata, :icon_url, :created_at, :updated_at
    base = api_v1_registry_url(id: package.registry.name)
    json.packages_url "#{base}/packages"
    json.maintainers_url "#{base}/maintainers"
    json.namespaces_url "#{base}/namespaces"
  end
end

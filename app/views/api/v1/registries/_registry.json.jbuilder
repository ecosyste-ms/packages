json.extract! registry, :name, :url, :ecosystem, :default, :packages_count, :versions_count, :maintainers_count, :namespaces_count, :keywords_count, :downloads, :github, :metadata, :icon_url, :purl_type, :created_at, :updated_at
base = api_v1_registry_url(id: registry.name)
json.packages_url "#{base}/packages"
json.maintainers_url "#{base}/maintainers"
json.namespaces_url "#{base}/namespaces"

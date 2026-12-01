json.extract! version, :id, :number, :published_at, :registry_published_at, :licenses, :normalized_licenses, :license_expression, :integrity, :status, :download_url, :registry_url, :documentation_url, :install_command, :immutable, :metadata, :created_at, :updated_at, :purl, :related_tag, :latest
json.version_url api_v1_registry_package_version_url(version.package.registry, version.package, version)
json.codemeta_url codemeta_api_v1_registry_package_version_url(version.package.registry, version.package, version)
json.dependencies version.dependencies do |dependency|
  json.extract! dependency, :id, :ecosystem, :package_name, :requirements, :kind, :optional
end
json.advisories version.version_scoped_advisories

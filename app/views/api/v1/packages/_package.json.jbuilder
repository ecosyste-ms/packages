json.extract! package, :id, :name, :ecosystem, :description, :homepage, :licenses, :normalized_licenses, :license_expression, :repository_url, :keywords_array, :namespace, :versions_count, :first_release_published_at, :latest_release_published_at, :latest_release_number, :latest_published_release_number, :last_synced_at, :created_at, :updated_at, :registry_url, :install_command, :documentation_url, :metadata
json.repo_metadata package.response_repo_metadata
json.extract! package, :repo_metadata_updated_at, :dependent_packages_count, :downloads, :downloads_period, :dependent_repos_count, :rankings, :purl
json.advisories package_json_field(package, 'advisories')
json.extract! package, :docker_usage_url, :docker_dependents_count, :docker_downloads_count, :usage_url, :dependent_repositories_url, :status, :funding_links, :critical
json.issue_metadata package_json_field(package, 'issue_metadata')

base = api_v1_registry_package_url(registry_id: package.registry.name, id: package.name)
json.tags_url api_v1_registry_package_tags_url(registry_id: package.registry.name, package_id: package.name)
json.versions_url "#{base}/versions"
json.version_numbers_url "#{base}/version_numbers"
json.latest_version_url "#{base}/latest_version"
json.dependent_packages_url "#{base}/dependent_packages"
json.related_packages_url "#{base}/related_packages"
json.codemeta_url "#{base}/codemeta"

package_maintainers(json, package)
json.dependency_requirements @dependency_requirements.fetch(package.id, []) if @dependency_requirements

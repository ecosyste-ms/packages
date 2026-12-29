json.extract! package, :id, :name, :ecosystem, :description, :latest_release_number, :latest_release_published_at,
              :repository_url, :dependent_packages_count, :dependent_repos_count, :downloads, :downloads_period,
              :licenses, :status, :critical, :purl, :updated_at
json.registry name: package.registry.name
json.repo_metadata package.repo_metadata.slice("id", "fork")
json.package_url api_v1_registry_package_url(registry_id: package.registry.name, id: package.name)
json.dependency_requirements @dependency_requirements.fetch(package.id, []) if @dependency_requirements

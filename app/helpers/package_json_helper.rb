module PackageJsonHelper
  def package_maintainers(json, package)
    json.maintainers package.maintainerships.select { |m| m.maintainer.present? } do |maintainership|
      maintainer = maintainership.maintainer
      json.extract! maintainer, :uuid, :login, :name, :email, :url, :packages_count, :html_url
      json.extract! maintainership, :role, :created_at, :updated_at
      json.packages_url packages_api_v1_registry_maintainer_url(registry_id: maintainer.registry.name, id: maintainer.to_param)
    end
  end
end

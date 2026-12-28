module PackageJsonHelper
  MIN_FRAGMENT_SIZE = 16.kilobytes

  def packages_for_rendering(packages)
    snapshots = {}
    packages.map do |package|
      raw = package.read_attribute_before_type_cast(:repo_metadata)
      next package unless raw.is_a?(String) && raw.bytesize >= MIN_FRAGMENT_SIZE

      previous = snapshots[raw.bytesize]
      unless previous && previous.read_attribute_before_type_cast(:repo_metadata) == raw
        snapshots[raw.bytesize] = package
        next package
      end

      # Share only the decoded snapshot. Each package keeps its own response tags.
      copy = package.clone
      copy.define_singleton_method(:repo_metadata) { previous.repo_metadata }
      copy
    end
  end

  def package_json_field(package, field)
    raw = package.read_attribute_before_type_cast(field)
    return package.public_send(field) unless raw.is_a?(String) && raw.bytesize >= MIN_FRAGMENT_SIZE

    JSON::Fragment.new(raw)
  end

  def package_maintainers(json, package)
    json.maintainers package.maintainerships.select { |m| m.maintainer.present? } do |maintainership|
      maintainer = maintainership.maintainer
      json.extract! maintainer, :uuid, :login, :name, :email, :url, :packages_count, :html_url
      json.extract! maintainership, :role, :created_at, :updated_at
      json.packages_url packages_api_v1_registry_maintainer_url(registry_id: maintainer.registry.name, id: maintainer.to_param)
    end
  end
end

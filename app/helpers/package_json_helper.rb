module PackageJsonHelper
  VERIFIED_JSON = ActiveSupport::Cache::MemoryStore.new(size: 2.megabytes)
  MIN_FRAGMENT_SIZE = 16.kilobytes

  def package_json_field(package, field)
    raw = package.read_attribute_before_type_cast(field)
    return package.public_send(field) unless raw.is_a?(String) && raw.bytesize >= MIN_FRAGMENT_SIZE
    return package.public_send(field) if package.public_send(:"#{field}_came_from_user?") || package.attribute_changed_in_place?(field)

    # PostgreSQL json preserves duplicate keys and formatting that Rails normalizes.
    digest = OpenSSL::Digest::SHA256.hexdigest(raw)
    return JSON::Fragment.new(raw) if VERIFIED_JSON.exist?(digest)

    encoded = ActiveSupport::JSON.encode(package[field], escape: false)
    VERIFIED_JSON.write(digest, true) if raw == encoded
    JSON::Fragment.new(encoded)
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

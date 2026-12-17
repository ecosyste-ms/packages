base = api_v1_registry_package_url(@registry, @package)
tags = @package.tags_by_version if @versions.size > 1

json.array! @versions do |version|
  version_list_entry(json, version, base, tags)
  json.advisories version.version_scoped_advisories
end

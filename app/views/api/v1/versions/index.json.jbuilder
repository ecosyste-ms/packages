base = api_v1_registry_package_url(@registry, @package)

json.array! @versions do |version|
  version_list_entry(json, version, base)
  json.advisories version.version_scoped_advisories
end

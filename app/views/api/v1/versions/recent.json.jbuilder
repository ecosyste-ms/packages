package_urls = {}

json.array! @versions do |version|
  id = version.package_id
  base = package_urls[id] ||= api_v1_registry_package_url(@registry, version.package)

  version_list_entry(json, version, base)
  json.package_url base
  json.advisories version.version_scoped_advisories
end

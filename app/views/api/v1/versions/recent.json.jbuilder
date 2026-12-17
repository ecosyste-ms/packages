package_urls = {}
tag_indexes = {}
counts = @versions.map(&:package_id).tally

json.array! @versions do |version|
  id = version.package_id
  base = package_urls[id] ||= api_v1_registry_package_url(@registry, version.package)
  tags = tag_indexes[id] ||= version.package.tags_by_version if counts[id] > 1

  version_list_entry(json, version, base, tags)
  json.package_url base
  json.advisories version.version_scoped_advisories
end

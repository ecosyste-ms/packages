json.purl result.purl
json.match_status result.match_status

if result.version
  version = result.version
  package = version.package
  purl = version.purl
  artifact = { download_url: version.download_url, integrity: version.integrity }.compact

  json.version do
    json.name package.name
    json.version version.number
    json.purl purl
    json.license_expression version.licenses.present? ? version.license_expression : package.license_expression
    json.identifiers({ purl: purl, integrity: version.integrity }.compact)
    json.artifacts artifact.present? ? [artifact] : []
    json.dependencies version.dependencies do |dependency|
      json.extract! dependency, :ecosystem, :package_name, :requirements, :kind, :optional
    end
    json.advisories version.version_scoped_advisories
  end
end

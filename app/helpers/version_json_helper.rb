module VersionJsonHelper
  def version_list_entry(json, version, base, tags)
    json.extract! version, :id, :number, :published_at, :registry_published_at, :licenses, :normalized_licenses, :license_expression, :integrity, :status, :download_url, :registry_url, :documentation_url, :install_command, :immutable, :metadata, :created_at, :updated_at, :purl
    if tags
      json.related_tag(tags.empty? ? nil : tags[version.number.delete_prefix('v')])
    else
      json.related_tag version.related_tag
    end
    json.latest version.latest
    json.version_url "#{base}/versions/#{ActionDispatch::Journey::Router::Utils.escape_segment(version.to_param)}"
  end
end

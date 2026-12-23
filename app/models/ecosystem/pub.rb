# frozen_string_literal: true

module Ecosystem
  class Pub < Base
    def registry_url(package, version = nil)
      "#{@registry_url}/packages/#{package.name}" + (version ? "/versions/#{version}" : "")
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{@registry_url}/api/archives/#{package.name}-#{version}.tar.gz"
    end

    def documentation_url(package, version = nil)
      "#{@registry_url}/documentation/#{package.name}/#{version.presence || 'latest'}/"
    end

    def install_command(package, version = nil)
      "dart pub add #{package.name}" + (version ? ":#{version}" : "")
    end

    def check_status(package)
      json = fetch_package_metadata(package.name)
      if json.present? && json.is_a?(Hash) && json["name"].present?
        return json["isDiscontinued"] ? "discontinued" : nil
      end

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      response = Faraday.get(url)
      return "removed" if [400, 404, 410].include?(response.status)

      false
    rescue => e
      Rails.logger.warn("Error checking status for pub package #{package.name}: #{e.message}")
      false
    end

    def all_package_names
      get_json("#{@registry_url}/api/package-names")["packages"]
    rescue
      []
    end

    def recently_updated_package_names
      get("#{@registry_url}/api/packages?page=1")["packages"].map { |package| package["name"] }
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      get("#{@registry_url}/api/packages/#{name}")
    rescue
      {}
    end

    def package_metadata(name, version: nil)
      metadata = super
      return metadata unless metadata

      count = download_count(name)
      if count
        metadata[:downloads] = count
        metadata[:downloads_period] = 'last-month'
      end
      metadata
    end

    def download_count(name)
      response = request("#{@registry_url}/api/packages/#{name}/score")
      return unless response.success?

      score = Oj.load(response.body)
      count = score['downloadCount30Days'] if score.is_a?(Hash)
      count if count.is_a?(Integer) && count >= 0
    rescue Faraday::Error, Oj::ParseError
      nil
    end

    def map_package_metadata(package)
      latest_version = package["latest"]
      return false if latest_version.nil?
      pubspec = latest_version["pubspec"]
      {
        name: package["name"],
        homepage: pubspec["homepage"],
        description: pubspec["description"],
        repository_url: find_repository_url([pubspec["repository"], pubspec["issue_tracker"], pubspec["homepage"]].compact) || pubspec["repository"],
        versions: package["versions"],
        status: package['isDiscontinued'] ? 'discontinued' : nil
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      pkg_metadata[:versions].map do |v|
        {
          number: v["version"],
          published_at: v['published'],
          integrity: v["archive_sha256"].present? ? "sha256-#{v['archive_sha256']}" : nil
        }
      end
    end

    def dependencies_metadata(_name, version, package)
      vers = package[:versions].find { |v| v["version"] == version }
      return [] if vers.nil?

      map_dependencies(vers["pubspec"].fetch("dependencies", {}), "runtime") +
        map_dependencies(vers["pubspec"].fetch("dev_dependencies", {}), "Development")
    end
  end
end

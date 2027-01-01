# frozen_string_literal: true

module Ecosystem
  class Rubygems < Base

    def self.purl_type
      'gem'
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/gems/#{package.name}" + (version ? "/versions/#{version}" : "")
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{@registry_url}/downloads/#{package.name}-#{version.number}.gem"
    end

    def documentation_url(package, version = nil)
      "http://www.rubydoc.info/gems/#{package.name}/#{version}"
    end

    def install_command(package, version = nil)
      "gem install #{package.name} -s #{@registry_url}" + (version ? " -v #{version}" : "")
    end

    def check_status_url(package)
      "#{@registry_url}/api/v1/versions/#{package.name}.json"
    end

    def check_status(package)
      json = fetch_package_metadata(package.name)
      return nil if json.present? && json.is_a?(Hash) && json["name"].present?

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      response = Faraday.get(url)
      return "removed" if [400, 404, 410].include?(response.status)
    end

    def all_package_names
      gems = Marshal.load(BoundedArchive.gunzip(get_raw("#{@registry_url}/specs.4.8.gz")))
      gems.map(&:first).uniq
    rescue
      []
    end

    def recently_updated_package_names
      updated = get("#{@registry_url}/api/v1/activity/just_updated.json").map { |h| h["name"] }
      new_gems = get("#{@registry_url}/api/v1/activity/latest.json").map { |h| h["name"] }
      (updated + new_gems).uniq
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      get_json("#{@registry_url}/api/v1/gems/#{name}.json")
    rescue StandardError
      {}
    end

    def map_package_metadata(pkg_metadata)
      return false if pkg_metadata.blank? || !pkg_metadata.is_a?(Hash) || pkg_metadata["name"].blank?
      {
        name: pkg_metadata["name"],
        description: pkg_metadata["info"],
        homepage: pkg_metadata["homepage_uri"],
        licenses: pkg_metadata.fetch("licenses", []).try(:join, ","),
        repository_url: repository_url(pkg_metadata),
        downloads: pkg_metadata["downloads"],
        downloads_period: "total",
        metadata: {
          "funding" => pkg_metadata["funding_uri"],
        }
      }
    end

    def repository_url(pkg_metadata)
      ['source_code_uri', 'wiki_uri', 'documentation_uri', 'bug_tracker_uri', 'changelog_uri', 'homepage_uri'].map do |key|
        repo_fallback(nil, pkg_metadata[key].presence)
      end.compact.reject(&:blank?).first
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      json = get_json("#{@registry_url}/api/v1/versions/#{pkg_metadata[:name]}.json")
      json.reject do |v| 
        number = v["platform"] == 'ruby' ? v["number"] : "#{v["number"]}-#{v["platform"]}"
        existing_version_numbers.include?(number)
      end.first(100).map do |v|
        number = v["platform"] == 'ruby' ? v["number"] : "#{v["number"]}-#{v["platform"]}"
        {
          number: number,
          published_at: v["created_at"],
          licenses: v.fetch("licenses", []).try(:join, ","),
          integrity: "sha256-" + v["sha"],
          metadata: {
            platform: v["platform"],
            downloads: v["downloads_count"],
            rubygems_version: v["rubygems_version"],
            ruby_version: v["ruby_version"],
            requirements: v["requirements"],
            prerelease: v["prerelease"],
            authors: v["authors"],
            spec_sha: v["spec_sha"],
          }.merge((v["metadata"] || {}).except("platform"))
        }
      end.compact
    rescue StandardError
      []
    end

    def dependencies_for_version(name, version, package_metadata)
      platform = version.metadata&.dig("platform")
      platform = "ruby" unless platform.present? && version.number.end_with?("-#{platform}")
      number = platform == "ruby" ? version.number : version.number.delete_suffix("-#{platform}")
      dependencies_metadata(name, number, package_metadata, platform: platform)
    end

    def dependencies_metadata(name, version, _package, platform: "ruby")
      json = dependency_json("#{@registry_url}/api/v2/rubygems/#{name}/versions/#{version}.json?#{URI.encode_www_form(platform: platform)}")
      return [] unless json
      raise DependenciesUnavailable, "Unexpected platform for #{name} #{version}" unless json["platform"] == platform

      deps = json["dependencies"]
      unless deps.is_a?(Hash) && deps["development"].is_a?(Array) && deps["runtime"].is_a?(Array)
        raise DependenciesUnavailable, "Missing dependencies for #{name} #{version}"
      end
      map_dependencies(deps["development"], "Development") + map_dependencies(deps["runtime"], "runtime")
    end

    def map_dependencies(deps, kind)
      deps.map do |dep|
        {
          package_name: dep["name"],
          requirements: dep["requirements"],
          kind: kind,
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def maintainers_metadata(name)
      json = get_json("#{@registry_url}/api/v1/gems/#{name}/owners.json")
      json.map do |user|
        {
          uuid: user["id"],
          login: user["handle"]
        }
      end
    rescue StandardError
      []
    end

    def maintainer_url(maintainer)
      "#{@registry_url}/profiles/#{maintainer.login}"
    end
  end
end

# frozen_string_literal: true

module Ecosystem
  class Homebrew < Base

    def self.purl_type
      'brew'
    end

    def cask?
      @registry.metadata&.dig("kind") == "cask"
    end

    def section
      cask? ? "cask" : "formula"
    end

    def has_dependent_repos?
      !cask?
    end

    def registry_url(package, _version = nil)
      "https://formulae.brew.sh/#{section}/#{package.name}"
    end

    def download_url(_package, version = nil)
      version&.metadata&.dig("download_url") if cask?
    end

    def install_command(package, _version = nil)
      return "brew install --cask #{package.name}" if cask?

      "brew install #{package.name}"
    end

    def with_package_sync_lock(data)
      return yield unless cask?

      Package.transaction do
        registry.packages.where(name: data[:name]).lock.pick(:id)
        yield
      end
    end

    def after_package_sync(&block)
      return super unless cask?

      ActiveRecord.after_all_transactions_commit(&block)
    end

    def handle_missing_package(name)
      return super unless cask?

      package = registry.packages.find_by(name: name)
      return false unless package && check_status(package) == "removed"

      package.with_lock { package.update!(status: "removed", last_synced_at: Time.current) }
    end

    def check_status(package)
      pkg = fetch_package_metadata(package.name)
      return "removed" if cask? && pkg.is_a?(Hash) && pkg["disabled"]
      return nil if pkg.present? && pkg.is_a?(Hash) && pkg["name"].present?

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      response = Faraday.head(url)
      return "removed" if [400, 404, 410].include?(response.status)
    end

    def all_package_names
      packages = get("https://formulae.brew.sh/api/#{section}.json")
      return packages.filter_map { |pkg| pkg["token"] unless pkg["disabled"] }.uniq if cask?

      packages.map { |package| package["name"] }.uniq
    rescue
      []
    end

    def recently_updated_package_names_limit
      nil
    end

    def recently_updated_package_names
      entries = %w[new updated].flat_map do |type|
        url = "https://formulae.brew.sh/feeds/#{section}-#{type}.xml"
        feed = SimpleRSS.parse(get_raw(url).to_s.dup.force_encoding(Encoding::UTF_8))
        feed.items.filter_map do |item|
          name = item.link.to_s[%r{\Ahttps://formulae\.brew\.sh/#{section}/([\w@+.-]+)\z}, 1]
          [name, item.pubDate.to_i] if name
        end
      rescue => e
        Rails.logger.warn("Failed to read feed #{url}: #{e.class} #{e.message}")
        []
      end
      entries.sort_by { |name, timestamp| [-timestamp, name] }.map(&:first).uniq
    end

    def fetch_package_metadata_uncached(name)
      begin
        get("https://formulae.brew.sh/api/#{section}/#{name}.json")
      rescue
        {}
      end
    end

    def map_package_metadata(package)
      return false unless package.present?
      return map_cask(package) if cask?

      {
        name: package["name"],
        description: package["desc"],
        homepage: package["homepage"],
        repository_url: repository_url(package),
        licenses: package['license'],
        version: package.dig("versions", "stable"),
        dependencies: package["dependencies"],
        versions: package['versions'],
        downloads: package['analytics']['install']['30d'][package['name']],
        downloads_period: 'last-month'
      }
    end

    def map_cask(package)
      token = package["token"]
      return false if token.blank? || package["version"].blank?

      {
        name: token,
        status: package["disabled"] ? "removed" : "active",
        description: package["desc"],
        homepage: package["homepage"],
        repository_url: repo_fallback("", package["homepage"]).presence,
        downloads: package.dig("analytics", "install", "30d", token),
        downloads_period: "last-month",
        metadata: package.slice("name", "depends_on", "deprecated"),
        dependencies: Array(package.dig("depends_on", "cask")),
        version: package["version"],
        versions: package.slice("url", "sha256", "disabled")
      }
    end

    def repository_url(package)
      urls = package["urls"] || {}
      source_url = [urls["head"], urls["stable"]].compact.filter_map do |source|
        url = source["url"]
        next if url.blank?

        normalized_url = url.sub(/\A(?:git|git\+https?):\/\//, "https://").sub(/\.git\z/, "")
        parsed_url = UrlParser.try_all(normalized_url).presence
        next parsed_url if parsed_url
        next unless source["using"] == "git" || url.match?(/\A(?:git|git\+https?):\/\/|\.git\z/)

        normalized_url
      end.first

      source_url || repo_fallback("", package["homepage"])
    end

    def cask_download_url(url)
      uri = URI.parse(url.to_s)
      url if uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      nil
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      if cask?
        return [] if pkg_metadata[:version].blank?

        archive = pkg_metadata[:versions]
        sha = archive["sha256"]
        integrity = "sha256-#{sha}" if sha.to_s.match?(/\A\h{64}\z/)
        return [{
          number: pkg_metadata[:version],
          integrity: integrity,
          status: ("removed" if archive["disabled"]),
          metadata: { "download_url" => cask_download_url(archive["url"]) }
        }]
      end

      stable = pkg_metadata[:versions]["stable"]
      return [] if stable.blank?

      [
        {
          number: stable,
        },
      ]
    end

    def update_existing_versions(package, versions)
      return unless cask? && versions.any?

      # A cask can keep the version "latest" across archive changes.
      archive = versions.first
      version = package.versions.find_by(number: archive[:number])
      return unless version

      version.status = nil if version.status == "removed" && archive[:status].nil?
      version.update!(integrity: archive[:integrity], metadata: version.metadata.to_h.merge(archive[:metadata]))
      refresh_cask_dependencies(version, Array(package.metadata.to_h.dig("depends_on", "cask")))
    end

    def refresh_cask_dependencies(version, names)
      existing = version.dependencies.pluck(:package_name)
      obsolete = existing - names
      version.dependencies.where(package_name: obsolete).delete_all if obsolete.any?
      (names - existing).uniq.each do |name|
        version.dependencies.create!(dependency_attributes(name))
      end
    end

    def dependencies_metadata(_name, version, mapped_package)
      return nil unless version == mapped_package[:version]

      mapped_package[:dependencies].map { |name| dependency_attributes(name) }
    end

    def dependency_attributes(name)
      { package_name: name, requirements: "*", kind: "runtime", ecosystem: "homebrew" }
    end
  end
end

# frozen_string_literal: true

module Ecosystem
  class Cargo < Base
    include TimestampedChanges

    def recent_changes_since(since)
      changes = []
      page = 1
      previous_total = nil
      loop do
        data = get("#{@registry_url}/api/v1/crates?sort=recent-updates&per_page=100&page=#{page}")
        total = data.fetch("meta").fetch("total")
        # A deletion can move the first unread crate onto the previous page.
        raise 'Cargo result count fell during pagination' if previous_total && total < previous_total
        previous_total = total
        crates = data.fetch("crates")
        break if crates.empty?
        crates.each do |crate|
          changes << [Time.iso8601(crate.fetch("updated_at")), crate.fetch("name")]
        end
        break if changes.last.first < since || data.fetch("meta").fetch("next_page").blank?
        page += 1
        RegistryMetrics.wait('crates.io') { sleep 1 }
      end
      changes
    end

    class VersionsUnavailable < RuntimeError; end
    class RateLimited < VersionsUnavailable
      attr_reader :delay, :cooldown

      def initialize(message, delay, cooldown: false)
        @cooldown = cooldown
        @delay = delay
        super(message)
      end
    end
    class IndexUnavailable < DependenciesUnavailable; end
    class IndexRateLimited < IndexUnavailable; end

    API_COOLDOWN = "packages:#{Rails.env}:crates.io:cooldown".freeze

    def request(url, options = {})
      return super unless url.start_with?("#{@registry_url}/api/v1/")

      with_request_cooldown(API_COOLDOWN, url, error: RateLimited) { super }
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/crates/#{package.name}/#{version}"
    end

    def install_command(package, version = nil)
      "cargo install #{package.name}" + (version ? " --version #{version}" : "")
    end

    def download_url(package, version)
      return nil unless version.present?
      "https://static.crates.io/crates/#{package.name}/#{package.name}-#{version}.crate"
    end

    def documentation_url(package, version = nil)
      "https://docs.rs/#{package.name}/#{version}"
    end

    def check_status_url(package)
      "#{@registry_url}/api/v1/crates/#{package.name}"
    end

    def check_status(package)
      json = fetch_package_metadata(package.name)
      return nil if json.present? && json.is_a?(Hash) && json["crate"].present?

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      response = request(url)
      return "removed" if [400, 404, 410].include?(response.status)
      return false unless response.success?
    rescue RateLimited
      raise
    rescue VersionsUnavailable, Faraday::Error, Oj::ParseError
      false
    end

    def all_package_names
      page = 1
      packages = []
      loop do
        r = get("#{@registry_url}/api/v1/crates?page=#{page}&per_page=100")["crates"]
        break if r.blank? || r == []

        packages += r
        page += 1
      end
      packages.map { |package| package["name"] }
    rescue
      []
    end

    def recently_updated_package_names
      json = get("#{@registry_url}/api/v1/summary")
      return [] if json.blank?
      updated_names = json["just_updated"].map { |c| c["name"] }
      new_names = json["new_crates"].map { |c| c["name"] }
      (updated_names + new_names).uniq
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      response = request("#{@registry_url}/api/v1/crates/#{name}?include=keywords,categories")
      return nil if [400, 404, 410].include?(response.status)
      raise VersionsUnavailable, "#{name} returned HTTP #{response.status}" unless response.success?

      json = Oj.load(response.body)
      crate = json["crate"] if json.is_a?(Hash)
      unless crate.is_a?(Hash) && crate["id"].is_a?(String) && crate["id"].present?
        raise VersionsUnavailable, "#{name} returned invalid crate metadata"
      end
      json
    rescue URI::InvalidURIError => e
      Rails.logger.warn "Invalid package name for Cargo: #{name.inspect} - #{e.message}"
      nil
    end

    def fetch_versions(name)
      versions = []
      query = "?per_page=100&sort=date"
      loop do
        RegistryMetrics.wait('crates.io') { sleep 1 }
        response = request("#{@registry_url}/api/v1/crates/#{name}/versions#{query}")
        json = Oj.load(response.body)
        raise VersionsUnavailable, "#{name}#{query} returned HTTP #{response.status}" unless json.is_a?(Hash) && json["versions"].is_a?(Array)
        unless json["versions"].all? { |row| row.is_a?(Hash) && row["num"].is_a?(String) && row["num"].present? }
          raise VersionsUnavailable, "#{name}#{query} returned an invalid version number"
        end
        versions += json["versions"]
        query = json.dig("meta", "next_page")
        break if query.blank?
      end
      versions
    end

    def map_package_metadata(package)
      return false unless package.is_a?(Hash) && package["crate"].present?
      versions = fetch_versions(package["crate"]["id"])
      return false if versions.blank?
      latest_version = versions.first
      {
        name: package["crate"]["id"],
        homepage: package["crate"]["homepage"],
        description: package["crate"]["description"],
        keywords_array: Array.wrap(package["crate"]["keywords"]),
        licenses: latest_version["license"],
        repository_url: repo_fallback(package["crate"]["repository"], package["crate"]["homepage"]),
        versions: versions,
        downloads: package["crate"]["downloads"],
        downloads_period: 'total',
        metadata: {
          categories: package["crate"]["categories"],
        }
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      pkg_metadata[:cargo_unlisted] = (existing_version_numbers - pkg_metadata[:versions].pluck("num")).to_set
      pkg_metadata[:versions].map do |version|
        {
          number: version["num"],
          published_at: version["created_at"],
          status: (version['yanked'] ? 'yanked' : nil),
          integrity: version["checksum"].present? ? "sha256-" + version["checksum"] : nil,
          metadata: {
            uuid: version["id"],
            downloads: version["downloads"],
            published_by: version["published_by"],
            checksum: version["checksum"],
            size: version["size"],
            license: version["license"],
            crate_size: version["crate_size"],
            rust_version: version["rust_version"],
            features: version["features"],
            yanked: version["yanked"],
            yank_message: version["yank_message"],
            dl_path: version["dl_path"],
            audit_actions: version["audit_actions"],
            lib_links: version["lib_links"],
            has_lib: version["has_lib"],
            bin_names: version["bin_names"],
            edition: version["edition"]
          }
        }
      end
    end

    def dependency_index(name)
      crate = name.downcase
      prefix = case crate.length
               when 1, 2 then crate.length.to_s
               when 3 then "3/#{crate[0]}"
               else "#{crate[0, 2]}/#{crate[2, 2]}"
               end
      body = dependency_body("https://index.crates.io/#{prefix}/#{crate}", accept: "text/plain")
      return :missing unless body

      releases = {}
      body.each_line do |line|
        row = Oj.strict_load(line)
        next unless row.is_a?(Hash) && row["name"].to_s.casecmp?(crate) && row["vers"].is_a?(String)

        releases[row["vers"]] = row["deps"]
      rescue Oj::ParseError
        next
      end
      raise DependenciesUnavailable, "Invalid index for #{crate}" if releases.empty?

      releases
    end

    def dependencies_metadata(name, version, package_metadata)
      package_metadata ||= {}
      index = package_metadata[:cargo_index] ||= begin
        dependency_index(package_metadata[:name] || name)
      rescue DependenciesUnavailable => error
        error_class = error.is_a?(DependenciesRateLimited) ? IndexRateLimited : IndexUnavailable
        raise error_class.new(error.message, retry_at: error.retry_after.seconds.from_now)
      end
      return [] if index == :missing

      # Stored releases can outlive both the crate's API listing and sparse index.
      return [] if !index.key?(version) && package_metadata[:cargo_unlisted]&.include?(version)

      deps = index[version]
      raise DependenciesUnavailable, "Missing dependencies for #{name} #{version}" unless deps.is_a?(Array)

      deps.map do |dep|
        package_name = dep["package"] || dep["name"] if dep.is_a?(Hash)
        unless package_name.is_a?(String) && package_name.present? && dep["req"].is_a?(String)
          raise DependenciesUnavailable, "Invalid dependency for #{name} #{version}"
        end
        {
          package_name: package_name,
          requirements: dep["req"],
          kind: dep["kind"] || "normal",
          optional: dep["optional"],
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def maintainers_metadata(name)
      json = get_json("#{@registry_url}/api/v1/crates/#{name}/owner_user")
      return [] if json.blank?
      json['users'].map do |user|
        {
          uuid: user["id"],
          name: user["name"],
          login: user["login"],
          url: user["url"],
        }
      end.uniq{|m| m[:login]}.uniq{|m| m[:uuid]}
    rescue RateLimited
      raise
    rescue StandardError
      []
    end

    def maintainer_url(maintainer)
      "#{@registry_url}/users/#{maintainer.login}"
    end
  end
end

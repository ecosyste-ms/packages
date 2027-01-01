# frozen_string_literal: true

module Ecosystem
  class Npm < Base
    def sync_maintainers_inline?
      true
    end

    def registry_url(package, version = nil)
      "https://www.npmjs.com/package/#{package.name}" + (version ? "/v/#{version}" : "")
    end

    def purl_params(package, version = nil)
      namespace = package.namespace ? "@#{package.namespace}".encode('iso-8859-1') : nil
      {
        type: 'npm',
        namespace: namespace,
        name: package.name.split('/').last.encode('iso-8859-1'),
        version: version.try(:number).try(:encode,'iso-8859-1')
      }
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{@registry_url}/#{package.name}/-/#{package.name.split('/').last}-#{version}.tgz"
    end

    def install_command(package, version = nil)
      "npm install #{package.name}" + (version ? "@#{version}" : "")
    end

    def check_status_url(package)
      "#{@registry_url}/#{package.name.gsub('/', '%2F')}"
    end

    def check_status(package)
      json = fetch_package_metadata(package.name)

      return "removed" if json.nil?
      return false unless json.is_a?(Hash) && (json["name"].present? || json["_id"].present?)
      return "unpublished" if json["time"].is_a?(Hash) && json["time"]["unpublished"].present? && json["versions"].blank?
      return false unless json["versions"].is_a?(Hash)
      return "unpublished" if json["versions"].empty?
      non_prerelease_versions = json["versions"].values.select { |version| Vers.stable?(version['version'], purl_type) }

      return "deprecated" if non_prerelease_versions.any? && non_prerelease_versions.all? { |v| v["deprecated"] }
      return "removed" if json['description'] == "security holding package"
    end

    def all_package_names
      get("https://raw.githubusercontent.com/nice-registry/all-the-package-names/master/names.json")
    rescue
      []
    end

    def recently_updated_package_names
      begin
        u = "#{@registry_url}/-/rss?descending=true&limit=50"
        rss_names = feed_titles(u).uniq
      rescue
        rss_names = []
      end
      begin
        recent_names = get_json("https://npm.ecosyste.ms/recent").first(200)
      rescue
        recent_names = []
      end
      (rss_names + recent_names).uniq
    end

    def sync_existing_package(package)
      return super unless package[:status] == 'active' && package.last_synced_at && !package.next_sync_at.future?
      return super if package.name.match?(Package::URL_UNSAFE_CHARACTERS)

      url = check_status_url(package)
      cached = read_sync_validator(package, url)
      etag = nil
      metadata = fetch_package_metadata_uncached(package.name, etag: cached&.fetch(:etag)) do |response|
        return record_unchanged_sync(package, url, cached) if cached && response.status == 304
        etag = response.headers['etag'] if response.status == 200 && !response.headers['cache-control'].to_s.match?(/no-store/i)
      end
      @last_fetched_key = [package.name, nil]
      @last_fetched_metadata = metadata
      result = super
      if etag.present? && result.is_a?(Package) && result.id == package.id && result[:status] == 'active'
        write_sync_validator(result, url, { etag: etag, expires_at: 7.days.from_now.utc })
      end
      result
    end

    def fetch_package_metadata_uncached(name, etag: nil)
      response = npm_request("#{@registry_url}/#{name.gsub('/', '%2F')}", etag: etag)
      yield response if block_given?
      return nil if [400, 404, 410].include?(response.status)
      return {} unless response.success?

      json = Oj.load(response.body)
      json.is_a?(Hash) ? json : {}
    rescue Faraday::Error, Oj::ParseError, URI::InvalidURIError
      {}
    end

    def deprecation_info(name)
      versions = fetch_package_metadata(name)["versions"].values

      {
        is_deprecated: versions.all? { |v| v["deprecated"] },
        message: versions.last["deprecated"],
      }
    end

    def map_package_metadata(package)
      return false unless package && package["versions"].present?

      latest_version = package["versions"].to_a.last[1]
      
      h = {
        name: package["_id"],
        description: latest_version["description"].try(:delete, "\u0000"),
        homepage: homepage(package),
        keywords_array: Array.wrap(latest_version.fetch("keywords", [])).flatten.reject(&:blank?),
        licenses: licenses(latest_version),
        repository_url: repository_url(package, latest_version),
        versions: package["versions"],
        time: package["time"],
        downloads_period: "last-month",
        namespace: namespace(package),
        metadata: {
          "funding" => latest_version["funding"],
          "dist-tags" => package["dist-tags"],
          "contentPolicy" => latest_version["contentPolicy"],
          "repository" => repository(package, latest_version)
        }
      }

      h
    end

    def repository_url(package, latest_version)
      repo_url = extract_repository_url(repository(package, latest_version))

      url = repo_fallback(repo_url, package["homepage"])
      return nil if ['https://github.com/npm/deprecate-holder',"https://github.com/npm/security-holder"].include?(url)
      url
    end

    def repository(package, latest_version)
      declared = latest_version["repository"]
      return declared if extract_repository_url(declared).present?

      package["repository"].presence || declared
    end

    # npm metadata supplies `repository` as an object (`{"type":"git","url":...}`),
    # a plain string, or an array of either. The value itself can also use npm's
    # `github:owner/repo` or bare `owner/repo` GitHub shorthand, which is expanded
    # to a full URL before it reaches the generic URL parser.
    def extract_repository_url(repo)
      repo = repo[0] if repo.is_a?(Array)
      url = repo.is_a?(Hash) ? repo["url"] : repo
      expand_repository_shorthand(url) if url.is_a?(String)
    end

    def expand_repository_shorthand(url)
      return url if url.blank?

      if (match = url.match(/\Agithub:([\w.-]+\/[\w.-]+)\z/i))
        "https://github.com/#{match[1]}"
      elsif (match = url.match(/\A(?!.*[@:])([\w.-]+\/[\w.-]+)\z/))
        "https://github.com/#{match[1]}"
      else
        url
      end
    end

    def homepage(package)
      return nil if package["homepage"].blank? || package["homepage"] == ['']
      return nil if package["homepage"] && package["homepage"].is_a?(String) && (package["homepage"].starts_with?("https://github.com/npm/security-holder") || package["homepage"].starts_with?("https://github.com/npm/deprecate-holder"))
      package["homepage"]
    end

    def namespace(package)
      return nil if package["_id"].nil? || package["_id"].split("/").length == 1
      package["_id"].split("/").first.gsub('@', '')
    end

    BULK_DOWNLOADS_LIMIT = 128
    DOWNLOADS_HOST = 'api.npmjs.org'

    class RateLimited < StandardError
      attr_reader :delay

      def initialize(host, delay)
        @delay = delay
        super("npm requests to #{host} paused for #{delay} seconds")
      end
    end

    class Deferred < RateLimited; end
    class InvalidBatch < StandardError; end

    class Cooldown < Faraday::Middleware
      def self.key(host)
        "packages:#{Rails.env}:npm:#{host}:cooldown"
      end

      def call(env)
        check_cooldown(env)
        @app.call(env)
      rescue Faraday::TimeoutError
        # Another worker may have received a Retry-After while this request was in flight.
        check_cooldown(env)
        raise
      end

      def check_cooldown(env)
        delay = Base::RequestCooldown.remaining(self.class.key(env.url.host))
        raise Deferred.new(env.url.host, delay) if delay.positive?
      end
    end

    def npm_request(url, etag: nil)
      headers = { 'Accept' => 'application/json' }
      headers['If-None-Match'] = etag if etag
      response = request(url, headers: headers) do |builder|
        builder.use Cooldown
      end
      return response unless response.status == 429

      host = response.env.url.host
      key = Cooldown.key(host)
      delay = retry_delay(response.headers['retry-after'].to_s)
      raise RateLimited.new(host, RequestCooldown.pause(key, delay))
    end

    def retry_delay(value)
      seconds = value.match?(/\A\d+\z/) ? value.to_i : (Time.httpdate(value) - Time.current).ceil
      seconds.positive? ? [seconds, 1.day.to_i].min : 60
    rescue ArgumentError
      60
    end

    def fetch_download_counts(names)
      path = names.map { |name| name.split('/').map { |part| ERB::Util.url_encode(part) }.join('/') }.join(',')
      response = npm_request("https://#{DOWNLOADS_HOST}/downloads/point/last-month/#{path}")
      if [400, 404, 414, 422].include?(response.status)
        return {} if names.one?
        raise InvalidBatch
      end
      raise Faraday::ServerError, "npm downloads returned #{response.status}" unless response.success?

      data = Oj.load(response.body)
      return {} unless data.is_a?(Hash)
      data = { names.first => data } if names.one?
      names.each_with_object({}) do |name, counts|
        entry = data[name]
        next unless entry.is_a?(Hash)
        count = entry['downloads']
        counts[name] = count if count.is_a?(Integer) && count >= 0
      end
    end

    def licenses(latest_version)
      license = latest_version.fetch("license", nil)
      if license.present?
        if license.is_a?(Hash)
          license.fetch("type", "")
        else
          license
        end
      else
        licenses = Array(latest_version.fetch("licenses", []))
        licenses.map do |lice|
          if lice.is_a?(Hash)
            lice.fetch("type", "")
          else
            lice
          end
        end.join(",")
      end
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      # npm license fields are supposed to be SPDX expressions now https://docs.npmjs.com/files/package.json#license
      pkg_metadata[:versions].reject{|k,v| existing_version_numbers.include?(k) }.map do |k, v|
        license = v.fetch("license", nil)
        license = licenses(v) unless license.is_a?(String)
        {
          number: k,
          published_at: pkg_metadata.fetch(:time, {}).fetch(k, nil),
          licenses: license,
          integrity: integrity(v),
          metadata: {
            deprecated: v["deprecated"],
            "_npmUser" => v["_npmUser"],
            "dist" => v["dist"],
            "gitHead" => v["gitHead"],
            "repository" => v["repository"],
            "main" => v["main"],
            "scripts" => v["scripts"],
            "_npmVersion" => v["_npmVersion"],
            "_nodeVersion" => v["_nodeVersion"],
            "_hasShrinkwrap" => v["_hasShrinkwrap"],
            "directories" => v["directories"],
            "engines" => v["engines"],
            "exports" => v["exports"],
            "browserify" => v["browserify"],
            "contentPolicy" => v["contentPolicy"]
          }
        }
      end
    end

    def integrity(version)
      dist = version.fetch("dist", {})
      dist.fetch("integrity", nil) || "sha1-"+dist.fetch("shasum", nil)
    rescue
      nil
    end

    def dependencies_metadata(_name, version, package)
      vers = package[:versions][version]
      return [] if vers.nil?

      map_dependencies(vers.fetch("dependencies", {}), "runtime") +
        map_dependencies(vers.fetch("devDependencies", {}), "Development") +
        map_dependencies(vers.fetch("optionalDependencies", {}), "Optional", true)
    end

    def maintainers_metadata(name)
      json = fetch_package_metadata(name)
      json['maintainers'].map do |user|
        {
          uuid: user["name"],
          login: user["name"],
          email: user["email"]
        }
      end
    rescue StandardError
      []
    end

    def maintainer_url(maintainer)
      "https://www.npmjs.com/~#{maintainer.login}"
    end
  end
end

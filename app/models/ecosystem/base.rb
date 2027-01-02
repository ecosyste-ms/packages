# frozen_string_literal: true

require 'rubygems/package'

module Ecosystem
  class Base
    class RequestCooldown
      def self.remaining(key)
        seconds = (REDIS.pttl(key) / 1000.0).ceil
        RegistryMetrics.record do
          Appsignal.increment_counter('registry_cooldown_checks', 1, host: RegistryMetrics.cooldown_host(key),
                                       result: seconds.positive? ? 'blocked' : 'clear')
        end
        seconds
      end

      def self.pause(key, seconds)
        # Concurrent responses must not shorten a longer pause.
        ttl = REDIS.eval(<<~LUA, keys: [key], argv: [seconds])
          local remaining = redis.call('pttl', KEYS[1])
          if remaining >= tonumber(ARGV[1]) * 1000 then return remaining end
          redis.call('set', KEYS[1], '1', 'EX', ARGV[1])
          return tonumber(ARGV[1]) * 1000
        LUA
        RegistryMetrics.record do
          Appsignal.add_distribution_value('registry_cooldown_seconds', ttl / 1000.0, host: RegistryMetrics.cooldown_host(key))
        end
        (ttl / 1000.0).ceil
      end
    end

    class RateLimited < RuntimeError
      attr_reader :delay, :cooldown

      def initialize(message, delay, cooldown: false)
        @cooldown = cooldown
        @delay = delay
        super(message)
      end
    end

    def with_request_cooldown(key, url, error: RateLimited, deferred: error)
      remaining = RequestCooldown.remaining(key)
      raise deferred.new("#{URI(url).host} cooldown active", remaining, cooldown: true) if remaining.positive?

      response = yield
      return response unless response.status == 429

      delay = (dependency_retry_time(response.headers['Retry-After'].to_s) - Time.current).ceil
      raise error.new("#{url} returned HTTP 429", RequestCooldown.pause(key, delay))
    end

    # Raised when a registry's package catalog cannot be loaded, so the failure is not mistaken for an empty catalog
    class CatalogUnavailable < RuntimeError; end
    class DependenciesUnavailable < RuntimeError
      def initialize(message, retry_at: nil)
        @retry_at = retry_at
        super(message)
      end

      def retry_after
        @retry_at ? [(@retry_at - Time.current).ceil, 0].max : 0
      end
    end

    class DependenciesRateLimited < DependenciesUnavailable; end

    attr_accessor :registry
    attr_accessor :registry_url
    attr_reader :incomplete_index, :index_date

    def initialize(registry)
      @registry = registry
      @registry_url = registry.url
    end

    def sync_in_batches?
      false
    end

    def self.scheduled_sync?
      true
    end

    def syncs_package_status?
      false
    end

    def historical_sync_limit(budget)
      nil
    end

    def uses_version_sync_queue?
      false
    end

    def sync_missing_packages_incrementally?
      false
    end

    def sync_recent_packages_incrementally?
      false
    end

    def recently_updated_package_names_limit
      100
    end

    def sync_maintainers_inline?
      false
    end

    # For ecosystems whose maintainers_metadata returns [] only when a package has no maintainers.
    def sync_empty_maintainers?
      false
    end

    def sync_subpackages_async(_package)
    end

    def has_dependent_repos?
      true
    end

    # Package metadata key holding the repository URLs a package declares, for ecosystems that support it.
    def self.declared_repositories_key
      nil
    end

    def self.resolvable_dependency_name?(_name)
      true
    end

    def self.normalized_package_name(_name)
      nil
    end

    def self.normalize_repository_url(url)
      url.to_s.strip.downcase.sub(%r{\Ahttps?://}, '').sub(%r{/+\z}, '')
    end

    def self.list
      @ecosystems ||= begin
        Dir[Rails.root.join("app", "models", "ecosystem", "*.rb")].sort.each do |file|
          require file unless file.match(/base\.rb$/)
        end
        Ecosystem.constants
          .reject { |ecosystem| ecosystem == :Base }
          .map { |sym| "Ecosystem::#{sym}".constantize }
          .sort_by(&:name)
      end
    end

    def self.format_name(ecosystem)
      return nil if ecosystem.nil?

      find(ecosystem).to_s.demodulize
    end

    def self.find(ecosystem)
      list.find { |p| p.lowercase_name == ecosystem.downcase }
    end

    def self.for_registry(_registry)
      self
    end

    def self.formatted_name
      to_s.demodulize
    end

    def self.lowercase_name
      formatted_name.downcase
    end

    def registry_url(_package, _version = nil)
      nil
    end

    def download_url(_package, _version = nil)
      nil
    end

    def documentation_url(_package, _version = nil)
      nil
    end

    def install_command(_package, _version = nil)
      nil
    end

    def maintainer_url(_maintainer)
      nil
    end

    def check_status_url(package)
      registry_url(package)
    end

    def docker_usage_path(package)
      "#{package.ecosystem}/#{package.name}"
    end

    def check_status(package)
      url = check_status_url(package)
      return nil if url.blank?

      begin
        URI.parse(url)
      rescue URI::InvalidURIError => e
        Rails.logger.warn("Invalid URI for package #{package.id} (#{package.name}): #{url} - #{e.message}")
        return false
      end

      connection = Faraday.new(url) do |faraday|
        faraday.use Faraday::FollowRedirects::Middleware
        faraday.request :instrumentation
        faraday.adapter Faraday.default_adapter
      end

      response = connection.head(url)
      return "removed" if [400, 404, 410].include?(response.status)
      return nil if response.success?

      false
    rescue => e
      Rails.logger.warn("Error checking status for package #{package.id} (#{package.name}): #{e.message}")
      false
    end

    def ecosystem_name(ecosystem)
      find(ecosystem).try(:formatted_name) || ecosystem
    end

    def dependencies_for_version(name, version, package_metadata)
      dependencies_metadata(name, version.number, package_metadata)
    end

    def dependencies_metadata(_name, _version, _package)
      []
    end

    # Only explicitly listed versions have authoritative file lists.
    def artifacts_metadata(_package_metadata)
      nil
    end

    def dependency_json(url, accept: "application/json")
      body = dependency_body(url, accept: accept)
      return nil unless body

      json = Oj.load(body)
      raise DependenciesUnavailable, "Invalid response from #{url}" unless json.is_a?(Hash)
      json
    rescue Oj::ParseError => e
      raise DependenciesUnavailable, e.message
    end

    def dependency_body(url, accept:)
      @dependency_pauses ||= {}
      host = URI(url).host
      retry_at, error_class = @dependency_pauses[host]
      if retry_at && retry_at > Time.current
        raise error_class.new("Dependency requests paused", retry_at: retry_at)
      end

      response = request(url, headers: { "Accept" => accept })
      return nil if [400, 404, 410].include?(response.status)
      if response.status == 429 || (response.status == 503 && response.headers['Retry-After'].present?)
        retry_at = dependency_retry_time(response.headers['Retry-After'].to_s)
        error_class = response.status == 429 ? DependenciesRateLimited : DependenciesUnavailable
        @dependency_pauses[host] = [retry_at, error_class]
        raise error_class.new("HTTP #{response.status} fetching #{url}", retry_at: retry_at)
      end
      raise DependenciesUnavailable, "HTTP #{response.status} fetching #{url}" unless response.success?

      response.body
    rescue Faraday::Error => e
      raise DependenciesUnavailable, e.message
    end

    def dependency_retry_time(value)
      delay = value.match?(/\A\d+\z/) ? value.to_i : (Time.httpdate(value) - Time.current).ceil
      delay.clamp(60, 1.day.to_i).seconds.from_now
    rescue ArgumentError
      1.minute.from_now
    end

    def sync_existing_package(package, &)
      registry.sync_package(package.name, &)
    end

    def sync_validator_version(url, synced_at)
      "#{Digest::SHA256.hexdigest(url)}/#{synced_at.iso8601(6)}"
    end

    def read_sync_validator(package, url)
      validator = Rails.cache.read(['registry-etag', package.id], version: sync_validator_version(url, package.last_synced_at))
      validator if validator && validator[:expires_at] > Time.current
    end

    def write_sync_validator(package, url, validator, synced_at = package.last_synced_at)
      Rails.cache.write(['registry-etag', package.id], validator,
                        version: sync_validator_version(url, synced_at), expires_at: validator[:expires_at])
    end

    def record_unchanged_sync(package, url, validator)
      now = Time.current
      current = registry.packages.active.where(id: package.id, name: package.name, last_synced_at: package.last_synced_at)
      return if current.update_all(last_synced_at: now, last_status_checked_at: now, updated_at: now).zero?

      write_sync_validator(package, url, validator, now)
      RegistryMetrics.record { Appsignal.increment_counter('registry_http_cache_hits', 1, ecosystem: package.ecosystem.to_s.downcase) }
      package
    end

    def fetch_package_metadata(name, version: nil)
      cache_key = [name, version]
      return @last_fetched_metadata if @last_fetched_key == cache_key

      metadata = if version
                   fetch_package_metadata_for_version(name, version)
                 else
                   fetch_package_metadata_uncached(name)
                 end
      @last_fetched_key = cache_key
      @last_fetched_metadata = metadata
    end

    def fetch_package_metadata_for_version(name, _version)
      fetch_package_metadata_uncached(name)
    end

    def package_metadata(name, version: nil)
      map_package_metadata(fetch_package_metadata(name, version: version))
    end

    def handle_missing_package(_name)
      false
    end

    def prepare_batch_sync
      nil
    end

    def prepare_package_batch(_names)
      nil
    end

    def map_dependencies(deps, kind, optional = false, ecosystem = self.class.name.demodulize.downcase)
      deps.map do |k, v|
        {
          package_name: k,
          requirements: v,
          kind: kind,
          optional: optional,
          ecosystem: ecosystem,
        }
      end
    end

    def find_and_map_dependencies(name, version, _package)
      dependencies = find_dependencies(name, version)
      return [] unless dependencies&.any?

      dependencies.map do |dependency|
        dependency = dependency.is_a?(Bibliothecary::Dependency) ? dependency.to_h : dependency.deep_stringify_keys
        {
          package_name: dependency[:name] || dependency["name"],
          requirements: dependency[:requirement] || dependency["requirement"] || "*",
          kind: dependency[:type] || dependency["type"],
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def repo_fallback(repo, homepage)
      repo = "" if repo.nil?
      homepage = "" if homepage.nil?
      repo_url = UrlParser.try_all(repo) rescue ""
      homepage_url = UrlParser.try_all(homepage) rescue ""
      if repo_url.present?
        # Package lookups match the stored URL including its trailing slash.
        return repo if repo == "#{repo_url}/" && ForgeUrlParser::DEFAULT_GITLAB_HOSTS.any? { |host| repo.start_with?("#{host}/") }

        repo_url
      elsif homepage_url.present?
        homepage_url
      else
        repo
      end
    end

    def find_repository_url(urls)
      return nil if urls.nil?
      urls.map do |url|
        UrlParser.try_all(url) rescue nil
      end.compact.reject{|u| u.include?('github.com/sponsors') }.first
    end

    def package_find_names(package_name)
      [package_name]
    end

    def deprecation_info(_name)
      { is_deprecated: false, message: nil }
    end

    def maintainers_metadata(name)
      []
    end

    def purl(package, version = nil)
      params = purl_params(package, version)

      # Add repository_url to qualifiers if non-default registry
      # default: true means it's the default registry for that ecosystem
      # nil or false means it's not the default; ecosystems can opt out
      if @registry.default != true && include_repository_url_in_purl?
        params[:qualifiers] ||= {}
        params[:qualifiers]['repository_url'] = @registry_url
      end

      Purl::PackageURL.new(**params).to_s
    rescue => e
      # invalid encoding or other errors
      nil
    end

    def include_repository_url_in_purl?
      true
    end

    def purl_params(package, version = nil)
      {
        type: purl_type,
        namespace: nil,
        name: package.name.encode('iso-8859-1'),
        version: version.try(:number).try(:encode,'iso-8859-1')
      }
    end

    def purl_type
      self.class.purl_type
    end

    def version_scheme
      purl_type
    end

    def self.purl_type
      name.demodulize.downcase
    end

    def self.legacy_purl_types
      []
    end

    def self.namespace_separator
      '/'
    end

    def self.purl_type_to_ecosystem(purl_type)
      list.find { |p| p.purl_type == purl_type || p.legacy_purl_types.include?(purl_type) }.try(:lowercase_name)
    end

    def self.purl_type_to_namespace_separator(purl_type)
      list.find { |p| p.purl_type == purl_type || p.legacy_purl_types.include?(purl_type) }.try(:namespace_separator)
    end

    def namespace_package_names(namespace)
      []
    end

    def update_existing_versions(package, _versions_metadata)
      return unless respond_to?(:catalog_version_numbers)
      return if package.previously_new_record? || package.status == 'removed'

      # Some importers omit known releases from versions_metadata.
      numbers = catalog_version_numbers(package.name).compact_blank
      package.versions.where(status: 'removed', number: numbers).update_all(status: nil, updated_at: Time.current)
    end

    def with_package_sync_lock(_package_metadata)
      yield
    end

    def after_package_sync
      yield
    end

    def update_dependency_links(_package)
      nil
    end

    # Lets an ecosystem keep metadata it filled in outside the registry index when a sync replaces package metadata
    def merge_existing_metadata(_existing, metadata)
      metadata
    end

    def after_package_synced(_package)
      nil
    end

    REPOS_TAGS_PER_PAGE = 1000

    def sync_tag_backed_versions(package, versions_metadata, complete: nil)
      return if versions_metadata.blank? && complete != true

      remote = versions_metadata.each_with_object({}) do |version, result|
        version = version.with_indifferent_access
        result[version[:number].to_s.downcase] = version
      end
      mark_removed = complete.nil? ? versions_metadata.size < REPOS_TAGS_PER_PAGE : complete
      now = Time.current

      package.versions.select(:id, :number, :status, :published_at, :metadata).find_each do |version|
        incoming = remote[version.number.to_s.downcase]
        if incoming.nil?
          next unless mark_removed
          next if version.status == 'removed'
          version.update_columns(status: 'removed', updated_at: now)
          next
        end

        updates = {}
        updates[:status] = nil if version.status == 'removed'

        incoming_metadata = (incoming[:metadata] || {}).with_indifferent_access
        existing_metadata = (version.metadata || {}).with_indifferent_access
        if incoming_metadata[:sha].present? && incoming_metadata[:sha] != existing_metadata[:sha]
          new_metadata = existing_metadata.merge('sha' => incoming_metadata[:sha])
          new_metadata['download_url'] = incoming_metadata[:download_url] if incoming_metadata[:download_url].present?
          updates[:metadata] = new_metadata
          updates[:published_at] = incoming[:published_at] if incoming[:published_at].present?
        end

        version.update_columns(updates.merge(updated_at: now)) if updates.any?
      end
    end

    def merge_version_metadata(_existing_metadata, new_metadata)
      new_metadata
    end

    def download_and_cache(url, cache_key, ttl: 1.hour)
      cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
      FileUtils.mkdir_p(cache_dir)
      cached_file = cache_dir.join(cache_key)

      if cached_file.exist? && cached_file.mtime > ttl.ago
        return cached_file
      end

      Dir.mktmpdir('index', cache_dir) do |dir|
        downloaded = File.join(dir, 'download')
        RegistryDownload.fetch(url, downloaded)

        if URI.parse(url).path.end_with?('.tar.gz')
          extracted = File.join(dir, 'APKINDEX')
          extracted_ok = system('tar', '-xOzf', downloaded, 'APKINDEX', out: extracted,
                                rlimit_fsize: BoundedArchive::MAX_BUFFERED_BYTES, rlimit_cpu: 120)
          raise RegistryDownload::Failed, 'Missing APKINDEX' unless extracted_ok && File.size?(extracted)

          downloaded = extracted
        end

        File.rename(downloaded, cached_file)
      end
      cached_file
    rescue Faraday::Error, RegistryDownload::Failed, RemoteResponseLimit::Exceeded, URI::InvalidURIError => e
      Rails.logger.error "Failed to download #{url}: #{e.message}"
      nil
    end

    MAX_TARBALL_ENTRY_SIZE = 1.megabyte

    # Reads one file out of a gzipped tarball held in memory, ignoring the top level directory.
    def tarball_entry(body, filename)
      BoundedArchive.each_tar_entry(body) do |entry|
        next unless entry.file? && entry.full_name.split('/', 2).last == filename
        return nil if entry.header.size > MAX_TARBALL_ENTRY_SIZE
        return entry.read
      end
      nil
    end

    def status_from_index(package)
      return if fetch_package_metadata(package.name).present?

      incomplete_index ? false : 'removed'
    end

    def parse_apkindex(file, repository = nil)
      unless file && File.size?(file)
        @incomplete_index = true
        return []
      end

      packages = []
      package = repository ? {'r' => repository} : {}

      BoundedArchive.each_file_line(file) do |line|
        if line.blank?
          packages << package
          package = repository ? {'r' => repository} : {}
        end
        key = line.split(':')[0]
        value = line.split(':')[1..-1].join(':').strip
        package[key] = value if key.present?
      end
      packages << package if package['P'].present?
      packages
    end

    def feed_titles(url)
      # Faraday returns binary bodies, which SimpleRSS fails to encode on any non-ASCII byte
      SimpleRSS.parse(get_raw(url).to_s.dup.force_encoding(Encoding::UTF_8)).items.map(&:title)
    rescue => e
      Rails.logger.warn("Failed to read feed #{url}: #{e.class} #{e.message}")
      []
    end

    def ecosystems_api_url?(url)
      url.scheme == 'https' && url.host.to_s.downcase.end_with?('.ecosyste.ms')
    end

    private

    def get_raw_no_exception(url, options = {})
      resp = request(url, options)
      return nil unless resp.success?
      resp.body
    end

    def get_raw(url, options = {})
      request(url, options).body
    end

    def request(url, options = {})
      options = options.merge(headers: (options[:headers] || {}).merge('User-Agent' => 'packages.ecosyste.ms'))
      api_key = ENV['ECOSYSTEMS_API_KEY']
      connection = Faraday.new url.strip, options do |builder|
        redirect_options = {}
        if api_key && ecosystems_api_url?(builder.url_prefix)
          builder.headers['X-API-Key'] = api_key
          redirect_options[:callback] = lambda do |_previous, following|
            following.request_headers.delete('X-API-Key') unless ecosystems_api_url?(following.url)
          end
        end
        builder.use Faraday::FollowRedirects::Middleware, redirect_options
        yield builder if block_given?

        builder.request :instrumentation
        builder.adapter Faraday.default_adapter, accept_encoding: "gzip"
      end
      connection.get
    end

    def get(url, options = {})
      Oj.load(get_raw(url, options))
    end
    
    def get_html(url, options = {})
      Nokogiri::HTML(get_raw(url, options))
    end

    def get_xml(url, options = {})
      Nokogiri::XML(get_raw(url, options))
    end

    def get_json(url, options = {})
      options.deep_merge!(headers: { "Accept" => "application/json" })
      get(url, options)
    end

    def get_json_array(url, options = {})
      json = get_json(url, options)
      json.is_a?(Array) ? json : []
    end
  end
end

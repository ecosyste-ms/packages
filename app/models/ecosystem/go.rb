module Ecosystem
  class Go < Base
    class PkgsiteUnavailable < StandardError; end

    PKGSITE_API = "https://pkg.go.dev/v1"
    INDEX_API = "https://index.golang.org/index"
    INDEX_PAGE_SIZE = 2_000
    SYNC_MISSING_CURSOR_KEY = "sync_missing_packages_cursor"
    SYNC_RECENT_CURSOR_KEY = "sync_recent_packages_cursor"
    DEFAULT_PROXY_URL = "https://proxy.golang.org/cached-only"
    PKGSITE_COOLDOWN = "packages:#{Rails.env}:pkg.go.dev:cooldown".freeze

    def request(url, options = {})
      return super unless url.start_with?("#{PKGSITE_API}/")

      with_request_cooldown(PKGSITE_COOLDOWN, url) { super }
    end

    def proxy_url
      ENV.fetch('GO_PROXY_URL', DEFAULT_PROXY_URL).delete_suffix('/')
    end

    def self.purl_type
      'golang'
    end

    def purl_params(package, version = nil)
      namespace = package.name.split('/')[0..-2].join('/')
      name = package.name.split('/').last
      {
        type: purl_type,
        namespace: namespace,
        name: name,
        version: version.try(:number).try(:encode,'iso-8859-1')
      }
    end


    def registry_url(package, version = nil)
      "https://pkg.go.dev/#{package.name}#{"@#{version}" if version}"
    end

    def documentation_url(package, version = nil)
      "https://pkg.go.dev/#{package.name}#{"@#{version}" if version}#section-documentation"
    end

    def check_status(package)
      meta = fetch_package_metadata(package.name)
      return nil if meta.is_a?(Hash) && meta[:name].present?
      return "removed" if meta == false
      false
    end

    def install_command(package, version = nil)
      "go get #{package.name}#{"@#{version}" if version}"
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{proxy_url}/#{encode_for_proxy(module_path_for(package))}/@v/#{encode_for_proxy(version.to_s)}.zip"
    end

    def prioritize_version_syncs?
      true
    end

    def historical_sync_budget(period)
      # Leave half the shared host limit for releases arriving between sweeps.
      budget = super
      budget / 2 if budget
    end

    def sync_recent_packages_incrementally?
      true
    end

    def sync_recently_updated_packages_async(period: 15.minutes)
      remaining = @registry.sync_budget(period) || INDEX_PAGE_SIZE
      cursor = @registry.metadata.to_h[SYNC_RECENT_CURSOR_KEY]
      unless cursor
        # Keep the first window available if the initial request fails.
        cursor = { "timestamp" => period.ago.utc.iso8601(9) }
        save_index_cursor(SYNC_RECENT_CURSOR_KEY, cursor)
      end

      while remaining.positive?
        rows = index_versions(cursor)
        events = index_versions_after_cursor(rows, cursor).first(remaining)
        break if events.empty?

        events.each_slice(1_000) do |batch|
          enqueue_recent_versions(batch)
          cursor = index_cursor_for(batch.last)
          save_index_cursor(SYNC_RECENT_CURSOR_KEY, cursor)
        end
        remaining -= events.size
        break if rows.size < INDEX_PAGE_SIZE
      end
    end

    def enqueue_recent_versions(rows)
      pairs = rows.map { |row| [row.fetch("Path"), row.fetch("Version")] }.uniq
      names, numbers = pairs.transpose
      existing = @registry.packages.joins(:versions)
        .where(name: names.uniq, versions: { number: numbers.uniq })
        .pluck(:name, 'versions.number')
      jobs = (pairs - existing).map { |name, version| [@registry.id, name, version] }
      return if jobs.empty?

      # Sidekiq leaves a nil ID for each version already covered by a unique job lock.
      ids = SyncPackageVersionWorker.perform_bulk(jobs)
      raise "Incomplete Go version enqueue" unless ids.is_a?(Array) && ids.size == jobs.size
    end

    def sync_missing_packages_incrementally?
      true
    end

    def sync_missing_packages_async
      cursor = sync_missing_packages_cursor
      latest_by_path = {}
      next_cursor = cursor

      loop do
        rows = index_versions(cursor)
        break if rows.empty?

        new_rows = index_versions_after_cursor(rows, cursor)
        break if new_rows.empty?

        new_rows.each do |row|
          latest_by_path[row["Path"]] = row if row["Path"].present? && row["Version"].present?
        end
        next_cursor = index_cursor_for(new_rows.last)
        break if rows.length < INDEX_PAGE_SIZE || next_cursor == cursor

        cursor = next_cursor
      end

      enqueued = enqueue_missing_package_versions(latest_by_path)
      save_sync_missing_packages_cursor(next_cursor)
      enqueued
    rescue => e
      Rails.logger.error("Error syncing missing Go packages for registry #{@registry.id}: #{e.message}")
      0
    end

    def sync_missing_packages_cursor
      cursor = @registry.metadata.to_h[SYNC_MISSING_CURSOR_KEY]
      return cursor if cursor.is_a?(Hash) && cursor["timestamp"].present?

      {"timestamp" => 1.day.ago.utc.iso8601(9)}
    end

    def index_versions(cursor)
      url = "#{INDEX_API}?since=#{cursor.fetch("timestamp")}&limit=#{INDEX_PAGE_SIZE}"
      response = request(url)
      raise "Go index returned #{response.status}" unless response.success?

      response.body.split("\n").filter_map do |row|
        Oj.load(row) unless row.blank?
      end
    end

    def index_versions_after_cursor(rows, cursor)
      return rows unless cursor["path"].present? && cursor["version"].present?

      cursor_index = rows.index do |row|
        row["Timestamp"] == cursor["timestamp"] &&
          row["Path"] == cursor["path"] &&
          row["Version"] == cursor["version"]
      end
      cursor_index ? rows.drop(cursor_index + 1) : rows
    end

    def enqueue_missing_package_versions(latest_by_path)
      return 0 if latest_by_path.empty?

      existing_names = Set.new
      latest_by_path.keys.each_slice(1_000) do |names|
        existing_names.merge(@registry.packages.where(name: names).pluck(:name))
      end

      jobs = latest_by_path.filter_map do |name, row|
        [@registry.id, name, row["Version"]] unless existing_names.include?(name)
      end
      jobs.each_slice(1_000) { |batch| SyncPackageVersionWorker.perform_bulk(batch) }
      jobs.length
    end

    def index_cursor_for(row)
      {
        "timestamp" => row.fetch("Timestamp"),
        "path" => row.fetch("Path"),
        "version" => row.fetch("Version")
      }
    end

    def save_sync_missing_packages_cursor(cursor)
      save_index_cursor(SYNC_MISSING_CURSOR_KEY, cursor)
    end

    def save_index_cursor(key, cursor)
      # The recent and missing tasks can hold different snapshots of registry metadata.
      @registry.with_lock do
        @registry.update!(metadata: @registry.metadata.to_h.merge(key => cursor))
      end
    end

    def all_package_names
      names = []
      pkgs = get_raw(INDEX_API).split("\n").map{|row| Oj.load(row)}
      names += pkgs.map{|j| j['Path' ]}
      since = pkgs.last['Timestamp']

      while 
        pkgs = get_raw("#{INDEX_API}?since=#{since}").split("\n").map{|row| Oj.load(row)}
        break if pkgs.last['Timestamp'] == since
        since = pkgs.last['Timestamp']
        names += pkgs.map{|j| j['Path' ]}
      end

      names.uniq
    rescue
      []
    end

    def recently_updated_package_names
      get_raw("#{INDEX_API}?since=#{Time.now.utc.beginning_of_day.to_fs(:iso8601)}").split("\n").map{|row| Oj.load(row)['Path']}.uniq
    rescue
      []
    end

    def sync_subpackages_async(package)
      return if package.repository_url.blank? || package.latest_release_number.blank?
      return if package.metadata.to_h['module_path'].present?

      scope = @registry.packages.active
        .where('LOWER(repository_url) = ?', package.repository_url.downcase)
        .where("metadata->>'module_path' = ?", package.name)
        .where.not(id: package.id)
        .where('latest_release_number IS DISTINCT FROM ?', package.latest_release_number)

      batch_size = [[@registry.sync_budget(15.minutes) || 25, 25].min, 1].max
      spacing = [15.minutes.to_f / batch_size, @registry.rate_limit ? 1.0 / @registry.rate_limit : 0].max
      next_sync_at = Time.now.to_f
      scope.in_batches(of: batch_size) do |batch|
        args = batch.pluck(:name).map { |name| [@registry.id, name, true] }
        next if args.empty?

        times = args.map do
          scheduled_at = next_sync_at
          next_sync_at += spacing
          scheduled_at
        end
        SyncPackageWorker.perform_bulk(args, at: times)
      end
    end

    def fetch_package_metadata_uncached(name)
      @indexed_mod = {}
      package = fetch_package_metadata_from_pkgsite(name)
      if package
        path = package[:module_path] || name
        return package if path == 'std' && package.dig(:module, 'isStandardLibrary')
        version = package[:version] || package.dig(:module, 'version')
      else
        return nil unless name.split('/').first.include?('.')
        resp = request("#{proxy_url}/#{encode_for_proxy(name)}/@latest")
        if [400, 404, 410].include?(resp.status)
          list = request("#{proxy_url}/#{encode_for_proxy(name)}/@v/list")
          return false if [400, 404, 410].include?(list.status) || (list.success? && list.body.blank?)
        end
        return nil unless resp.success?

        path = name
        version = Oj.load(resp.body)['Version']
        package = { name: name, version: version, repository_url: UrlParser.try_all(name) }
      end
      return nil if version.blank?
      return package if valid_module_version?(path, version)
      return nil unless @indexed_mod[[path, version]] == false

      # A renamed module can still have valid releases under its former path.
      return nil if package[:module_path]
      fallback = proxy_tags(path).excluding(version).first(10).find { |tag| valid_module_version?(path, tag) }
      { name: name, version: fallback, repository_url: UrlParser.try_all(name) } if fallback
    rescue RateLimited
      raise
    rescue StandardError
      nil
    end

    def fetch_package_metadata_from_pkgsite(name)
      resp = request("#{PKGSITE_API}/module/#{name}?licenses=true")
      if resp.success?
        mod = Oj.load(resp.body)
        return { name: name, module: mod }.merge(synopsis_metadata(name))
      end

      package = fetch_pkgsite_package(name)
      module_path = package&.fetch('modulePath', nil)
      standard_library = module_path == 'std' && package['isStandardLibrary']
      return nil if module_path.blank? || !(standard_library || name.start_with?("#{module_path}/"))

      resp = request("#{PKGSITE_API}/module/#{module_path}?licenses=true")
      return nil unless resp.success?

      {
        name: name,
        module: Oj.load(resp.body),
        module_path: module_path,
        synopsis: package['synopsis'],
        version: package['version']
      }
    rescue RateLimited
      raise
    rescue
      nil
    end

    def fetch_package_metadata_for_version(name, version)
      @indexed_mod = {}
      return false unless valid_module_version?(name, version)

      package = fetch_package_metadata_from_pkgsite(name)
      package = nil if package&.dig(:module_path)
      package ||= { name: name, repository_url: UrlParser.try_all(name) }
      package.merge(version: version)
    end

    def valid_module_version?(name, version)
      @indexed_mod ||= {}
      key = [name, version]
      return !!@indexed_mod[key] if @indexed_mod.key?(key)

      resp = request("#{proxy_url}/#{encode_for_proxy(name)}/@v/#{encode_for_proxy(version)}.mod")
      return false if [400, 404, 410].include?(resp.status)
      raise "Go proxy returned #{resp.status} for #{name}@#{version}.mod" unless resp.success?

      declared_name = module_path_from_go_mod(resp.body)
      if declared_name.blank?
        Rails.logger.warn("Go module #{name}@#{version} has no module directive")
        return false
      end
      if declared_name != name
        Rails.logger.info("Ignoring alternative Go module path #{name}@#{version}; go.mod declares #{declared_name}")
        @indexed_mod[key] = false
        return false
      end

      # Dependency extraction can reuse the manifest just validated for this exact version.
      @indexed_mod[key] = resp.body if @indexed_mod.size < 100
      true
    end

    def module_path_from_go_mod(contents)
      contents.each_line do |line|
        match = line.match(/\A\s*module\s+(?:"([^"]+)"|`([^`]+)`|(\S+))/)
        return match.captures.compact.first if match
      end
      nil
    end

    def synopsis_metadata(name)
      key = ['go-missing-synopsis', name]
      return {} if Rails.cache.read(key)

      package = fetch_pkgsite_package(name) do |status|
        Rails.cache.write(key, true, expires_in: 5.minutes) if status == 404
      end
      { synopsis: package&.fetch('synopsis', nil) }
    end

    def fetch_pkgsite_package(name)
      resp = request("#{PKGSITE_API}/package/#{name}")
      yield resp.status if block_given?
      return nil unless resp.success?
      Oj.load(resp.body)
    rescue RateLimited
      raise
    rescue
      nil
    end

    def map_package_metadata(package)
      return false unless package
      metadata = if package[:module]
                   mod = package[:module]
                   url = mod['repoUrl']
                   licenses = Array(mod['licenses']).flat_map { |l| l['types'] }.compact.uniq.join(',')

                   {
                     name: package[:name],
                     licenses: licenses,
                     repository_url: url,
                     homepage: url,
                     namespace: package[:name].split('/')[0..-2].join('/')
                   }
                 else
                   { name: package[:name], repository_url: UrlParser.try_all(package[:name]) }
                 end
      metadata[:description] = package[:synopsis] if package.key?(:synopsis)
      if package[:module_path].present? && package[:module_path] != package[:name]
        metadata[:metadata] = { 'module_path' => package[:module_path] }
      elsif package[:module] || package[:version]
        metadata[:metadata] = nil
      end
      metadata[:version] = package[:version] if package[:version].present?
      metadata
    end

    def indexed_version_metadata(name, version)
      mod = fetch_package_metadata(name, version: version)[:module]
      mod = fetch_indexed_module(name, version) unless matching_module?(mod, name, version)
      if matching_module?(mod, name, version) && (time = indexed_timestamp(mod['commitTime']))
        return { number: version, published_at: time, status: version_status(mod) }
      end

      info = get_version(name, version)
      time = indexed_timestamp(info['Time']) if info.is_a?(Hash) && info['Version'] == version
      raise "Missing Go proxy metadata for #{name}@#{version}" unless time

      { number: version, published_at: time, status: nil }
    end

    def matching_module?(mod, name, version)
      mod.is_a?(Hash) && mod['path'] == name && mod['version'] == version
    end

    def fetch_indexed_module(name, version)
      response = request("#{PKGSITE_API}/module/#{name}?version=#{CGI.escape(version)}")
      if response.status == 408 || response.status >= 500
        raise PkgsiteUnavailable, "pkg.go.dev returned #{response.status} for #{name}@#{version}"
      end

      Oj.load(response.body) if response.success?
    rescue Oj::ParseError
      nil
    end

    def indexed_timestamp(value)
      Time.iso8601(value) if value.is_a?(String)
    rescue ArgumentError
      nil
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      existing_version_numbers = existing_version_numbers.to_set
      name = module_path_for(pkg_metadata)
      subpackage = name != pkg_metadata[:name]
      relevant_versions = Set.new(existing_version_numbers)
      relevant_versions << pkg_metadata[:version] if pkg_metadata[:version].present?
      items = fetch_all_versions(name)
      versions = if items.empty?
                   versions_from_proxy(
                     name,
                     subpackage ? [] : existing_version_numbers,
                     only: subpackage ? relevant_versions : nil
                   )
                 else
                   items.filter_map do |item|
                     next unless item['modulePath'] == name
                     next if subpackage && !relevant_versions.include?(item['version'])
                     status = version_status(item)
                     next if !subpackage && existing_version_numbers.include?(item['version']) && status.nil?

                     {
                       number: item['version'],
                       published_at: item['commitTime'],
                       status: status
                     }
                   end
                 end

      discovered_version = pkg_metadata[:version]
      if discovered_version.present? &&
          (subpackage || !existing_version_numbers.include?(discovered_version)) &&
          versions.none? { |item| item[:number] == discovered_version }
        versions << {
          number: discovered_version,
          published_at: get_version(name, discovered_version).fetch('Time', nil),
          status: nil
        }
      end
      return versions if name == 'std'

      versions.select do |item|
        existing_version_numbers.include?(item[:number]) || valid_module_version?(name, item[:number])
      rescue StandardError => error
        Rails.logger.warn("Could not verify Go module #{name}@#{item[:number]}: #{error.message}")
        false
      end
    rescue RateLimited
      raise
    rescue StandardError
      []
    end

    def update_existing_versions(package, versions_metadata)
      return if package.metadata.to_h['module_path'].blank?

      active_numbers = versions_metadata.filter_map do |version|
        version = version.with_indifferent_access
        version[:number].to_s if version[:status].nil?
      end
      return if active_numbers.empty?

      package.versions.where(number: active_numbers, status: 'removed')
        .update_all(status: nil, updated_at: Time.current)
    end

    def fetch_all_versions(name)
      items = []
      token = nil
      loop do
        url = "#{PKGSITE_API}/versions/#{name}?limit=1000"
        url += "&token=#{token}" if token
        resp = request(url)
        return items unless resp.success?
        page = Oj.load(resp.body)
        items.concat(Array(page['items']))
        token = page['nextPageToken']
        break if token.blank?
      end
      items
    end

    def version_status(item)
      return 'retracted' if item['retracted']
      return 'deprecated' if item['deprecated']
      nil
    end

    def proxy_tags(name)
      resp = request("#{proxy_url}/#{encode_for_proxy(name)}/@v/list")
      return [] unless resp.success?

      resp.body.lines.map(&:strip).reject(&:empty?).sort_by do |tag|
        version = tag.delete_prefix('v').split('+').first
        Gem::Version.correct?(version) ? Gem::Version.new(version) : Gem::Version.new('0')
      end.reverse
    end

    def versions_from_proxy(name, existing_version_numbers, only: nil)
      proxy_tags(name)
        .select { |v| only.nil? || only.include?(v) }
        .reject { |v| existing_version_numbers.include?(v) }
        .first(50).map do |v|
          {
            number: v,
            published_at: get_version(name, v).fetch('Time', nil),
            status: nil
          }
        end
    end

    def dependencies_metadata(name, version, package_metadata)
      # Go proxy spec: https://golang.org/cmd/go/#hdr-Module_proxy_protocol
      name = module_path_for(package_metadata) if package_metadata
      return [] if name == 'std'
      go_mod_file = @indexed_mod&.fetch([name, version], nil)
      unless go_mod_file
        resp = request("#{proxy_url}/#{encode_for_proxy(name)}/@v/#{encode_for_proxy(version)}.mod")
        return [] unless resp.status == 200

        go_mod_file = resp.body
        return [] unless module_path_from_go_mod(go_mod_file) == name
      end

      # Consumers of a module ignore its replace directives.
      directives = Bibliothecary::Parsers::Go.parse_go_mod_categorized_deps(go_mod_file, 'go.mod')
      directives.fetch('require').map do |dep|
        {
          package_name: dep.name,
          requirements: dep.requirement&.delete("\u0000"),
          kind: dep.type,
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def get_version(package_name, version)
      get_json("#{proxy_url}/#{encode_for_proxy(package_name)}/@v/#{encode_for_proxy(version)}.info") rescue {}
    end

    def module_path_for(package)
      package[:metadata].to_h['module_path'].presence || package[:name]
    end

    # will convert a string with capital letters and replace with a "!" prepended to the lowercase letter
    # this is needed to follow the goproxy protocol and find versions correctly for modules with capital letters in them
    # https://go.dev/ref/mod#goproxy-protocol
    def encode_for_proxy(str)
      return '' if str.nil?
      str.gsub(/[A-Z]/) { |s| "!#{s.downcase}" }
    end
  end
end

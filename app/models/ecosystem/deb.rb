# frozen_string_literal: true
module Ecosystem
  class Deb < Base
    def sync_in_batches?
      true
    end

    def sync_maintainers_inline?
      true
    end

    def has_dependent_repos?
      false
    end

    def version_scheme
      'deb'
    end

    def purl_params(package, version = nil)
      {
        type: version_scheme,
        namespace: purl_namespace,
        name: package.name.encode('iso-8859-1'),
        version: version.try(:number).try(:encode, 'iso-8859-1'),
        qualifiers: { 'arch' => 'source', 'distro' => distro_qualifier }
      }
    end

    def docker_usage_path(package)
      return super unless @registry.ecosystem == 'deb'

      "deb/#{ERB::Util.url_encode("#{purl_namespace}/#{package.name}")}"
    end

    def registry_url(package, version = nil)
      directory = (version || package).metadata['directory']
      directory.present? ? "#{mirror_url}/#{directory}/" : @registry.url
    end

    def download_url(package, version)
      return nil unless version.present?
      component = package.metadata['component'] || 'main'
      name = package.name
      version_metadata = version.metadata.to_h
      mirror = security_suite?(version_metadata['suite']) ? security_mirror_url : mirror_url
      # Directory from the Sources entry is the real pool path, e.g. pool/updates/main/o/openssl on Debian's security mirror
      directory = version_metadata['directory'].presence || "pool/#{component}/#{package_pool_prefix(name)}/#{name}"
      filename = if version_metadata.key?('source_files')
                   source_archive(name, version.number, version_metadata['source_files'])
                 else
                   "#{name}_#{version.number}.orig.tar.gz"
                 end
      "#{mirror}/#{directory}/#{filename}" if filename
    end

    def check_status(package)
      'removed' unless fetch_package_metadata(package.name)
    end

    def handle_missing_package(name)
      @registry.packages.find_by(name: name)&.check_status(after_failed_sync: true)
      false
    end

    def install_command(package, version = nil)
      "apt-get install #{package.name}"
    end

    # A release publishes into its own suite plus -updates (stable updates and point release fixes) and
    # -security, so a version only in -security is still one the distribution published for that release
    def suites
      codename = registry_codename
      return [] unless codename.present?
      return [{ mirror: mirror_url, suite: codename }] if @registry.metadata['single_suite']

      [
        { mirror: mirror_url, suite: codename },
        { mirror: mirror_url, suite: "#{codename}-updates" },
        { mirror: security_mirror_url, suite: security_suite_name }
      ]
    end

    def security_mirror_url
      @registry.metadata['security_mirror'] || @registry.metadata[:security_mirror] || default_security_mirror_url
    end

    def default_security_mirror_url
      mirror_url
    end

    def security_suite_name
      @registry.metadata['security_suite'] || @registry.metadata[:security_suite] || "#{registry_codename}-security"
    end

    def security_suite?(suite)
      suite.present? && suite == security_suite_name
    end

    def fetch_packages_for_component(component, suite: nil)
      suite ||= suites.first
      return [] if suite.blank?

      cached_file = download_sources(suite, component)
      unless cached_file
        return [] unless published_components(suite).include?(component)
        raise IncompleteSources, "Missing Sources for #{suite[:suite]} #{component}"
      end
      parse_sources(cached_file, component).each { |entry| entry[:suite] = suite[:suite] }
    end

    def published_components(suite)
      @published_components ||= {}
      @published_components[suite] ||= begin
        release = request("#{suite[:mirror]}/dists/#{suite[:suite]}/Release")
        line = release.body.to_s.each_line.find { |field| field.start_with?('Components:') }
        names = line.to_s.delete_prefix('Components:').split.map { |component| File.basename(component) }
        raise IncompleteSources, "Missing Components in #{suite[:suite]} Release" unless release.success? && names.include?('main')

        names
      end
    end

    # Main suites publish Sources.gz, the -security and -updates suites of recent Debian releases only Sources.xz
    def download_sources(suite, component)
      base = "#{suite[:mirror]}/dists/#{suite[:suite]}/#{component}/source/Sources"
      # escape the slash so the legacy buster/updates security suite can't share buster-updates' cache file
      cache_key = "#{purl_namespace}-#{suite[:suite].gsub('/', '%2F')}-#{component}"
      download_and_cache("#{base}.gz", cache_key) || download_and_cache("#{base}.xz", cache_key)
    end

    class IncompleteSources < StandardError; end
    class SourcesDecompressionError < IncompleteSources; end

    GZIP_MAGIC = "\x1F\x8B".b
    XZ_MAGIC = "\xFD7zXZ\x00".b

    def open_sources(file_path, &block)
      magic = File.binread(file_path, 6).to_s
      if magic.start_with?(GZIP_MAGIC)
        Zlib::GzipReader.open(file_path, &block)
      elsif magic.start_with?(XZ_MAGIC)
        result = IO.popen(['xz', '--memlimit-decompress=256MiB', '--decompress', '--stdout', file_path.to_s], &block)
        # IO.popen doesn't raise when xz fails part way, so a truncated index would pass as a short one
        raise SourcesDecompressionError, "xz failed to decompress #{file_path} (#{$?})" unless $?.success?
        result
      else
        raise SourcesDecompressionError, "Unexpected Sources format in #{file_path}"
      end
    end

    def parse_sources(file_path, component)
      # Stream the Sources file line-by-line to avoid loading
      # multi-gigabyte uncompressed content into memory at once
      results = []
      current_entry = []

      open_sources(file_path) do |gz|
        BoundedArchive.each_line(gz) do |line|
          if line.strip.empty?
            unless current_entry.empty?
              entry_text = current_entry.join("\n")
              results << parse_source_entry(entry_text, component)
              current_entry = []
            end
          else
            current_entry << line.chomp
          end
        end

        # Handle last entry if file doesn't end with blank line
        unless current_entry.empty?
          entry_text = current_entry.join("\n")
          results << parse_source_entry(entry_text, component)
        end
      end

      results
    end

    def parse_source_entry(entry, component)
      data = {}
      source_files = {}
      current_key = nil

      entry.each_line(chomp: true) do |line|
        if line.start_with?(' ', "\t")
          case current_key
          when 'Files', 'Checksums-Sha256'
            digest, size, filename = line.split
            next unless filename&.match?(/\A[\w.+~-]+\z/) && size.match?(/\A\d+\z/)
            source_files[filename] ||= (digest.downcase if current_key == 'Checksums-Sha256' && digest.match?(/\A\h{64}\z/))
          when 'Binary', 'Build-Depends', 'Build-Depends-Indep', 'Build-Depends-Arch', 'Go-Import-Path'
            data[current_key] = "#{data[current_key]} #{line.strip}"
          end
        else
          current_key, _, value = line.partition(':')
          data[current_key] = value.strip
        end
      end

      raise IncompleteSources, 'Sources entry missing Package or Version' if data['Package'].blank? || data['Version'].blank?

      {
        name: data['Package'],
        version: data['Version'],
        source_files: source_files,
        homepage: data['Homepage'],
        repository_url: vcs_browser_url(data['Vcs-Browser']),
        section: data['Section'],
        metadata: {
          component: component,
          architecture: data['Architecture'],
          priority: data['Priority'],
          binary: data['Binary'],
          standards_version: data['Standards-Version'],
          directory: data['Directory'],
          maintainer: data['Maintainer'],
          build_depends: data['Build-Depends'],
          build_depends_indep: data['Build-Depends-Indep'],
          build_depends_arch: data['Build-Depends-Arch'],
        }.tap do |metadata|
          if data['Go-Import-Path'].present?
            metadata[:go_import_paths] = data['Go-Import-Path'].scan(/[^,\s]+/).uniq
          end
        end
      }
    end

    # Vcs-Browser can carry clone arguments after the url ("https://... -b branch") or an unexpanded
    # template ("https://.../{{source}}")
    def vcs_browser_url(value)
      url = value.to_s.split.first
      return if url.nil?

      URI.parse(url)
      url
    rescue URI::Error
      Appsignal.increment_counter('deb_invalid_vcs_browser', 1)
      nil
    end

    def packages
      @packages ||= begin
        raise IncompleteSources, 'No Sources suites configured' if suites.empty?
        @published_components = {}
        suites.flat_map do |suite|
          components.flat_map { |component| fetch_packages_for_component(component, suite: suite) }
        end
      end
    end

    def prepare_batch_sync
      packages_by_name
    end

    # One entry per source package, described by its newest version, with every version the release
    # published across its suites in :versions
    def packages_by_name
      @packages_by_name ||= packages.group_by { |p| p[:name] }.transform_values { |entries| merge_suite_entries(entries) }
    end

    def merge_suite_entries(entries)
      entries = entries.select { |entry| entry[:version].present? }.presence || entries
      newest = entries.max { |a, b| compare_deb_versions(a[:version], b[:version]) }
      versions = entries.uniq { |entry| entry[:version] }.map do |entry|
        { number: entry[:version], suite: entry[:suite], metadata: entry[:metadata], source_files: entry[:source_files] }
      end
      newest.merge(versions: versions)
    end

    def compare_deb_versions(a, b)
      Vers.compare_with_scheme(a.to_s, b.to_s, version_scheme)
    rescue StandardError
      a.to_s <=> b.to_s
    end

    def catalog_version_numbers(name)
      data = packages_by_name[name]
      data ? suite_versions(data).pluck(:number) : []
    end

    def all_package_names
      packages_by_name.keys
    end

    def recently_updated_package_names
      []
    end

    def fetch_package_metadata_uncached(name)
      packages_by_name[name]
    end

    def map_package_metadata(pkg_metadata)
      return false if pkg_metadata.blank? || pkg_metadata[:name].blank?

      {
        name: pkg_metadata[:name],
        homepage: pkg_metadata[:homepage],
        repository_url: repo_fallback(pkg_metadata[:repository_url], pkg_metadata[:homepage]),
        keywords_array: pkg_metadata[:section].present? ? [pkg_metadata[:section]] : [],
        namespace: pkg_metadata.dig(:metadata, :component),
        metadata: (pkg_metadata[:metadata] || {}).merge(homepage_upstream_repository(pkg_metadata[:homepage]))
      }
    end

    # repository_url is the packaging repository (Vcs-Browser), so the upstream project is kept separately in
    # metadata, from debian/upstream/metadata or debian/copyright when they have it and Homepage otherwise
    PACKAGING_UPSTREAM_SOURCES = %w[debian/upstream/metadata debian/copyright].freeze

    class UpstreamForgeUrlParser < ForgeUrlParser
      DEFAULT_GITLAB_HOSTS = (ForgeUrlParser::DEFAULT_GITLAB_HOSTS + %w[https://invent.kde.org]).freeze
    end

    def homepage_upstream_repository(homepage)
      url = repository_from(homepage)
      url.present? ? { upstream_repository_url: url, upstream_repository_source: 'homepage' } : {}
    end

    # The Sources index doesn't carry the packaging files, so their upstream repository is fetched in the
    # background and kept across syncs until the package has a new version to check
    def merge_existing_metadata(existing, metadata)
      existing = existing.to_h.stringify_keys
      metadata = metadata.to_h.stringify_keys
      metadata['upstream_repository_checked'] = existing['upstream_repository_checked'] if existing['upstream_repository_checked'].present?
      if PACKAGING_UPSTREAM_SOURCES.include?(existing['upstream_repository_source'])
        metadata.merge!(existing.slice('upstream_repository_url', 'upstream_repository_source'))
      end
      if metadata['upstream_repository_url'].present? && metadata['upstream_repository_url'] == existing['upstream_repository_url']
        metadata.merge!(existing.slice('upstream_repository_id'))
      end
      metadata
    end

    def after_package_synced(package)
      resolve_upstream_repository_async(package)
      return if package.latest_release_number.blank?
      return if package.metadata.to_h['upstream_repository_checked'] == package.latest_release_number

      UpdateUpstreamRepositoryWorker.perform_async(package.id)
    end

    def resolve_upstream_repository_async(package)
      metadata = package.metadata.to_h
      return if metadata['upstream_repository_url'].blank? || Repository.valid_id?(metadata['upstream_repository_id'])

      ResolveUpstreamRepositoryWorker.perform_async(package.id)
    end

    def update_upstream_repository(package)
      version = package.latest_release_number
      return if version.blank?

      url, source = packaging_upstream_repository(package, version)
      package.with_lock do
        return if package.latest_release_number != version

        metadata = upstream_metadata(package, url, source)
        metadata.delete('upstream_repository_id') if metadata['upstream_repository_url'] != package.metadata.to_h['upstream_repository_url']
        metadata['upstream_repository_checked'] = version
        package.update_upstream_metadata(metadata)
      end
      resolve_upstream_repository_async(package)
    end

    def upstream_metadata(package, url, source)
      metadata = package.metadata.to_h.stringify_keys
      if url
        metadata.merge!('upstream_repository_url' => url, 'upstream_repository_source' => source)
      elsif PACKAGING_UPSTREAM_SOURCES.include?(metadata['upstream_repository_source'])
        metadata.merge!(homepage_upstream_repository(package.homepage).stringify_keys.presence || { 'upstream_repository_url' => nil, 'upstream_repository_source' => nil })
      elsif metadata['upstream_repository_url'].blank?
        metadata.merge!(homepage_upstream_repository(package.homepage).stringify_keys)
      end
      metadata
    end

    def packaging_upstream_repository(package, version)
      forbidden = nil
      upstream_metadata = fetch_packaging_file(package, version, 'debian/upstream/metadata') { |error| forbidden = error }
      url = upstream_metadata_repository(upstream_metadata)
      return [url, 'debian/upstream/metadata'] if url
      if forbidden && package.metadata.to_h['upstream_repository_source'] == 'debian/upstream/metadata'
        raise forbidden
      end

      copyright = fetch_packaging_file(package, version, 'debian/copyright') { |error| forbidden = error }
      url = copyright_source_repository(copyright)
      return [url, 'debian/copyright'] if url

      raise forbidden if forbidden
      nil
    end

    def fetch_packaging_file(package, version, path)
      urls = packaging_file_urls(package, version, path)
      urls.each do |url|
        response = url.start_with?('https://salsa.debian.org/') ? request_salsa(url) : request(url)
        return response.body if response.success? && response.body.present?
        if response.status == 403
          raise PackagingFileForbidden, "#{url} returned HTTP 403" unless url.start_with?('https://sources.debian.org/')

          error = SourcesForbidden.new("#{url} returned HTTP 403")
          raise error if url == urls.last

          yield error
          next
        end
        raise PackagingFileError, "#{url} returned HTTP #{response.status}" unless response.success? || response.status == 404
      end
      nil
    end

    class PackagingFileError < StandardError; end
    class PackagingFileForbidden < PackagingFileError; end
    class SourcesForbidden < PackagingFileForbidden; end
    class SalsaRateLimited < PackagingFileError; end

    SALSA_COOLDOWN = "packages:#{Rails.env}:salsa.debian.org:cooldown".freeze

    def request_salsa(url)
      raise SalsaRateLimited, 'Salsa cooldown active' if RequestCooldown.remaining(SALSA_COOLDOWN).positive?

      response = request(url)
      return response unless response.status == 429

      delay = salsa_retry_delay(response.headers['retry-after'].to_s)
      RequestCooldown.pause(SALSA_COOLDOWN, delay)
      raise SalsaRateLimited, "#{url} returned HTTP 429"
    end

    def salsa_retry_delay(value)
      seconds = value.match?(/\A\d+\z/) ? value.to_i : (Time.httpdate(value) - Time.current).ceil
      seconds.positive? ? seconds : 15.minutes.to_i
    rescue ArgumentError
      15.minutes.to_i
    end

    # salsa.debian.org packaging repositories serve raw files at their default branch. Projects can sit in nested
    # groups (python-team/packages/foo) and Vcs-Browser sometimes points at a page inside the project (/-/tree/...)
    SALSA_PROJECT = %r{\Ahttps://salsa\.debian\.org/[^/]+(?:/[^/]+)+\z}

    def packaging_file_urls(package, version, path)
      browser = vcs_browser_url(package.read_attribute(:repository_url).to_s.sub(%r{/-/.*\z}, ''))
      project = browser.to_s.partition(/[?#]/).first.chomp('/')
      return [] unless project.match?(SALSA_PROJECT)

      repo, _, tree = project.partition('/tree/')
      return ["#{repo.delete_suffix('.git')}/-/raw/#{tree}/#{path}"] if tree.present? && repo.match?(SALSA_PROJECT)

      ["#{project.delete_suffix('.git')}/-/raw/HEAD/#{path}"]
    end

    # Repository-Browse is the web page, Repository may be a clone url, UrlParser turns either into the repository url
    def upstream_metadata_repository(body)
      return if body.blank?

      fields = begin
        YAML.safe_load(body)
      rescue Psych::Exception
        nil
      end
      fields = body.scan(/^(Repository(?:-Browse)?):[ \t]*(\S+)/).to_h unless fields.is_a?(Hash)

      fields.values_at('Repository-Browse', 'Repository').each do |value|
        url = repository_from(value)
        return url if url
      end
      nil
    end

    # Only the header paragraph of a machine readable debian/copyright has the Source field
    def copyright_source_repository(body)
      return if body.blank?

      header = body.split(/\n[ \t]*\n/, 2).first.to_s
      source = header.lines.drop_while { |line| !line.start_with?('Source:') }
      return if source.empty?

      field = [source.first.delete_prefix('Source:')] + source.drop(1).take_while { |line| line.start_with?(' ', "\t") }
      field.join(' ').scan(%r{https?://\S+|git://\S+}).each do |value|
        url = repository_from(value)
        return url if url
      end
      nil
    end

    def repository_from(value)
      return unless value.is_a?(String) && value.present?

      UrlParser.try_all(value.strip, forge_parser: UpstreamForgeUrlParser) rescue nil
    end

    def source_archive(name, number, files)
      version = number.sub(/\A\d+:/, '')
      upstream = version.sub(/-[^-]+\z/, '')
      stems = ["#{name}_#{upstream}.orig.tar", "#{name}_#{version}.tar"]
      files.each_key.find { |file| stems.include?(File.basename(file, '.*')) }
    end

    BUILD_FIELDS = { build_depends: 'build', build_depends_indep: 'build-indep', build_depends_arch: 'build-arch' }.freeze

    def versions_metadata(pkg_metadata, _existing_version_numbers = [])
      data = fetch_package_metadata(pkg_metadata[:name])
      return [] if data.blank? || data[:version].blank?

      suite_versions(data).map do |version|
        fields = version[:metadata]
        files = version[:source_files]
        archive = source_archive(data[:name], version[:number], files) if files
        checksum = files[archive] if archive
        {
          number: version[:number],
          integrity: ("sha256-#{checksum}" if checksum),
          metadata: {
            architecture: fields[:architecture],
            suite: version[:suite],
            directory: fields[:directory],
            binary: fields[:binary],
            source_files: files,
            build_dependencies: fields.slice(*BUILD_FIELDS.keys).compact
          }.compact
        }
      end
    end

    def update_existing_versions(package, versions_metadata)
      incoming = versions_metadata.index_by { |entry| entry[:number] }
      package.versions.where(number: incoming.keys).find_each do |version|
        entry = incoming.fetch(version.number)
        version.with_lock do
          version.status = nil if version.status == 'removed'
          metadata = version.metadata.to_h.merge(entry[:metadata].deep_stringify_keys)
          formulas = metadata['build_dependencies']
          if version.metadata.to_h['build_dependencies'] != formulas || (formulas.present? && !version.dependencies.exists?)
            refresh_build_dependencies(version, formulas)
          end
          previous_archive = download_url(package, version) if version.integrity.present?
          version.metadata = metadata
          if entry[:integrity].present?
            version.integrity = entry[:integrity]
          elsif previous_archive.nil? || previous_archive != download_url(package, version)
            version.integrity = nil
          end
          version.save! if version.changed?
        end
      end
    end

    def refresh_build_dependencies(version, formulas)
      keys = %i[package_name kind requirements optional]
      pending = build_dependencies(formulas.symbolize_keys).group_by { |row| row.values_at(*keys) }
      linked_ids = {}
      obsolete = version.dependencies.where(kind: BUILD_FIELDS.values).filter_map do |dep|
        linked_ids[dep.package_name] = dep.package_id if dep.package_id
        match = pending[keys.map { |key| dep[key] }]
        dep.id unless match&.pop
      end
      version.dependencies.where(id: obsolete).delete_all if obsolete.any?
      rows = pending.values.flatten.each { |row| row[:package_id] = linked_ids[row[:package_name]] }
      version.dependencies.insert_all(rows) if rows.any?
    end

    def suite_versions(data)
      data[:versions].presence || [{ number: data[:version], suite: data[:suite], metadata: data[:metadata] }]
    end

    def dependencies_metadata(name, version, pkg_metadata)
      return [] if pkg_metadata.blank?

      if version.present?
        data = fetch_package_metadata(name)
        entry = suite_versions(data).find { |v| v[:number] == version } if data
        return [] unless entry
        return build_dependencies(entry[:metadata])
      end
      build_dependencies(pkg_metadata[:metadata])
    end

    def build_dependencies(fields)
      BUILD_FIELDS.flat_map { |field, kind| parse_dependencies(fields[field], kind) }
    end

    def parse_dependencies(deps_string, kind)
      deps_string.to_s.split(',').flat_map do |group|
        alternatives = group.split('|')
        alternatives.filter_map do |dep|
          match = dep.strip.match(/\A([\w.+-]+)(?::[\w-]+)?\s*(?:\(([^)]*)\))?\s*(.*)\z/)
          next unless match

          { package_name: match[1], requirements: match[2] || '*', kind: kind,
            optional: alternatives.many? || match[3].present?, ecosystem: @registry.ecosystem.downcase }
        end
      end
    end

    def maintainers_metadata(name)
      package = fetch_package_metadata(name)
      return [] if package.blank?

      maintainer = package.dig(:metadata, :maintainer)
      return [] if maintainer.blank?

      if maintainer =~ /^(.+?)\s*<(.+?)>/
        name = $1.strip
        email = $2.strip
        [{
          uuid: email,
          name: name,
          email: email
        }]
      else
        []
      end
    end

    def mirror_url
      @registry.metadata['mirror'] || @registry.metadata[:mirror] || default_mirror_url
    end

    def default_mirror_url
      raise NotImplementedError
    end

    def components
      @registry.metadata.fetch('components')
    end

    def purl_namespace
      @registry.metadata.fetch('distro')
    end

    def distro_qualifier
      @registry.name
    end

    def registry_codename
      @registry.metadata['codename'] || @registry.metadata[:codename]
    end

    def package_pool_prefix(name)
      if name.start_with?('lib') && name.length > 3
        name[0..3]
      else
        name[0]
      end
    end
  end
end

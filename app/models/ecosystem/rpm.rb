# frozen_string_literal: true

module Ecosystem
  class Rpm < Base
    class InvalidIndex < StandardError; end

    def sync_in_batches?
      true
    end

    def has_dependent_repos?
      false
    end

    def distro
      @registry.metadata.fetch('distro')
    end

    def repositories
      @registry.metadata.fetch('repositories')
    end

    def include_repository_url_in_purl?
      false
    end

    def distro_qualifier
      @registry.name
    end

    def purl_repository_url?(target_url, _name)
      repositories.values.any? { |url| url.downcase.chomp('/') == target_url }
    end

    def purl_params(package, version = nil)
      params = super
      qualifiers = { 'arch' => (version || package).metadata['architecture'], 'distro' => distro_qualifier }
      if version && version.number.include?(':')
        qualifiers['epoch'], params[:version] = version.number.split(':', 2)
      end
      params.merge(namespace: distro, qualifiers: qualifiers)
    end

    def docker_usage_path(package)
      "rpm/#{ERB::Util.url_encode("#{distro}/#{package.name}")}"
    end

    def registry_url(package, version = nil)
      repositories[(version || package).metadata['repository']]
    end

    def download_url(package, version)
      return unless version
      location = version.metadata.fetch('location')
      if distro == 'amazonlinux'
        blob = location.delete_prefix('../../../../')
        return "https://cdn.amazonlinux.com/al#{@registry.version}/#{blob.gsub('^', '%5E')}"
      end

      "#{registry_url(package, version)}/#{location}"
    end

    def install_command(package, version = nil)
      return "zypper install #{[package.name, version&.number].compact.join('=')}" if @registry.metadata['distro'] == 'opensuse'

      "dnf install #{[package.name, version&.number].compact.join('-')}"
    end

    def check_status(package)
      'removed' unless packages_by_name.key?(package.name)
    end

    def handle_missing_package(name)
      @registry.packages.find_by(name: name)&.check_status(after_failed_sync: true)
      false
    end

    def catalog_version_numbers(name)
      packages_by_name.fetch(name, {}).keys
    end

    def all_package_names
      prepare_batch_sync
      packages_by_name.keys
    end

    def recently_updated_package_names
      []
    end

    def prepare_batch_sync
      upstream
    end

    def upstream
      @upstream ||= RpmUpstream.new(latest_entries)
    end

    def fetch_package_metadata_uncached(name)
      latest_entries[name]
    end

    def packages_by_name
      @packages_by_name ||= begin
        @index_date = nil
        packages = {}
        repositories.each do |repository, url|
          read_repository(url) do |entry|
            next unless %w[x86_64 noarch].include?(entry[:architecture])

            entry[:repository] = repository
            versions = packages[entry[:name]] ||= {}
            versions[entry[:number]] ||= entry
          end
        end
        packages
      end
    end

    def latest_entries
      @latest ||= packages_by_name.transform_values do |builds|
        builds.values.max { |a, b| Vers.compare_with_scheme(a[:number], b[:number], version_scheme) }
      end
    end

    def map_package_metadata(entry)
      return unless entry

      source = upstream.metadata(entry[:name])
      metadata = entry.slice(:repository, :architecture, :sourcerpm).merge(source)
      metadata[:source_name] = entry[:sourcerpm]&.sub(/-[^-]+-[^-]+\.(?:no)?src\.rpm\z/, '')
      {
        name: entry[:name], description: entry[:summary], homepage: entry[:url],
        repository_url: source[:upstream_repository_url], licenses: entry[:license],
        namespace: distro, status: 'active', metadata: metadata
      }
    end

    def versions_metadata(package, existing_version_numbers = [])
      packages_by_name.fetch(package[:name]).values.map do |entry|
        {
          number: entry[:number], published_at: Time.at(entry[:build]), licenses: entry[:license],
          integrity: "#{entry[:algorithm]}-#{entry[:checksum]}",
          metadata: entry.slice(:repository, :architecture, :sourcerpm, :location, :size)
        }
      end
    end

    def update_existing_versions(package, versions)
      return if package.previously_new_record?

      numbers = versions.pluck(:number)
      package.versions.active.where.not(number: numbers).update_all(status: 'removed', updated_at: Time.current)
      package.versions.where(status: 'removed', number: numbers).update_all(status: nil, updated_at: Time.current)
    end

    def amazon_repository(list)
      url = get_raw_no_exception(list).to_s.lines.map(&:strip).find do |line|
        line.match?(%r{\Ahttps://cdn\.amazonlinux\.com/al2023/core/guids/[a-f0-9]{64}/x86_64/?\z})
      end
      raise InvalidIndex, "Missing Amazon Linux mirror for #{list}" unless url

      url.chomp('/')
    end

    def read_repository(url, &block)
      repository = distro == 'amazonlinux' ? amazon_repository(url) : url
      xml = get_raw_no_exception("#{repository}/repodata/repomd.xml")
      raise InvalidIndex, "Failed to fetch repomd.xml for #{url}" if xml.blank?
      primary = Nokogiri::XML(xml) { |config| config.strict.nonet }.remove_namespaces!.at_xpath('//data[@type="primary"]')
      href = primary&.at_xpath('location')&.[]('href')
      node = primary&.at_xpath('checksum')
      digest = { 'sha256' => Digest::SHA256, 'sha512' => Digest::SHA512 }[node&.[]('type')]
      checksum = node&.text
      unless href&.match?(%r{\Arepodata/[\w.-]+\.xml\.(gz|zst|xz)\z}) &&
             digest && checksum.length == digest.new.digest_length * 2 && checksum.match?(/\A[0-9a-f]+\z/)
        raise InvalidIndex, "Missing or unsupported primary index for #{url}"
      end

      timestamp = primary.at_xpath('timestamp')&.text.to_i
      @index_date = [@index_date, Time.at(timestamp).utc.to_date].compact.max if timestamp.positive?
      file = primary_file(repository, href, checksum, digest)
      if href.end_with?('.gz')
        Zlib::GzipReader.open(file) { |io| parse_index(BoundedArchive.new(io), &block) }
      else
        command = href.end_with?('.xz') ? ['xz', '--memlimit-decompress=256MiB'] : ['zstd']
        IO.popen([*command, '-dc', file.to_s]) { |io| parse_index(BoundedArchive.new(io), &block) }
        raise InvalidIndex, "Decompression failed for #{url}" unless $?.success?
      end
    end

    def cache_directory
      Rails.root.join('tmp/cache/ecosystems')
    end

    def primary_file(url, href, checksum, digest)
      dir = cache_directory
      FileUtils.mkdir_p(dir)
      cache_url = distro == 'amazonlinux' ? @registry.url : url
      file = dir.join("rpm-#{Digest::SHA256.hexdigest(cache_url)}")
      return file if file.exist? && digest.file(file).hexdigest == checksum

      Tempfile.create('rpm', dir) do |temp|
        temp.close
        system('curl', '-fsSL', '--max-time', '120', '--retry', '2', '-o', temp.path, "#{url}/#{href}", rlimit_fsize: BoundedArchive::MAX_STREAM_BYTES, exception: true)
        raise InvalidIndex, "Invalid primary checksum for #{url}" unless digest.file(temp.path).hexdigest == checksum

        File.rename(temp.path, file)
      end
      file
    end

    TEXT_FIELDS = %w[name arch summary url checksum rpm:license rpm:sourcerpm].freeze

    def parse_index(io)
      count = 0
      expected = entry = field = nil
      provides = false
      Nokogiri::XML::Reader(io, nil, nil, Nokogiri::XML::ParseOptions::NONET).each do |node|
        case node.node_type
        when Nokogiri::XML::Reader::TYPE_ELEMENT
          field = nil
          case node.name
          when 'metadata' then expected = node.attribute('packages').to_i
          when 'package' then entry = {}
          when 'version'
            if node.attribute('ver').blank? || node.attribute('rel').blank?
              raise InvalidIndex, 'Missing RPM version or release'
            end
            epoch = node.attribute('epoch')
            prefix = epoch.to_i.positive? ? "#{epoch}:" : ""
            entry[:number] = "#{prefix}#{node.attribute('ver')}-#{node.attribute('rel')}"
          when 'time' then entry[:build] = node.attribute('build')&.to_i
          when 'size' then entry[:size] = node.attribute('package').to_i
          when 'location' then entry[:location] = node.attribute('href')
          when 'rpm:provides' then provides = !node.empty_element?
          when 'rpm:entry'
            next unless provides
            capability = node.attribute('name')
            if capability.start_with?('python3dist(', 'rubygem(', 'golang(github.com/')
              (entry[:provides] ||= []) << capability
            end
          when *TEXT_FIELDS
            entry[:algorithm] = node.attribute('type') if node.name == 'checksum'
            field = node.name.delete_prefix('rpm:').to_sym
          end
        when Nokogiri::XML::Reader::TYPE_TEXT, Nokogiri::XML::Reader::TYPE_CDATA
          entry[field] = node.value if field
        when Nokogiri::XML::Reader::TYPE_END_ELEMENT
          field = nil
          provides = false if node.name == 'rpm:provides'
          next unless node.name == 'package'
          entry[:architecture] = entry.delete(:arch)
          if %i[name number architecture build location checksum].any? { |key| entry[key].blank? }
            raise InvalidIndex, 'Incomplete RPM package'
          end
          yield entry
          count += 1
        end
      end
      raise InvalidIndex, "Expected #{expected} RPMs, read #{count}" unless count.positive? && count == expected
    end
  end
end

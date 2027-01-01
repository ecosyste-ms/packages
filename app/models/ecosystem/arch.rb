# frozen_string_literal: true

require 'zlib'
require 'stringio'

module Ecosystem
  class Arch < Base

    def has_dependent_repos?
      false
    end

    def sync_maintainers_inline?
      true
    end

    def self.purl_type
      'alpm'
    end

    def sync_in_batches?
      true
    end

    def prepare_batch_sync
      aur? ? aur_index : official_index
    end

    def sync_empty_maintainers?
      true
    end

    def recently_updated_package_names_limit
      nil
    end

    def sync_recent_packages_incrementally?
      true
    end

    def sync_recently_updated_packages_async(period: 15.minutes)
      names = @registry.recently_updated_package_names
      recent = @registry.packages.where(name: names).where('last_synced_at > ?', 10.minutes.ago)
                        .order(:last_synced_at).pluck(:name, :last_synced_at)
      batch_size = aur? ? 50 : 1
      recent.each_slice(batch_size) do |batch|
        batch_names, sync_times = batch.transpose
        SyncArchPackagesWorker.perform_at(sync_times.last + 10.minutes, @registry.id, batch_names)
      end
      (names - recent.map(&:first)).each_slice(batch_size) do |batch|
        SyncArchPackagesWorker.perform_async(@registry.id, batch)
      end
    end

    def sync_recent_packages(names)
      @recent = aur_info(names).index_by { |pkg| pkg.fetch('Name') } if aur?
      @registry.sync_packages(names, force: true)
    ensure
      @recent = nil
    end

    def aur?
      @registry.metadata&.dig('kind') == 'aur'
    end

    def purl_params(package, version = nil)
      qualifiers = {}
      qualifiers['arch'] = package.metadata['arch'] if package.metadata&.dig('arch').present?
      qualifiers['upstream'] = package.metadata['pkgbase'] if package.metadata&.dig('pkgbase').present?
      {
        type: purl_type,
        namespace: 'arch',
        name: package.name.encode('iso-8859-1'),
        version: version.try(:number).try(:encode, 'iso-8859-1'),
        qualifiers: qualifiers.presence
      }
    end

    def registry_url(package, version = nil)
      if aur?
        "#{@registry_url}/packages/#{package.name}"
      else
        repo = package.metadata&.dig('repo') || 'extra'
        arch = package.metadata&.dig('arch') || 'x86_64'
        "#{@registry_url}/packages/#{repo}/#{arch}/#{package.name}/"
      end
    end

    def install_command(package, version = nil)
      aur? ? "yay -S #{package.name}" : "pacman -S #{package.name}"
    end

    def download_url(package, version)
      return nil unless version.present?
      if aur?
        urlpath = package.metadata&.dig('urlpath')
        urlpath.present? ? "#{@registry_url}#{urlpath}" : nil
      else
        repo = package.metadata&.dig('repo')
        filename = version.metadata&.dig('filename')
        return nil unless repo.present? && filename.present?
        "https://geo.mirror.pkgbuild.com/#{repo}/os/x86_64/#{filename}"
      end
    end

    def check_status_url(package)
      if aur?
        "#{@registry_url}/packages/#{package.name}"
      else
        "#{@registry_url}/packages/search/json/?name=#{package.name}"
      end
    end

    def check_status(package)
      data = fetch_package_metadata(package.name)
      return false if data == false
      'removed' if data.nil?
    end

    def handle_missing_package(name)
      @registry.packages.find_by(name: name)&.check_status(after_failed_sync: true) if fetch_package_metadata(name).nil?
      false
    end

    def all_package_names
      prepare_batch_sync.keys
    rescue => error
      Rails.logger.error("Failed to load #{@registry.name} index: #{error.message}")
      []
    end

    def recently_updated_package_names
      aur? ? aur_recently_updated_package_names : official_recently_updated_package_names
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      if aur?
        return @recent[name] if @recent
        return @aur_index[name] && Oj.load(@aur_index[name]) if @aur_index
        aur_info([name]).find { |pkg| pkg['Name'] == name }
      else
        return @official_index[name] if @official_index
        results = search_results("name=#{CGI.escape(name)}").fetch('results')
        pick_result(results.select { |pkg| pkg['pkgname'] == name })
      end
    rescue Faraday::Error, Oj::ParseError, KeyError
      false
    end

    def aur_info(names)
      query = names.map { |name| "arg[]=#{CGI.escape(name)}" }.join('&')
      response = request("#{@registry_url}/rpc/v5/info?#{query}")
      data = Oj.load(response.body) if response.success?
      raise Faraday::Error, 'Invalid AUR response' unless data.is_a?(Hash) && data['type'] == 'multiinfo' && data['results'].is_a?(Array)
      data['results']
    end

    def search_results(query)
      response = request("#{@registry_url}/packages/search/json/?#{query}")
      data = Oj.load(response.body) if response.success?
      raise Faraday::Error, 'Invalid Arch response' unless data.is_a?(Hash) && data['valid'] != false && data['results'].is_a?(Array)
      data
    end

    def map_package_metadata(pkg)
      return false if pkg.blank?
      attributes = aur? ? map_aur(pkg) : map_official(pkg)
      attributes.merge(status: 'active')
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      [pkg_metadata[:version]].compact
    end

    def update_existing_versions(package, versions)
      package.versions.where(number: versions.pluck(:number), status: 'removed').update_all(status: nil, updated_at: Time.current)
    end

    def dependencies_metadata(_name, version, pkg_metadata)
      return [] unless version == pkg_metadata.dig(:version, :number)
      pkg_metadata[:dependencies] || []
    end

    def maintainers_metadata(name)
      pkg = fetch_package_metadata(name)
      return if pkg.blank? || !pkg.key?(aur? ? 'Maintainer' : 'maintainers')
      logins = aur? ? [pkg['Maintainer'], *Array(pkg['CoMaintainers'])].compact : Array(pkg['maintainers'])
      logins.uniq.map do |login|
        {
          uuid: login,
          login: login,
          url: maintainer_url_for(login),
        }
      end
    end

    def maintainer_url(maintainer)
      maintainer_url_for(maintainer.login)
    end

    def maintainer_url_for(login)
      if aur?
        "#{@registry_url}/account/#{login}"
      else
        "#{@registry_url}/packages/?maintainer=#{login}"
      end
    end

    def official_index
      @official_index ||= begin
        page = 1
        packages = []
        loop do
          data = search_results("page=#{page}")
          packages.concat(data.fetch('results'))
          break if page >= data.fetch('num_pages')
          page += 1
        end
        packages.group_by { |pkg| pkg.fetch('pkgname') }.transform_values { |results| pick_result(results) }
      end
    end

    def official_recently_updated_package_names
      rss = SimpleRSS.parse(get_raw("#{@registry_url}/feeds/packages/").dup.force_encoding(Encoding::UTF_8))
      rss.items.map { |i| i.link.chomp('/').split('/').last }.compact.uniq
    end

    def aur_index
      @aur_index ||= begin
        response = request("#{@registry_url}/packages-meta-ext-v1.json.gz")
        raise "AUR archive returned HTTP #{response.status}" unless response.success?

        # Keep each record encoded until its turn in the batch.
        index = {}
        io = StringIO.new(response.body)
        io = Zlib::GzipReader.new(io) if response.body.b.start_with?("\x1f\x8b".b)
        begin
          BoundedArchive.each_line(io, limit: BoundedArchive::MAX_BUFFERED_BYTES) do |line|
            line.strip!
            next if line == '[' || line == ']'
            line.delete_suffix!(',')
            index[Oj.load(line).fetch('Name')] = line
          end
        ensure
          io.close
        end
        raise 'Empty AUR archive' if index.empty?
        index
      end
    end

    def aur_recently_updated_package_names
      %w[/rss/modified /rss/].flat_map do |path|
        doc = Nokogiri::XML(get_raw_no_exception("#{@registry_url}#{path}").to_s)
        doc.css('item > title').map { |title| title.text.strip }.compact_blank
      rescue Faraday::Error
        []
      end.uniq
    end

    def pick_result(results)
      results.find { |pkg| %w[core extra multilib].include?(pkg['repo']) } || results.first
    end

    def map_official(pkg)
      version = build_version(pkg['epoch'], pkg['pkgver'], pkg['pkgrel'])
      {
        name: pkg['pkgname'],
        description: pkg['pkgdesc'],
        homepage: pkg['url'],
        licenses: Array(pkg['licenses']).join(' AND ').presence,
        repository_url: repo_fallback(nil, pkg['url']),
        keywords_array: Array(pkg['groups']),
        namespace: pkg['repo'],
        dependencies: map_arch_dependencies(pkg, %w[depends makedepends checkdepends optdepends]),
        version: {
          number: version,
          published_at: pkg['build_date'],
          metadata: {
            arch: pkg['arch'],
            filename: pkg['filename'],
            compressed_size: pkg['compressed_size'],
            installed_size: pkg['installed_size'],
            packager: pkg['packager'],
          }.compact
        },
        metadata: {
          repo: pkg['repo'],
          arch: pkg['arch'],
          pkgbase: pkg['pkgbase'],
          packaging_repository_url: "https://gitlab.archlinux.org/archlinux/packaging/packages/#{pkg['pkgbase']}",
          flag_date: pkg['flag_date'],
          provides: pkg['provides'],
          replaces: pkg['replaces'],
          conflicts: pkg['conflicts'],
        }.compact
      }
    end

    def map_aur(pkg)
      {
        name: pkg['Name'],
        description: pkg['Description'],
        homepage: pkg['URL'],
        licenses: Array(pkg['License']).join(' AND ').presence,
        repository_url: repo_fallback(nil, pkg['URL']),
        keywords_array: Array(pkg['Keywords']),
        namespace: pkg['Maintainer'],
        dependencies: map_arch_dependencies(pkg, %w[Depends MakeDepends CheckDepends OptDepends]),
        version: {
          number: pkg['Version'],
          published_at: pkg['LastModified'].present? ? Time.at(pkg['LastModified'].to_i) : nil,
          metadata: {
            first_submitted: pkg['FirstSubmitted'].present? ? Time.at(pkg['FirstSubmitted'].to_i) : nil,
          }.compact
        },
        metadata: {
          pkgbase: pkg['PackageBase'],
          urlpath: pkg['URLPath'],
          packaging_repository_url: "https://aur.archlinux.org/#{pkg['PackageBase']}.git",
          num_votes: pkg['NumVotes'],
          popularity: pkg['Popularity'],
          out_of_date: pkg['OutOfDate'],
          submitter: pkg['Submitter'],
        }.compact
      }
    end

    def build_version(epoch, pkgver, pkgrel)
      v = pkgver.to_s
      v = "#{v}-#{pkgrel}" if pkgrel.present?
      v = "#{epoch}:#{v}" if epoch.to_i > 0
      v
    end

    DEP_KIND = {
      'depends' => 'runtime', 'makedepends' => 'build', 'checkdepends' => 'test', 'optdepends' => 'optional',
      'Depends' => 'runtime', 'MakeDepends' => 'build', 'CheckDepends' => 'test', 'OptDepends' => 'optional',
    }.freeze

    def map_arch_dependencies(pkg, keys)
      keys.flat_map do |key|
        Array(pkg[key]).map { |d| parse_dependency(d, DEP_KIND[key]) }
      end.compact
    end

    def parse_dependency(str, kind)
      name_part = str.split(/:\s+/, 2).first.strip
      m = name_part.match(/\A([^<>=]+)(.*)\z/)
      return nil unless m && m[1].present?
      {
        package_name: m[1].strip,
        requirements: m[2].strip.presence || '*',
        kind: kind,
        optional: kind == 'optional',
        ecosystem: 'arch',
      }
    end
  end
end

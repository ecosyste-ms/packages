# frozen_string_literal: true

module Ecosystem
  class Chocolatey < Base

    def has_dependent_repos?
      false
    end

    def self.normalized_package_name(name)
      name.downcase
    end

    def version_scheme
      'nuget'
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/packages/#{package.name}#{"/#{version}" if version.present?}"
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{@registry_url}/api/v2/package/#{package.name}/#{version}"
    end

    def install_command(package, version = nil)
      "choco install #{package.name}#{" --version=#{version}" if version.present?}"
    end

    def documentation_url(package, version = nil)
      package.metadata&.dig('docs_url').presence
    end

    def check_status_url(package)
      "#{find_url(package.name)}&$top=1"
    end

    def check_status(package)
      'removed' if feed(check_status_url(package)).at_css('entry').nil?
    rescue Faraday::Error, Nokogiri::XML::SyntaxError
      false
    end

    def handle_missing_package(name)
      @registry.packages.find_by(name: name.downcase)&.check_status(after_failed_sync: true)
      false
    end

    def feed(url)
      response = request(url)
      raise Faraday::Error, "Chocolatey returned HTTP #{response.status}" unless response.success?

      doc = Nokogiri::XML(response.body) { |config| config.strict.nonet }
      raise Faraday::Error, 'Invalid Chocolatey feed' unless doc.root&.name == 'feed'
      doc.remove_namespaces!
    end

    def each_entry(url)
      seen = Set.new
      while url.present?
        raise Faraday::Error, 'Repeated Chocolatey page' unless seen.add?(url)
        doc = feed(url)
        doc.css('feed > entry').each { |entry| yield entry }
        href = doc.at_css('feed > link[rel="next"]')&.[]('href')
        break if href.blank?

        uri = URI.join(url, href)
        raise Faraday::Error, 'Unexpected Chocolatey pagination URL' unless uri.host == URI(@registry_url).host && uri.path.start_with?('/api/v2/')
        url = "#{@registry_url}#{uri.request_uri}"
      end
    end

    def all_package_names
      @incomplete_index = false
      names = []
      each_entry("#{@registry_url}/api/v2/Packages()?$filter=IsLatestVersion%20or%20IsAbsoluteLatestVersion&$select=Id") do |entry|
        names << entry.at_css('title').text.downcase
      end
      names.uniq
    rescue Faraday::Error, Nokogiri::XML::SyntaxError, URI::Error => error
      @incomplete_index = true
      Rails.logger.warn("Incomplete Chocolatey index: #{error.message}")
      names.uniq
    end

    def recently_updated_package_names
      response = request('https://feeds.feedburner.com/chocolatey')
      raise Faraday::Error, "Feed returned HTTP #{response.status}" unless response.success?
      doc = Nokogiri::XML(response.body) { |config| config.strict.nonet }
      raise Faraday::Error, 'Unexpected feed format' unless %w[feed rss].include?(doc.root&.name)
      doc.remove_namespaces!
      doc.css('entry, item').map do |item|
        link = item.at_css('link')&.[]('href') || item.at_css('link')&.text
        link.to_s[%r{/packages/([^/?#]+)}, 1]&.downcase
      end.compact.reject(&:blank?).uniq
    rescue Faraday::Error, Nokogiri::XML::SyntaxError => error
      Rails.logger.warn("Failed to read Chocolatey updates: #{error.message}")
      []
    end

    def find_url(name)
      "#{@registry_url}/api/v2/FindPackagesById()?id='#{CGI.escape(name)}'"
    end

    def fetch_package_metadata_uncached(name)
      entries = []
      each_entry(find_url(name)) do |entry|
        data = entry_to_hash(entry)
        entries << data if data['Id']&.casecmp?(name)
      end
      return nil if entries.empty?
      { 'name' => name.downcase, 'entries' => entries }
    end

    def entry_to_hash(entry)
      h = {}
      entry.css('properties > *').each { |p| h[p.name] = p.text }
      h['Id'] = entry.at_css('title')&.text
      h['Authors'] = entry.at_css('author name')&.text
      h['ContentSrc'] = entry.at_css('content')&.[]('src')
      h
    end

    def map_package_metadata(pkg)
      return false if pkg.blank? || pkg['entries'].blank?

      listed = pkg['entries'].reject { |e| e['PackageStatus'] == 'Unlisted' }
      latest = listed.find { |e| e['IsLatestVersion'] == 'true' } ||
               listed.find { |e| e['IsAbsoluteLatestVersion'] == 'true' } ||
               listed.first || pkg['entries'].first

      {
        name: pkg['name'],
        description: latest['Description']&.truncate(1000),
        homepage: latest['ProjectUrl'].presence,
        repository_url: repo_fallback(latest['ProjectSourceUrl'], latest['ProjectUrl']),
        keywords_array: latest['Tags'].to_s.split(/\s+/).reject(&:blank?),
        downloads: pkg['entries'].map { |e| e['DownloadCount'].to_i }.max,
        downloads_period: 'total',
        releases: pkg['entries'],
        metadata: {
          title: latest['Title'],
          authors: latest['Authors'],
          license_url: latest['LicenseUrl'].presence,
          icon_url: latest['IconUrl'].presence,
          docs_url: latest['DocsUrl'].presence,
          bug_tracker_url: latest['BugTrackerUrl'].presence,
          mailing_list_url: latest['MailingListUrl'].presence,
          package_source_url: latest['PackageSourceUrl'].presence,
          is_approved: latest['IsApproved'] == 'true',
          package_status: latest['PackageStatus'].presence,
        }.compact
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      Array(pkg_metadata[:releases]).map do |e|
        next if e['Version'].blank?
        {
          number: e['Version'],
          published_at: e['Published'].presence || e['Created'].presence,
          integrity: integrity(e),
          status: e['PackageStatus'] == 'Unlisted' ? 'unlisted' : nil,
          metadata: {
            downloads: e['VersionDownloadCount'].to_i,
            package_size: e['PackageSize'].to_i,
            is_prerelease: e['IsPrerelease'] == 'true',
            package_status: e['PackageStatus'].presence,
            content_src: e['ContentSrc'],
            dependencies: e['Dependencies'].presence,
          }.compact
        }
      end.compact
    end

    def update_existing_versions(package, versions)
      listed = versions.filter_map { |version| version[:number] if version[:status].nil? }
      package.versions.where(status: %w[removed unlisted], number: listed).update_all(status: nil, updated_at: Time.current)
    end

    def dependencies_metadata(_name, version, pkg_metadata)
      entry = Array(pkg_metadata[:releases]).find { |e| e['Version'] == version }
      return [] if entry.nil?
      parse_dependencies(entry['Dependencies'])
    end

    def parse_dependencies(str)
      return [] if str.blank?
      str.split('|').map do |dep|
        name, range, _framework = dep.split(':', 3)
        next if name.blank?
        {
          package_name: name.downcase,
          requirements: range.presence || '*',
          kind: 'runtime',
          ecosystem: 'chocolatey',
        }
      end.compact
    end

    def integrity(entry)
      return nil if entry['PackageHash'].blank?
      algo = entry['PackageHashAlgorithm'].to_s.downcase.presence || 'sha512'
      "#{algo}-#{entry['PackageHash']}"
    end
  end
end

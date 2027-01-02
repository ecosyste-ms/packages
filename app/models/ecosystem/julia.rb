# frozen_string_literal: true

module Ecosystem
  class Julia < Base
    # The General registry's own index of every registered package, keyed by UUID
    REGISTRY_TOML_URL = "https://raw.githubusercontent.com/JuliaRegistries/General/master/Registry.toml"

    def sync_in_batches?
      true
    end

    def purl_params(package, version = nil)
      uuid = package.metadata&.dig('uuid')
      return super if uuid.blank?

      super.merge(qualifiers: { 'uuid' => uuid })
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/ui/Packages/General/#{package.name}/#{version}"
    end

    def check_status(package)
      pkg = begin
        fetch_package_metadata(package.name)
      rescue CatalogUnavailable
        nil
      end
      return nil if pkg.present? && pkg.is_a?(Hash) && pkg['name'].present?

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      connection = Faraday.new do |faraday|
        faraday.use Faraday::FollowRedirects::Middleware
        faraday.request :instrumentation
        faraday.adapter Faraday.default_adapter
      end

      response = connection.head(url)
      "removed" if [400, 404, 410].include?(response.status)
    end

    def check_status_url(package)
      "#{@registry_url}/docs/General/#{package['name']}/stable/pkg.json"
    end

    def download_url(package, version = nil)
      if version.present?
        version.metadata["download_url"]
      else
        return nil if package.repository_url.blank?
        return nil unless package.repository_url.include?('/github.com/')
        full_name = package.repository_url.gsub('https://github.com/', '').gsub('.git', '')
        
        "https://codeload.github.com/#{full_name}/tar.gz/refs/heads/master"
      end
    end

    def documentation_url(package, version = nil)
      "https://docs.juliahub.com/General/#{package.name}/#{version ? version : 'stable'}/"
    end

    def install_command(package, version = nil)
      if version
        "Pkg.add(\"#{package.name}@#{version}\")"
      else
        "Pkg.add(\"#{package.name}\")"
      end
    end

    # Raises CatalogUnavailable instead of returning an empty list, so a failed fetch cannot pass as an empty batch.
    # A failure is not memoized, so the next sync fetches the catalog again.
    def packages
      @packages ||= begin
        response = request(REGISTRY_TOML_URL)
        raise CatalogUnavailable, "Julia General Registry.toml returned HTTP #{response.status}" unless response.success?

        entries = TomlRB.parse(response.body)['packages']
        raise CatalogUnavailable, 'Julia General Registry.toml lists no packages' unless entries.is_a?(Hash) && entries.any?

        catalog = entries.filter_map do |uuid, entry|
          next unless entry.is_a?(Hash) && entry['name'].present?

          { 'name' => entry['name'], 'uuid' => uuid, 'path' => entry['path'] }
        end
        raise CatalogUnavailable, 'Julia General Registry.toml has no usable package entries' if catalog.empty?

        catalog
      rescue TomlRB::Error, Faraday::Error => e
        raise CatalogUnavailable, "Julia General Registry.toml could not be loaded: #{e.class}: #{e.message}"
      end
    end

    def packages_by_name
      @packages_by_name ||= packages.index_by { |pkg| pkg['name'] }
    end

    def prepare_package_batch(_names)
      packages
    end

    def all_package_names
      packages.map{|p| p['name'] }
    end

    def recently_updated_package_names
      u = "https://github.com/JuliaRegistries/General/commits/master/Registry.toml.atom"
      titles = feed_titles(u)
      titles.map { |t| t.split(" ")[2] }.uniq
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      packages_by_name[name]
    end

    def map_package_metadata(package)
      return false unless package
      package_name = "General/#{package['name']}"
      slug = 'stable'
      json = get_json("#{@registry_url}/docs/#{package_name}/#{slug}/pkg.json") rescue nil
      json = {} if json.nil?
      uuid = package['uuid'].presence || json['uuid']
      h = {
        name: package['name'],
        description: json['description'],
        homepage: json['homepage'],
        repository_url: repo_fallback(json['url'], json['homepage']),
        keywords_array: json['tags'],
        licenses: json['license'],
        downloads_period: 'last-month',
        metadata: {
          uuid: uuid
        }
      }

      dl = fetch_downloads(uuid)
      h[:downloads] = dl if dl.present?
      h
    end

    def fetch_downloads(uuid)
      return nil if uuid.blank?
      download_stats[uuid]
    end

    def download_stats
      @download_stats ||= begin
        url = "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz"
        response = Faraday.get(url)
        csv_data = BoundedArchive.gunzip(response.body)
        stats = {}
        CSV.parse(csv_data, headers: true) do |row|
          uid = row['package_uuid']
          stats[uid] ||= 0
          stats[uid] += row['request_count'].to_i
        end
        stats
      rescue RemoteResponseLimit::Exceeded, Faraday::ConnectionFailed => e
        Rails.logger.warn "Julia download statistics unavailable: #{e.message}"
        {}
      rescue
        {}
      end
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      version_numbers = get_json("#{@registry_url}/docs/General/#{pkg_metadata[:name]}/versions.json")
      version_numbers.reject { |v| existing_version_numbers.include?(v) }.map do |v|
        begin
          version_json = get_json("#{@registry_url}/docs/General/#{pkg_metadata[:name]}/#{v}/pkg.json")
          next if version_json.nil?
          {
            number: version_json['version'],
            published_at: version_json['release_date'],
            licenses: version_json['license'],
            metadata: {
              slug: version_json['slug'],
              uuid: version_json['uuid'],
            }
          }
        rescue Oj::ParseError => e
          Rails.logger.error "Failed to parse JSON for #{pkg_metadata[:name]} version #{v}: #{e.message}"
          next
        end
      end.compact
    end

    def dependencies_metadata(name, version, package)
      json = get_json("#{@registry_url}/docs/General/#{package[:name]}/#{version}/pkg.json")
      json['deps'].map do |dep|
        next if dep['direct'] == false
        next if dep['versions'].join(',') == '*' # skip std libraries
        {
          package_name: dep['name'],
          requirements: dep['versions'].join(','),
          kind: 'runtime',
          ecosystem: self.class.name.demodulize.downcase
        }
      end.compact
    end
  end
end

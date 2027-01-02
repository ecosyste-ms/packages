# frozen_string_literal: true

module Ecosystem
  class Helm < Base
    API_COOLDOWN = "packages:#{Rails.env}:artifacthub.io:cooldown".freeze

    class CooldownActive < RateLimited; end
    class DependenciesDeferred < DependenciesUnavailable
      alias delay retry_after
    end

    def request(url, options = {})
      return super unless url.start_with?('https://artifacthub.io/api/')

      with_request_cooldown(API_COOLDOWN, url, deferred: CooldownActive) { super }
    end

    def registry_url(package, version = nil)
      parts = package.name.split('/')
      return nil unless parts.length == 2

      repository, name = parts
      url = "https://artifacthub.io/packages/helm/#{repository}/#{name}"
      url += "/#{version}" if version
      url
    end

    def download_url(_package, version = nil)
      return nil unless version.respond_to?(:metadata) && version.metadata
      version.metadata['content_url'].presence
    end

    def documentation_url(package, _version = nil)
      registry_url(package)
    end

    def install_command(package, version = nil)
      parts = package.name.split('/')
      return nil unless parts.length == 2

      repository, name = parts
      repo_url = package.metadata&.dig('repository_url')
      version_flag = version ? " --version #{version}" : ""

      if repo_url
        "helm repo add #{repository} #{repo_url} && helm install #{name} #{repository}/#{name}#{version_flag}"
      else
        "helm install #{name} #{repository}/#{name}#{version_flag}"
      end
    end

    def check_status_url(package)
      parts = package.name.split('/')
      return nil unless parts.length == 2

      repository, name = parts
      "https://artifacthub.io/api/v1/packages/helm/#{repository}/#{name}"
    end

    def check_status(package)
      url = check_status_url(package)
      return nil unless url

      pkg = fetch_package_metadata(package.name)
      return nil if pkg.present? && pkg.is_a?(Hash) && pkg["name"].present?

      # Fall back to a direct request if not cached
      response = request(url)
      "removed" if [400, 404, 410].include?(response.status)
    end

    def dependencies_for_version(name, version, package_metadata)
      return [] if version.metadata&.dig('has_dependencies') == false

      dependencies_metadata(name, version.number, package_metadata, release: version)
    end

    def chart_without_dependencies?(details, number)
      return false unless details.is_a?(Hash) && details['version'] == number

      chart = details['data']
      return false unless chart.is_a?(Hash) && chart['apiVersion'].is_a?(String) && chart['apiVersion'].present?

      chart.fetch('dependencies', []) == []
    end

    def dependencies_metadata(name, version, _package, release: nil)
      parts = name.split('/')
      return [] unless parts.length == 2

      repository, package_name = parts
      data = fetch_version_details(repository, package_name, version)
      if release && chart_without_dependencies?(data, version)
        Version.where(id: release.id, number: version).update_all(
          %q{metadata = (COALESCE(metadata, '{}')::jsonb || '{"has_dependencies":false}'::jsonb)::json}
        )
        return []
      end
      deps = data.is_a?(Hash) && data.dig('data', 'dependencies') || []

      deps.map do |dep|
        dep_name = if dep['artifacthub_repository_name']
          "#{dep['artifacthub_repository_name']}/#{dep['name']}"
        else
          dep['name']
        end

        {
          package_name: dep_name,
          requirements: dep['version'] || '*',
          kind: 'runtime',
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    rescue CooldownActive => error
      raise DependenciesDeferred.new(error.message, retry_at: error.delay.seconds.from_now)
    rescue RateLimited => error
      raise DependenciesRateLimited.new(error.message, retry_at: error.delay.seconds.from_now)
    rescue TypeError, NoMethodError
      []
    end

    def all_package_names
      packages = get_json("https://artifacthub.io/api/v1/helm-exporter")
      return [] unless packages.is_a?(Array)

      packages.filter_map do |pkg|
        repository_name = pkg.dig('repository', 'name')
        package_name = pkg['name']
        "#{repository_name}/#{package_name}" if repository_name && package_name
      end.uniq
    rescue RateLimited => error
      raise CatalogUnavailable, error.message
    rescue
      []
    end

    def recently_updated_package_names
      response = get_json("https://artifacthub.io/api/v1/packages/search?kind=0&sort=last_updated&limit=60")
      packages = response['packages'] || []

      packages.filter_map do |pkg|
        repository_name = pkg.dig('repository', 'name')
        package_name = pkg['name']
        "#{repository_name}/#{package_name}" if repository_name && package_name
      end
    rescue RateLimited
      raise
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      parts = name.split('/')
      return nil unless parts.length == 2

      repository, package_name = parts
      get_json("https://artifacthub.io/api/v1/packages/helm/#{repository}/#{package_name}")
    rescue RateLimited
      raise
    rescue
      nil
    end

    def map_package_metadata(package)
      return false unless package.present?

      source_link = Array.wrap(package['links']).find { |l| l['name'] =~ /source/i }
      repo_url = source_link&.dig('url') || package.dig('repository', 'url')

      {
        name: "#{package.dig('repository', 'name')}/#{package['name']}",
        description: package['description'],
        homepage: package['home_url'],
        repository_url: repo_fallback(repo_url, nil),
        keywords_array: Array.wrap(package['keywords']).compact,
        licenses: package['license'] || 'Unknown',
        namespace: package.dig('repository', 'name'),
        downloads: 0,
        downloads_period: 'total',
        versions: package['available_versions'] || [],
        metadata: {
          'app_version' => package['app_version'],
          'chart_version' => package['version'],
          'category' => package['category'],
          'official' => package['official'] || false,
          'deprecated' => package['deprecated'] || false,
          'repository_url' => package.dig('repository', 'url'),
          'maintainers' => package['maintainers'] || []
        }
      }
    end

    NEW_VERSIONS_PER_SYNC = 5

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      return [] unless pkg_metadata[:versions]
      parts = pkg_metadata[:name].to_s.split('/')
      repository, name = parts.length == 2 ? parts : [nil, nil]

      pkg_metadata[:versions]
        .select { |v| v['version'].present? }
        .reject { |v| existing_version_numbers.include?(v['version']) }
        .sort_by { |v| -v['ts'].to_i }
        .first(NEW_VERSIONS_PER_SYNC)
        .filter_map do |version|
          if repository && name
            details = fetch_version_details(repository, name, version['version'])
            next if details.nil?
            content_url = details['content_url'].presence
          end
          metadata = {
            'app_version' => version['app_version'],
            'contains_security_updates' => version['contains_security_updates'] || false,
            'prerelease' => version['prerelease'] || false,
            'content_url' => content_url,
          }
          metadata['has_dependencies'] = false if chart_without_dependencies?(details, version['version'])
          {
            number: version['version'],
            published_at: version['ts'] ? Time.at(version['ts']).utc : nil,
            licenses: pkg_metadata[:licenses] || 'Unknown',
            metadata: metadata
          }
        end
    end

    def fetch_content_url(repository, name, number)
      data = fetch_version_details(repository, name, number)
      data.is_a?(Hash) ? data['content_url'].presence : nil
    end

    def fetch_version_details(repository, name, number)
      @version_details ||= {}
      key = [repository, name, number]
      return @version_details[key] if @version_details.key?(key)
      url = "https://artifacthub.io/api/v1/packages/helm/#{repository}/#{name}/#{number}"
      response = request(url, headers: { 'Accept' => 'application/json' })
      # Keep the catalog release when only its detail page is missing.
      return @version_details[key] = {} if [404, 410].include?(response.status)

      details = Oj.load(response.body) if response.success?
      @version_details[key] = details.is_a?(Hash) ? details : nil
    rescue Faraday::Error, Oj::ParseError, URI::InvalidURIError
      @version_details[key] = nil
    end

    def self.purl_type
      'helm'
    end

    def purl_params(package, version = nil)
      parts = package.name.split('/')
      return super unless parts.length == 2

      repository, name = parts
      {
        type: purl_type,
        namespace: repository,
        name: name,
        version: version.try(:number)
      }
    end
  end
end

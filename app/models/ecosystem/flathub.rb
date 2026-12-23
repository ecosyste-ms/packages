# frozen_string_literal: true

module Ecosystem
  class Flathub < Base

    def has_dependent_repos?
      false
    end

    def self.purl_type
      'flatpak'
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/apps/#{package.name}"
    end

    def install_command(package, version = nil)
      "flatpak install flathub #{package.name}"
    end

    def documentation_url(package, version = nil)
      package.metadata&.dig('urls', 'help')
    end

    def check_status_url(package)
      "#{@registry_url}/api/v2/appstream/#{package.name}"
    end

    def all_package_names
      get_json_array("#{@registry_url}/api/v2/appstream")
    rescue
      []
    end

    def recently_updated_package_names_limit
      nil
    end

    def recently_updated_package_names
      collection_names('recently-updated') | collection_names('recently-added')
    end

    def collection_names(collection)
      response = get_json("#{@registry_url}/api/v2/collection/#{collection}?page=1&per_page=100")
      return [] unless response.is_a?(Hash) && response['hits'].is_a?(Array)
      response['hits'].filter_map { |hit| hit['app_id'] if hit.is_a?(Hash) && hit['app_id'].is_a?(String) }
    rescue Faraday::Error, Oj::ParseError
      []
    end

    def fetch_package_metadata_uncached(name)
      app = get_json("#{@registry_url}/api/v2/appstream/#{name}")
      return nil if app.nil? || app['id'].blank?
      app['stats'] = fetch_stats(name)
      app
    rescue
      nil
    end

    def fetch_stats(name)
      body = get_raw_no_exception("#{@registry_url}/api/v2/stats/#{name}")
      stats = Oj.load(body) if body.present?
      stats.is_a?(Hash) ? stats : {}
    rescue Faraday::Error, Oj::ParseError
      {}
    end

    def merge_existing_metadata(existing, metadata)
      existing.slice('installs_last_month').merge(metadata)
    end

    def map_package_metadata(app)
      return false if app.blank? || app['id'].blank?

      urls = app['urls'] || {}
      flathub_metadata = app['metadata'] || {}
      bundle = app['bundle'] || {}

      attributes = {
        name: app['id'],
        description: app['summary'].presence || strip_html(app['description'])&.truncate(500),
        homepage: urls['homepage'],
        licenses: app['project_license'],
        repository_url: repo_fallback(urls['vcs_browser'], urls['homepage']),
        keywords_array: Array(app['categories']) + Array(app['keywords']),
        namespace: app['developer_name'],
        releases: app['releases'],
        metadata: {
          display_name: app['name'],
          type: app['type'],
          icon: app['icon'],
          runtime: bundle['runtime'],
          sdk: bundle['sdk'],
          urls: urls.compact,
          verified: flathub_metadata['flathub::verification::verified'],
          verification_method: flathub_metadata['flathub::verification::method'],
          is_eol: app['is_eol'],
          installs_last_month: app.dig('stats', 'installs_last_month'),
        }.compact
      }
      total = app.dig('stats', 'installs_total')
      attributes.merge!(downloads: total, downloads_period: 'total') unless total.nil?
      attributes
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      Array(pkg_metadata[:releases]).map do |release|
        next if release['version'].blank?
        {
          number: release['version'],
          published_at: release['timestamp'].present? ? Time.at(release['timestamp'].to_i) : nil,
          metadata: {
            release_type: release['type'],
            url: release['url'],
            urgency: release['urgency'],
          }.compact
        }
      end.compact
    end

    def after_package_synced(package)
      version = package.latest_version
      return unless version

      version.with_lock do
        sync_dependency(version, 'runtime', package.metadata['runtime'])
        sync_dependency(version, 'build', package.metadata['sdk'])
      end
    end

    def sync_dependency(version, kind, ref)
      dependencies = version.dependencies.where(kind: kind, ecosystem: 'flathub')
      return dependencies.delete_all if ref.blank?

      name, _arch, branch = ref.split('/')
      dependency = dependencies.first_or_initialize
      dependency.package_id = nil if dependency.package_name != name
      dependency.update!(package_name: name, requirements: branch.presence || '*')
    end

    def strip_html(str)
      return nil if str.blank?
      Nokogiri::HTML(str).text.squish
    end
  end
end

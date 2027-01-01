# frozen_string_literal: true

module Ecosystem
  class Actions < Base

    def self.purl_type
      'githubactions'
    end

    def purl_params(package, version = nil)
      parts = package.name.split('/')
      {
        type: purl_type,
        namespace: parts[0...-1].join('/'),
        name: parts.last,
        version: version.try(:number).try(:encode, 'iso-8859-1', invalid: :replace, undef: :replace, replace: '')
      }
    end

    def check_status_url(package)
      package.repository_url
    end

    def check_status(package)
      pkg = fetch_package_metadata(package.name)
      return nil if pkg.present? && pkg.is_a?(Hash) && pkg['name'].present?

      # Use raw.githubusercontent.com to avoid GitHub.com rate limits
      parts = package.name.split('/')
      return nil if parts.length < 2
      full_name = parts[0..1].join('/')
      path = parts.length > 2 ? parts[2..-1].join('/') : nil

      default_branch = package.metadata&.dig('default_branch') || 'main'
      yaml_path = path.present? ? "#{path}/action" : "action"

      url = "https://raw.githubusercontent.com/#{full_name}/#{default_branch}/#{yaml_path}.yml"

      connection = Faraday.new(url) do |faraday|
        faraday.use Faraday::FollowRedirects::Middleware
        faraday.request :instrumentation
        faraday.adapter Faraday.default_adapter
      end

      response = connection.head(url)
      return nil unless [400, 404, 410].include?(response.status)

      # Try .yaml extension before marking as removed
      yaml_url = "https://raw.githubusercontent.com/#{full_name}/#{default_branch}/#{yaml_path}.yaml"
      response = connection.head(yaml_url)
      return 'removed' if [400, 404, 410].include?(response.status)

      nil
    rescue => e
      Rails.logger.warn("Error checking status for action #{package.id} (#{package.name}): #{e.message}")
      nil
    end

    def registry_url(package, _version = nil)
      "https://github.com/#{package.name}"
    end

    def fetch_package_metadata_uncached(name)
      parts = name.split('/')
      return nil if parts.length < 2
      return nil unless parts[0].match?(/^[a-z\d](?:[a-z\d]|-(?=[a-z\d])){0,38}$/i) # valid github username
      full_name = parts[0..1].join('/')
      if parts.length > 2
        path = parts[2..-1].join('/') 
      else
        path = nil
      end

      yaml_path = path.present? ? "#{path}/action" : "action"

      json = get_json("https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/#{full_name}")
      return nil if json.nil?
      return nil if json['error'].present?
      
      yaml = get_raw_no_exception("https://raw.githubusercontent.com/#{full_name}/#{json['default_branch']}/#{yaml_path}.yml")

      if yaml.blank?
        yaml = get_raw_no_exception("https://raw.githubusercontent.com/#{full_name}/#{json['default_branch']}/#{yaml_path}.yaml")
      end

      if yaml.blank?
        tags = get_json(json['tags_url'] + '?per_page=1000')
        Array(tags).each do |tag|
          yaml = get_raw_no_exception("https://raw.githubusercontent.com/#{full_name}/#{tag['name']}/#{yaml_path}.yml")
          yaml = get_raw_no_exception("https://raw.githubusercontent.com/#{full_name}/#{tag['name']}/#{yaml_path}.yaml") if yaml.blank?
          break if yaml.present?
        end
      end

      return nil unless yaml.present?

      yaml = YAML.safe_load(yaml)

      return nil unless yaml.present? && yaml.is_a?(Hash)

      json.merge('name' => name, 'repository_url' => "https://github.com/#{full_name}", 'yaml' => yaml, 'path' => path)
    rescue
      nil
    end

    def recently_updated_package_names
      get_json_array("https://repos.ecosyste.ms/api/v1/package_names/actions").first(20)
    rescue
      []
    end

    def download_url(package, version = nil)
      if version.present?
        version.metadata["download_url"]
      else
        return nil if package.repository_url.blank?
        return nil unless package.repository_url.include?('/github.com/')
        full_name = package.repository_url.gsub('https://github.com/', '').gsub('.git', '')
        
        "https://codeload.github.com/#{full_name}/tar.gz/refs/heads/#{package.metadata['default_branch'] || 'master'}"
      end
    end

    def all_package_names
      get_json_array("https://repos.ecosyste.ms/api/v1/package_names/actions")
    rescue
      []
    end

    def map_package_metadata(package)
      return nil unless package
      metadata = {
        name: package['name'],
        description: package['yaml']['description'].presence || package["description"],
        repository_url: package["repository_url"],
        licenses: package['license'],
        keywords_array: package['topics'],
        homepage: package["homepage"],
        tags_url: package["tags_url"],
        releases_url: package["releases_url"],
        namespace: package["owner"],
        metadata: package['yaml'].merge('default_branch' => package['default_branch'], 'path' => package['path'])
      }
      metadata.delete(:releases_url) if metadata[:releases_url].blank?
      metadata
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      return [] unless pkg_metadata[:tags_url]
      tags_json = get_json(pkg_metadata[:tags_url]+"?per_page=#{REPOS_TAGS_PER_PAGE}")
      return [] if tags_json.blank?

      releases_by_tag = {}
      if pkg_metadata[:releases_url]
        releases_json = begin
          get_json(pkg_metadata[:releases_url]+'?per_page=1000') || []
        rescue StandardError
          []
        end
        releases_by_tag = releases_json.index_by { |release| release['tag_name'] }
      end

      tags_json.map do |tag|
        release = releases_by_tag[tag['name']]
        metadata = {
          sha: tag['sha'],
          download_url: tag['download_url']
        }
        metadata[:immutable] = release['immutable'] if [true, false].include?(release&.fetch('immutable', nil))

        {
          number: tag['name'],
          published_at: tag['published_at'],
          metadata: metadata
        }
      end
    rescue StandardError
      []
    end

    def update_existing_versions(package, versions_metadata)
      sync_tag_backed_versions(package, versions_metadata)

      immutable_by_number = versions_metadata.each_with_object({}) do |version, result|
        version = version.with_indifferent_access
        metadata = version[:metadata]&.with_indifferent_access || {}
        next unless metadata.key?(:immutable)
        next unless [true, false].include?(metadata[:immutable])

        result[version[:number].to_s.downcase] = metadata[:immutable]
      end

      package.versions.select(:id, :number, :metadata).find_each do |version|
        normalized_number = version.number.downcase
        next unless immutable_by_number.key?(normalized_number)

        immutable = immutable_by_number[normalized_number]
        next if version.immutable == immutable

        version.update_columns(
          metadata: (version.metadata || {}).merge('immutable' => immutable),
          updated_at: Time.current
        )
      end
    end

    def merge_version_metadata(existing_metadata, new_metadata)
      existing_metadata = (existing_metadata || {}).with_indifferent_access
      new_metadata = (new_metadata || {}).with_indifferent_access
      immutable = new_metadata[:immutable]

      return new_metadata if [true, false].include?(immutable)

      new_metadata.delete(:immutable)
      existing_immutable = existing_metadata[:immutable]
      new_metadata[:immutable] = existing_immutable if [true, false].include?(existing_immutable)
      new_metadata
    end

    def dependencies_metadata(name, version, package)
      return [] unless package[:repository_url]
      github_name_with_owner = GithubUrlParser.parse(package[:repository_url]) 
      return [] unless github_name_with_owner

      if package[:metadata]['path'].present?
        url = "https://raw.githubusercontent.com/#{github_name_with_owner}/#{version}/#{package[:metadata]['path']}/action.yml"
      else
        url = "https://raw.githubusercontent.com/#{github_name_with_owner}/#{version}/action.yml"
      end

      deps = get_raw_no_exception(url)
      return [] unless deps.present?
      Bibliothecary::Parsers::Actions.parse_manifest(deps).dependencies.filter_map do |dep|
        # The parser also reports a node action's entry file, a Dockerfile path and local actions
        next if dep[:type] == 'javascript'
        next if dep[:type] == 'docker' && !dep[:name].start_with?('docker://')
        next if dep[:name].start_with?('./')
        {
          package_name: dep[:name],
          requirements: dep[:requirement].chomp.presence || '*',
          kind: dep[:type],
          ecosystem: 'actions'
        }
      end
    rescue StandardError => e
      Rails.logger.error("Actions dependencies_metadata #{name}@#{version}: #{e.class} #{e.message}")
      []
    end

    def crawl_marketplace_list(query, category, max_pages = 50)
      slugs = Set.new
      (1..max_pages).each do |page|
        url = "https://github.com/marketplace?page=#{page}&type=actions" + (category ? "&category=#{category}" : "") + (query ? "&query=#{query}" : "")
        response = Faraday.get(url)
        doc = Nokogiri::HTML(response.body)
        links = doc.css('.d-md-flex.flex-wrap.mb-4 a')
        break if links.blank?
        links.each do |link|
          slugs << link['href']
        end
        RegistryMetrics.wait('github.com') { sleep 1 }
      end
      slugs
    end
    
    def crawl_marketplace_category(category)
      slugs = Set.new 
      ["created-desc", "created-asc", "popularity-desc", "popularity-asc"].each do |sort|
        slugs.merge crawl_marketplace_list("sort%3A#{sort}", category)
      end
      slugs
    end
    
    def crawl_marketplace
      slugs = Set.new
      fetch_marketplace_categories.each do |category|
        slugs.merge crawl_marketplace_category(category)
      end
      slugs
      convert_slugs_to_repos(slugs)
    end

    def crawl_recent_marketplace
      slugs = Set.new
      fetch_marketplace_categories.each do |category|
        slugs.merge crawl_marketplace_list("sort%3Acreated-desc", category, 1)
      end
      slugs
      convert_slugs_to_repos(slugs)
    end

    def fetch_marketplace_categories
      url = "https://github.com/marketplace?query=sort%3Apopularity-asc&type=actions"
      response = Faraday.get(url)
      doc = Nokogiri::HTML(response.body)
      categories = doc.css('.Link--muted.filter-item.py-2.mb-0').map { |link| link['href'] }
    
      category_slugs = categories.map do |category|
        Rack::Utils.parse_nested_query(URI.parse(category).query)['category']
      end.compact
    
      all_categories = Set.new
    
      category_slugs.each do |category_slug|
        all_categories << category_slug
        url = "https://github.com/marketplace?query=sort%3Apopularity-asc&type=actions&category=#{category_slug}"
        response = Faraday.get(url)
        doc = Nokogiri::HTML(response.body)
        sub_categories = doc.css('.Link--muted.filter-item.py-1.mb-0').map { |link| link['href'] }
        sub_categories_slugs = sub_categories.map do |category|
          Rack::Utils.parse_nested_query(URI.parse(category).query)['category']
        end.compact
        all_categories.merge sub_categories_slugs
        RegistryMetrics.wait('github.com') { sleep 1 }
      end
      all_categories
    end
    
    def convert_slugs_to_repos(slugs)
      repo_names = Set.new
    
      slugs.each do |slug|
        begin
        url = "https://github.com#{slug}"
        response = Faraday.get(url)
        next unless response.success?
        doc = Nokogiri::HTML(response.body)
        name = doc.css('.octicon-repo').last.parent['href'].gsub('https://github.com/', '')
        repo_names << name
        rescue
          puts "Error: #{url}"
        end
        RegistryMetrics.wait('github.com') { sleep 1 }
      end
      repo_names
    end
    
  end
end

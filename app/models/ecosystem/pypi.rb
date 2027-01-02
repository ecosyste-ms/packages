# frozen_string_literal: true

module Ecosystem
  class Pypi < Base

    PEP_508_NAME_REGEX = /[A-Z0-9][A-Z0-9._-]*[A-Z0-9]|[A-Z0-9]/i.freeze
    PEP_508_NAME_WITH_EXTRAS_REGEX = /(^#{PEP_508_NAME_REGEX}\s*(?:\[#{PEP_508_NAME_REGEX}(?:,\s*#{PEP_508_NAME_REGEX})*\])?)/i.freeze

    def purl_params(package, version = nil)
      {
        type: purl_type,
        namespace: nil,
        name: package.name.downcase.gsub('_', '-'),
        version: version.try(:number).try(:encode,'iso-8859-1')
      }
    end


    def registry_url(package, version = nil)
      "#{@registry_url}/project/#{package.name}/#{version}"
    end

    def install_command(package, version = nil)
      "pip install #{package.name}" + (version ? "==#{version}" : "") + " --index-url #{@registry_url}/simple"
    end

    def documentation_url(package, version = nil)
      return package.metadata['documentation'] if package.metadata['documentation'].present?
      "https://#{package.name}.readthedocs.io/" + (version ? "en/#{version}" : "")
    end

    def download_url(_package, version)
      return nil unless version.present?
      version.metadata['download_url']
    end

    def all_package_names
      index = Nokogiri::HTML(get_raw("#{@registry_url}/simple/"))
      index.css("a").map(&:text).map(&:downcase)
    rescue
      []
    end

    def historical_sync_limit(budget)
      budget - budget / 3
    end

    def recently_updated_package_names
      u = "#{@registry_url}/rss/updates.xml"
      updated = feed_titles(u)
      u = "#{@registry_url}/rss/packages.xml"
      new_packages = feed_titles(u)
      (updated.map { |t| t.split(" ").first } + new_packages.map { |t| t.split(" ").first }).map(&:downcase).uniq
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      get("#{@registry_url}/pypi/#{name}/json")
    rescue
      {}
    end

    def map_package_metadata(package)
      return false if package["info"].nil?
      h = {
        name: package["info"]["name"].downcase,
        description: package["info"]["summary"],
        homepage: (package["info"]["home_page"].presence || package.dig("info", "project_urls", "Homepage").presence || package.dig("info", "project_urls", "Home")),
        keywords_array: parse_keywords(package["info"]["keywords"]),
        licenses: licenses(package),
        repository_url: parse_repository_url(package),
        releases: package['releases'],
        downloads_period: 'last-month',
        metadata: {
          "funding" => fetch_funding_link(package.dig("info", "project_urls") || {}, %w[donate donation funding sponsor]),
          "documentation" => package.dig("info", "project_urls", "Documentation"),
          "classifiers" => package["info"]["classifiers"],
          "normalized_name" => package["info"]["name"].downcase.gsub(/[-_.]+/, '-'),
          "project_status" => package["project-status"]
        }
      }

      # TODO add more supported metadata from https://github.com/pypi/warehouse/blob/main/warehouse/templates/packaging/detail.html

      downloads = downloads(package)
      h[:downloads] = downloads if downloads.present?
      h
    end

    def fetch_funding_link(object, keys)
      # Normalize keys to lowercase for case-insensitive lookup
      # return after the first element found
      keys.each do |key|
        value = object.find { |k, _|
            k.downcase == key
          }&.last
        return value if value
      end
      
      nil
    end

    def parse_repository_url(package)
      project_urls = package.dig("info", "project_urls") || {}

      priority_labels = ["repository", "source", "sourcecode", "code", "github"]
      priority_url = nil

      priority_labels.each do |label|
        url = project_urls.find { |k, _| k.gsub(/[\s\-_.]/, '').downcase == label }&.last
        if url.present?
          parsed = UrlParser.try_all(url) rescue nil
          if parsed && !parsed.include?('github.com/sponsors')
            priority_url = parsed
            break
          end
        end
      end

      return priority_url if priority_url.present?

      repo_url = repo_fallback(find_repository_url(project_urls.values), package["info"]["home_page"])
      return repo_url if repo_url.present?

      parse_repository_url_from_description(package["info"]["description"], package["info"]["name"])
    end

    def parse_repository_url_from_description(description, package_name)
      description = description.to_s
      package_name = package_name.to_s.downcase
      return nil unless description.present?

      urls = URI.extract(description.gsub(/[\[\]]/, ' '), ['http', 'https']).map { |u| u.chomp('.') }

      matches = urls.map do |url|
        begin
          parsed = UrlParser.try_all(url)
          parsed if parsed&.include?(package_name)
        rescue
          nil
        end
      end.compact.group_by(&:itself).transform_values(&:count).sort_by { |k, v| -v }

      matches.any? ? matches[0][0] : nil
    end

    def parse_keywords(keywords)
      return [] if keywords.blank?
      if keywords.include?(",")
        keywords.split(/\s*,\s*/).reject(&:blank?)
      else
        keywords.split(/\s+/).reject(&:blank?)
      end
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      clear_version_cache
      name = pkg_metadata[:name]
      @new_release_numbers = Set.new
      pkg_metadata[:releases].filter_map do |k, v|
        next if existing_version_numbers.include?(k)

        @new_release_numbers << k
        if v == []
          {
            number: k,
            published_at: nil,
            status: nil,
            integrity: nil,
            licenses: nil,
            metadata: {
              download_url: nil
            }
          }
        else
          {
            number: k,
            published_at: v[0]["upload_time"],
            status: v.all? { |file| file['yanked'] } ? 'yanked' : nil,
            integrity: 'sha256-' + v[0]['digests']['sha256'],
            licenses: version_licenses(name, k),
            metadata: {
              download_url: v[0]['url'],
              requires_python: v[0]['requires_python'],
              yanked: v[0]['yanked'],
              yanked_reason: v[0]['yanked_reason'],
              packagetype: v[0]['packagetype'],
              python_version: v[0]['python_version'],
              size: v[0]['size'],
              has_sig: v[0]['has_sig']
            }
          }
        end
      end
    end

    def update_existing_versions(package, _versions_metadata)
      releases = fetch_package_metadata(package.name).fetch('releases', {})
      yanked, available = releases.reject { |_, files| files.blank? }
                                  .partition { |_, files| files.all? { |file| file['yanked'] } }
      newly_yanked = package.versions.where(number: yanked.map(&:first)).where("status IS DISTINCT FROM 'yanked'")
      restored = package.versions.where(number: available.map(&:first), status: 'yanked')

      newly_yanked.or(restored).select(:id, :number, :metadata).find_each do |version|
        files = releases[version.number]
        status = files.all? { |file| file['yanked'] } ? 'yanked' : nil
        metadata = (version.metadata || {}).merge(files.first.slice('yanked', 'yanked_reason'))
        version.update_columns(status: status, metadata: metadata, updated_at: Time.current)
      end
    end

    def artifacts_metadata(package_metadata)
      releases = package_metadata[:releases] || package_metadata['releases']
      return unless releases.is_a?(Hash)

      releases.each_with_object({}) do |(number, files), result|
        next unless files.is_a?(Array) && files.all? { |file| file.is_a?(Hash) && file['filename'].present? }

        result[number.to_s] = files.map { |file| artifact_metadata(file) }
      end
    end

    def artifact_metadata(file)
      metadata = {
        digests: file['digests'],
        requires_python: file['requires_python'],
        yanked_reason: file['yanked_reason'],
        python_version: file['python_version'],
        has_sig: file['has_sig']
      }
      tags = wheel_tags(file['filename']) if file['packagetype'] == 'bdist_wheel'
      metadata[:wheel_tags] = tags if tags

      {
        identifier: file['filename'],
        filename: file['filename'],
        kind: file['packagetype'] == 'bdist_wheel' ? 'wheel' : file['packagetype'],
        download_url: file['url'],
        size: file['size'],
        published_at: file['upload_time_iso_8601'] || file['upload_time'],
        status: file['yanked'] ? 'yanked' : nil,
        integrity: file.dig('digests', 'sha256').presence&.then { |digest| "sha256-#{digest}" },
        metadata: metadata
      }
    end

    def wheel_tags(filename)
      parts = File.basename(filename, '.whl').split('-')
      return if parts.length < 5

      {
        python: parts[-3],
        abi: parts[-2],
        platform: parts[-1]
      }
    end

    def parse_pep_508_dep_spec(dep)
      name, requirement = dep.split(PEP_508_NAME_WITH_EXTRAS_REGEX, 2).last(2)
      version, environment_markers = requirement.split(";").map(&:strip)

      # remove whitespace from name
      # remove parentheses surrounding version requirement
      [name.remove(/\s/), version&.remove(/[()]/) || "", environment_markers || ""]
    end

    def fetch_version(name, version)
      version_json(name, version) || {}
    rescue StandardError
      {}
    end

    def version_json(name, version)
      cached_lookup([name, version]) do
        dependency_json("#{@registry_url}/pypi/#{name}/#{version}/json")
      end
    end

    def cached_lookup(key)
      @version_cache ||= {}
      unless @version_cache.key?(key)
        @version_cache[key] = begin
          yield
        rescue DependenciesUnavailable => e
          e
        end
      end
      result = @version_cache[key]
      raise result if result.is_a?(DependenciesUnavailable)
      result
    end

    def clear_version_cache
      @version_cache = {}
      @new_release_numbers = nil
    end

    def version_licenses(name, version)
      licenses(fetch_version(name, version))
    end

    def dependencies_metadata(name, version, package)
      json = version_json(name, version)
      return [] unless json
      raise DependenciesUnavailable, "Missing info for #{name} #{version}" unless json["info"].is_a?(Hash)
      requires_dist = json["info"]["requires_dist"]
      if requires_dist.nil?
        # Explicit retries have no package payload. Syncs revisit every empty release.
        return [] if package && !@new_release_numbers&.include?(version)
        requires_dist = wheel_requirements(name, version, json["urls"])
      end
      raise DependenciesUnavailable, "Invalid requirements for #{name} #{version}" unless requires_dist.is_a?(Array)

      requires_dist.map { |dep| dependency_metadata(dep) }
    end

    def wheel_requirements(name, version, files)
      return [] unless @registry_url.to_s.delete_suffix('/') == 'https://pypi.org' && files.is_a?(Array)
      return [] unless files.all? { |file| file.is_a?(Hash) }
      wheels = files.select { |file| file['packagetype'] == 'bdist_wheel' && !file['yanked'] }
      return [] if wheels.empty?

      project = name.downcase.gsub(/[-_.]+/, '-')
      index = cached_lookup([:wheel_index, project]) { wheel_index(project) }
      sources = {}
      wheels.each do |wheel|
        url = wheel['url']
        return [] unless url.to_s.match?(%r{\Ahttps://files\.pythonhosted\.org/packages/[a-zA-Z0-9./_+%-]+\.whl\z})
        digest = index[url]
        return [] unless digest
        sources[digest] ||= url
      end

      agreed = nil
      sources.each do |digest, url|
        body = dependency_body("#{url}.metadata", accept: 'application/octet-stream')
        return [] unless body
        raise DependenciesUnavailable, "Invalid wheel metadata for #{name} #{version}" unless Digest::SHA256.hexdigest(body) == digest

        requirements = wheel_headers(body, project, version)
        return [] if requirements.empty? || (agreed && requirements != agreed)
        agreed = requirements
      end
      agreed
    end

    def wheel_index(project)
      json = dependency_json("https://pypi.org/simple/#{project}/", accept: 'application/vnd.pypi.simple.v1+json')
      files = json ? json['files'] : []
      raise DependenciesUnavailable, "Invalid wheel index for #{project}" unless files.is_a?(Array)

      files.each_with_object({}) do |file, index|
        metadata = file['core-metadata']
        index[file['url']] = metadata['sha256'] if metadata.is_a?(Hash) && metadata['sha256'].present?
      end
    end

    def wheel_headers(body, project, version)
      body = body.dup.force_encoding(Encoding::UTF_8)
      return [] unless body.valid_encoding?

      headers = body.split(/\r?\n\r?\n/, 2).first.to_s.gsub(/\r?\n[ \t]+/, ' ').lines
      fields = headers.filter_map do |line|
        key, separator, value = line.partition(':')
        [key.downcase, value.strip] if separator.present?
      end
      return [] unless fields.assoc('name')&.last&.downcase&.gsub(/[-_.]+/, '-') == project
      return [] unless fields.assoc('version')&.last == version

      fields.filter_map { |key, value| value if key == 'requires-dist' }.sort
    end

    def dependency_metadata(dep)
      name, version, environment_markers = parse_pep_508_dep_spec(dep)
      {
        package_name: name,
        requirements: version.presence || "*",
        kind: environment_markers.presence || "runtime",
        optional: environment_markers.present?,
        ecosystem: self.class.name.demodulize.downcase,
      }
    end

    def downloads(package)
      get_json("https://pypistats.org/api/packages/#{package["info"]["name"].downcase}/recent").fetch('data',{}).fetch('last_month')
    rescue
      nil
    end

    LICENSE_IDENTIFIER_MAX_LENGTH = 100
    UNKNOWN_LICENSE_VALUES = %w[unknown none].freeze

    def licenses(package)
      info = package["info"] || {}
      return info["license_expression"] if info["license_expression"].present?

      license = info["license"]&.strip
      return license if license_identifier?(license)

      license_classifiers = (info["classifiers"] || []).select { |c| c.start_with?("License :: ") }
      return license_classifiers.map { |l| l.split(":: ").last }.join(",") if license_classifiers.any?

      return nil if license.blank? || UNKNOWN_LICENSE_VALUES.include?(license.downcase)
      license
    end

    def license_identifier?(license)
      return false if license.blank?
      return false if UNKNOWN_LICENSE_VALUES.include?(license.downcase)
      license.length <= LICENSE_IDENTIFIER_MAX_LENGTH && !license.include?("\n")
    end

    def package_find_names(package_name)
      [
        package_name,
        package_name.gsub("-", "_"),
        package_name.gsub("_", "-"),
      ]
    end
    
    def maintainers_metadata(name)
      json = fetch_package_metadata(name)
      roles = json.dig("ownership", "roles") || []

      roles.map do |entry|
        {
          uuid: entry["user"],
          login: entry["user"],
          role: entry["role"]
        }
      end
    rescue StandardError
      []
    end

    def maintainer_url(maintainer)
      "https://pypi.org/user/#{maintainer.login}/"
    end

    def check_status(package)
      json = fetch_package_metadata(package.name)

      if json.blank?
        url = check_status_url(package)
        response = Faraday.get(url)
        return "removed" if [400, 404, 410].include?(response.status)
        json = get_json("#{@registry_url}/pypi/#{package.name}/json") rescue nil
      end

      if json.present?
        project_status = json.dig("project-status", "status")
        return project_status if project_status.present? && project_status != "active"
      end
    end
  end
end

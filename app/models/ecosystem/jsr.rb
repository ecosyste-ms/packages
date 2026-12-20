module Ecosystem
  class Jsr < Base
    API = "https://api.jsr.io"

    def purl_params(package, version = nil)
      scope, name = package.name.split("/", 2)
      super.merge(namespace: scope, name: name)
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/#{package.name}" + (version ? "@#{version}" : "")
    end

    def install_command(package, version = nil)
      "deno add jsr:#{package.name}" + (version ? "@#{version}" : "")
    end

    def documentation_url(package, version = nil)
      "#{registry_url(package, version)}/doc"
    end

    def download_url(_package, version = nil)
      version&.metadata&.dig("download_url")
    end

    def all_package_names
      names = []
      listed = 0
      page = 1
      loop do
        result = get("#{API}/packages?limit=100&page=#{page}")
        break if result["items"].blank?

        listed += result["items"].size
        names.concat(result["items"].reject { |item| item["versionCount"] == 0 }.map { |item| "@#{item['scope']}/#{item['name']}" })
        break if listed >= result["total"]
        page += 1
      end
      names.uniq
    end

    def recently_updated_package_names
      stats = get("#{API}/stats")
      newest = stats["newest"].map { |item| "@#{item['scope']}/#{item['name']}" }
      updated = stats["updated"].map { |item| "@#{item['scope']}/#{item['package']}" }
      (newest + updated).uniq
    end

    def fetch_package_metadata_uncached(name)
      url = package_api_url(name)
      fetch_json(url) if url
    end

    def map_package_metadata(package)
      return false unless package && package["scope"].present? && package["name"].present?
      return false if package["versionCount"] == 0

      repo = package["githubRepository"]
      {
        name: "@#{package['scope']}/#{package['name']}",
        namespace: package["scope"],
        description: package["description"],
        repository_url: ("https://github.com/#{repo['owner']}/#{repo['name']}" if repo),
        metadata: {
          "dist-tags" => { "latest" => package["latestVersion"] },
          archived: package["isArchived"],
          runtime_compat: package["runtimeCompat"]
        }
      }
    end

    def versions_metadata(pkg_metadata, _existing_version_numbers = [])
      name = pkg_metadata[:name]
      versions = fetch_json("#{@registry_url}/#{name}/meta.json")&.dig("versions")
      return [] if versions.blank?

      npm_name = name.delete_prefix("@").sub("/", "__")
      npm = fetch_json("https://npm.jsr.io/@jsr/#{npm_name}")
      versions.map do |number, version|
        dist = npm&.dig("versions", number, "dist")
        {
          number: number,
          published_at: version["createdAt"],
          status: ("yanked" if version["yanked"]),
          integrity: dist&.dig("integrity"),
          metadata: { download_url: dist&.dig("tarball") }
        }
      end
    end

    def update_existing_versions(package, versions_metadata)
      releases = versions_metadata.index_by { |release| release[:number] }
      incomplete = package.versions.where(status: nil, integrity: nil)
      package.versions.where(status: "yanked").or(incomplete).find_each do |version|
        release = releases[version.number]
        version.update!(release) if release && release[:status].nil?
      end
    end

    def dependencies_metadata(name, version, _package)
      url = package_api_url(name)
      return [] unless url

      get_json_array("#{url}/versions/#{version}/dependencies").map do |dep|
        {
          package_name: dep["name"],
          requirements: dep["constraint"],
          kind: "runtime",
          ecosystem: dep["kind"]
        }
      end.uniq
    end

    private

    def fetch_json(url)
      body = get_raw_no_exception(url)
      Oj.load(body) if body.present?
    end

    def package_api_url(name)
      match = name.match(%r{\A@([a-z0-9-]+)/([a-z0-9-]+)\z})
      "#{API}/scopes/#{match[1]}/packages/#{match[2]}" if match
    end
  end
end

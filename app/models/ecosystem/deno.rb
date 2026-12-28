module Ecosystem
  class Deno < Base
    def registry_url(package, version = nil)
      "https://deno.land/x/#{package.name}"  + (version ? "@#{version}" : "")
    end
    def download_url(_package, version = nil)
      return nil unless version.respond_to?(:metadata) && version.metadata
      return nil unless version.metadata['source_type'] == 'github'
      repo = version.metadata['source_repository'].presence or return nil
      ref  = version.metadata['source_ref'].presence or return nil
      "https://codeload.github.com/#{repo}/tar.gz/refs/tags/#{ref}"
    end
    def documentation_url(package, version = nil)
      if version
        "https://doc.deno.land/https://deno.land/x/#{package.name}@#{version}/mod.ts"
      else 
        "https://doc.deno.land/https://deno.land/x/#{package.name}/mod.ts"
      end
    end

    def versions_url(name)
      "https://cdn.deno.land/#{CGI.escape(name)}/meta/versions.json"
    end

    def check_status_url(package)
      versions_url(package.name)
    end

    def check_status(package)
      # A missing CDN object is inconclusive for archived modules.
      false unless fetch_package_metadata(package.name)
    end

    def all_package_names
      []
    end

    def recently_updated_package_names
      []
    end

    def archive_json(url)
      response = request(url)
      return unless response.success?

      data = Oj.load(response.body)
      data if data.is_a?(Hash)
    rescue Faraday::Error, Oj::ParseError
      nil
    end

    def release_metadata(name, version)
      archive_json("https://cdn.deno.land/#{CGI.escape(name)}/versions/#{CGI.escape(version)}/meta/meta.json")
    end

    def fetch_package_metadata_uncached(name)
      index = archive_json(versions_url(name))
      versions = index&.fetch('versions', nil)
      return unless versions.is_a?(Array) && versions.any? && versions.all? { |v| v.is_a?(String) && v.present? }

      metadata = { name: name, versions: versions }
      latest = index['latest']
      return metadata unless versions.include?(latest)

      release = release_metadata(name, latest)
      source = release&.fetch('upload_options', nil)
      if source.is_a?(Hash) && source['type'] == 'github' && source['repository'].present?
        metadata[:repository_url] = "https://github.com/#{source['repository']}"
      end
      metadata
    end

    def map_package_metadata(package)
      package
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      pkg_metadata[:versions].reject{|v| existing_version_numbers.include?(v)}.map do |version|
        begin
          ver = release_metadata(pkg_metadata[:name], version)
          next unless ver
          {
            number: version,
            published_at: ver['uploaded_at'],
            metadata: {
              'source_type'       => (ver['upload_options'] || {})['type'],
              'source_repository' => (ver['upload_options'] || {})['repository'],
              'source_ref'        => (ver['upload_options'] || {})['ref'],
            },
          }
        rescue
          nil
        end
      end.compact
    end

    def dependencies_metadata(name, version, _mapped_package)
      nodes = get("https://cdn.deno.land/#{name}/versions/#{CGI.escape(version)}/meta/deps_v2.json").fetch("graph", {}).fetch("nodes", {})
      deps = nodes.select{|k,v| k.split('/')[4] == "#{name}@#{version}"}
                  .map{|k,v| v['deps']}.flatten.uniq
                  .map{|k| k.split('/')[4]}.uniq
                  .select{|k| k.include?('@')}
                  .map{|k| k.split('@')}

      deps.map do |name, requirement|
          {
            package_name: name,
            requirements: requirement,
            kind: "runtime",
            ecosystem: self.class.name.demodulize.downcase,
          }
        end
    end
  end
end

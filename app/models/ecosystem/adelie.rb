# frozen_string_literal: true
module Ecosystem
  class Adelie < Base

    def sync_in_batches?
      true
    end

    def sync_maintainers_inline?
      true
    end

    def has_dependent_repos?
      false
    end

    def version_scheme
      'apk'
    end

    def purl_params(package, version = nil)
      {
        type: version_scheme,
        namespace: 'adelie',
        name: package.name.encode('iso-8859-1'),
        version: version.try(:number).try(:encode,'iso-8859-1'),
        qualifiers: { 'arch' => package.metadata['architecture'] }
      }
    end

    def registry_url(package, version = nil)
      "https://pkg.adelielinux.org/current/#{package.name}"
    end

    def download_url(package, version)
      return nil unless version.present?
      "https://distfiles.adelielinux.org/adelie/current/#{package.metadata['repository']}/#{package.metadata['architecture']}/#{package.name}-#{version.number}.apk"
    end

    def install_command(package, version = nil)
      "apk add #{package.name}"
    end
    
    def check_status(package)
      return "removed" if fetch_package_metadata(package.name).blank?
    end

    def fetch_packages(repository, architecture)
      url = "https://distfiles.adelielinux.org/adelie/current/#{repository}/#{architecture}/APKINDEX.tar.gz"
      cache_key = "adelie-current-#{repository}-#{architecture}"
      cached_file = download_and_cache(url, cache_key)
      parse_apkindex(cached_file, repository)
    rescue
      @incomplete_index = true
      []
    end
 
    def packages
      @packages ||= begin
        
        # TODO architectures ['x86_64', 'aarch64', 'ppc64', 'ppc', 'armv7', 'pmmx']
        
        system_packages = fetch_packages('system', 'x86_64')
        user_packages = fetch_packages('user', 'x86_64')
        system_packages + user_packages
        
      end
    end

    def packages_by_name
      @packages_by_name ||= packages.each_with_object({}) { |pkg, index| index[pkg['P']] ||= pkg }
    end

    def catalog_version_numbers(name)
      [packages_by_name.dig(name, 'V')]
    end

    def all_package_names
      packages_by_name.keys
    end

    def recently_updated_package_names
      packages.sort_by{|p| p['t'].to_i}.reverse.map{|p| p['P'] }.first(100)
    end

    def fetch_package_metadata_uncached(name)
      packages_by_name[name]
    end

    def map_package_metadata(pkg_metadata)
      return false if pkg_metadata.blank? || pkg_metadata["P"].blank?
      # format: https://wiki.alpinelinux.org/wiki/Apk_spec
      {
        name: pkg_metadata["P"],
        description: pkg_metadata["T"],
        homepage: pkg_metadata["U"],
        licenses: pkg_metadata["L"],
        repository_url: repo_fallback(pkg_metadata["U"], pkg_metadata["U"]),
        namespace: pkg_metadata["r"],
        metadata: {
          repository: pkg_metadata["r"],
          architecture: pkg_metadata['A'],
        }
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      data = fetch_package_metadata(pkg_metadata[:name])
      return [] if data.nil?
      [
        {
          number: data['V'],
          published_at: Time.at(data['t'].to_i),
          licenses: data['L'],
          integrity: data['C'],
          metadata: {
            architecture: data['A'],
            size: data['S'],
            installed_size: data['I'],
            checksum: data['C'],
            commit: data['c'],
            origin: data['o'],
            provides: data['p'],
            install_if: data['i'],
          }
        }
      ]
    end

    def dependencies_metadata(name, version, pkg_metadata)
      data = fetch_package_metadata(name)
      return [] if data.nil? || data['D'].blank?
      deps = data['D'].split(' ').map{|dep| packages.select{|pkg| pkg['p']&& pkg['p'].include?(dep)}.first || packages.select{|pkg| pkg['P'] == dep}.first  }.compact.uniq
      deps.map do |dep|
        {
          package_name: dep['P'],
          requirements: '*',
          kind: 'install',
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def maintainers_metadata(name)
      data = fetch_package_metadata(name)
      return [] if data.nil? || data['m'].blank?
      d = data['m'].split('<')
      name = d[0].strip
      email = d[1].gsub('>','').strip
      [{
        uuid: email,
        name: name,
        email: email
      }]
    end

    def maintainer_url(maintainer)
      "https://pkg.adelielinux.org/current/-/search?maintainer=#{maintainer.name}"
    end
  end
end

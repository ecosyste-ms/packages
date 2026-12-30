# frozen_string_literal: true

module Ecosystem
  class Cocoapods < Base
    def registry_url(package, _version = nil)
      "#{@registry_url}/pods/#{package.name}"
    end

    # Resolve subspec names to the root pod; return nil for names without a slash.
    def self.normalized_package_name(name)
      name.partition('/').first if name.include?('/')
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
      "https://cocoadocs.org/docsets/#{package.name}/#{version}"
    end

    def install_command(package, _version = nil)
      "pod try #{package.name}"
    end

    def all_package_names
      body = get_raw_no_exception("https://cdn.cocoapods.org/all_pods.txt")
      return [] if body.blank? || body.lstrip.start_with?('<', '{', '[')

      body.dup.force_encoding(Encoding::UTF_8).split("\n")
    rescue
      []
    end

    def check_status(package)
      pkg = fetch_package_metadata(package.name)
      return nil if pkg.is_a?(Hash) && pkg["name"].present?

      names = all_package_names
      return false if names.empty? || names.include?(package.name)

      'removed'
    end

    def recently_updated_package_names
      u = "https://github.com/CocoaPods/Specs/commits/master.atom"
      titles = feed_titles(u)
      titles.map { |t| t.split(" ")[1] }.uniq
    rescue
      []
    end

    def fetch_package_metadata_uncached(name)
      digest = Digest::MD5.hexdigest(name)
      chars = digest[0..2].split('')
      versions_lists = get_raw("https://cdn.cocoapods.org/all_pods_versions_#{chars.join('_')}.txt").dup.force_encoding(Encoding::UTF_8)
      lines = versions_lists.split("\n")

      pkg = lines.find do |line|
        line.split('/').first == name
      end
      return false if pkg.nil?
      versions = pkg.split('/')[1..-1]
      latest_version = versions.last

      json = get_json("https://cdn.cocoapods.org/Specs/#{chars.join('/')}/#{CGI.escape(name)}/#{latest_version}/#{CGI.escape(name)}.podspec.json")      

      json["version_numbers"] = versions
      return json
    rescue
      false
    end

    def map_package_metadata(package)
      return false unless package
      return false if package["name"].blank?
      {
        name: package["name"],
        description: package["summary"],
        homepage: package["homepage"],
        licenses: parse_license(package["license"]),
        repository_url: repo_fallback(package.dig("source", "git"), package["homepage"]),
        versions: package["version_numbers"]
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      json = get_json("https://repos.ecosyste.ms/api/v1/repositories/lookup?url=#{pkg_metadata[:repository_url]}")
      tags_json = get_json(json['tags_url']) if json && json['tags_url']
      tags_json ||= []
      pkg_metadata.fetch(:versions, []).map do |v|
        tag = tags_json.find { |t| t['name'] == v } || {}
        if tag
          {
            number: v,
            published_at: tag['published_at'],
            metadata: {
              sha: tag['sha'],
              download_url: tag['download_url']
            }
          }
        else 
          {
            number: v
          }
        end
      end
    rescue
      []
    end

    def dependencies_metadata(name, version, _package)
      digest = Digest::MD5.hexdigest(name)
      chars = digest[0..2].split('')
      spec = dependency_json("https://cdn.cocoapods.org/Specs/#{chars.join('/')}/#{CGI.escape(name)}/#{version}/#{CGI.escape(name)}.podspec.json")
      return [] unless spec
      raise DependenciesUnavailable, "Invalid podspec for #{name} #{version}" unless spec['name'].is_a?(String) && spec['name'].present?

      default_dependencies(spec)
    end

    def default_dependencies(root)
      name = root.fetch('name')
      pending = [name]
      visited = Set.new
      dependencies = []
      until pending.empty?
        path = pending.shift
        next unless visited.add?(path)

        chain = subspec_chain(root, path)
        next unless chain

        spec = chain.last
        defaults = Array(spec['default_subspecs'] || spec['default_subspec'])
        defaults = library_subspecs(spec).pluck('name') if defaults.empty?
        unless defaults.first == 'none'
          defaults.each { |child| pending << "#{path}/#{child}" if child.is_a?(String) && child.present? }
        end

        chain.flat_map { |parent| declared_dependencies(parent) }.each do |pod, requirements|
          if pod.partition('/').first == name
            pending << pod
          else
            dependencies << [pod, requirements]
          end
        end
      end
      map_dependencies(dependencies.uniq, 'runtime')
    end

    # Nested subspecs inherit parent dependencies without selecting siblings.
    def subspec_chain(root, path)
      chain = [root]
      path.split('/', -1).drop(1).each do |part|
        return if part.empty?
        child = library_subspecs(chain.last).find { |spec| spec['name'] == part }
        return unless child
        chain << child
      end
      chain
    end

    def library_subspecs(spec)
      Array(spec['subspecs']).select { |child| child.is_a?(Hash) && child['test_type'].nil? }
    end

    def declared_dependencies(spec)
      platforms = spec.values_at('ios', 'osx', 'tvos', 'watchos', 'visionos')
      [spec, *platforms].grep(Hash).flat_map do |source|
        next [] unless source['dependencies'].is_a?(Hash)

        source['dependencies'].filter_map do |pod, requirements|
          next unless pod.is_a?(String) && pod.present?
          values = Array(requirements)
          [pod, values] if values.all?(String)
        end
      end
    end

    def map_dependencies(deps, kind)
      deps.map do |k,v|
        {
          package_name: k,
          requirements: v.join(' ').presence || '*',
          kind: kind,
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def parse_license(package_license)
      package_license.is_a?(Hash) ? package_license["type"] : package_license
    end

    def maintainers_metadata(name)
      json = get_json("https://trunk.cocoapods.org/api/v1/pods/#{name}")
      json['owners'].map do |user|
        {
          uuid: user["email"],
          email: user["email"],
          name: user["name"],
        }
      end
    rescue StandardError
      []
    end
  end
end

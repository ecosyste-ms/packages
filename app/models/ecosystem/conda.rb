# frozen_string_literal: true

module Ecosystem
  class Conda < Base

    def sync_in_batches?
      true
    end

    def registry_url(package, version = nil)
      "https://anaconda.org/#{@registry.metadata['kind']}/#{package.name}"
    end

    def download_url(package, version)
      return nil unless version.present?
      version.metadata["download_url"]
    end

    def install_command(package, version = nil)
      "conda install -c #{@registry.metadata['kind']} #{package.name}#{"=#{version}" if version}"
    end

    def check_status(package)
      begin
        return if index.channel.key?(package.name)
      rescue StandardError => error
        Rails.logger.warn("Conda channel unavailable for #{@registry.name}: #{error.message}")
      end

      url = registry_url(package)
      response = Faraday.get(url)
      return "removed" if [302, 404].include?(response.status)
    end

    def all_package_names
      index.names
    end

    def index
      @index ||= Index.new(@registry) { |url, headers| request(url, headers: headers) }
    end

    def prepare_batch_sync
      index.channel
    end

    def prepare_package_batch(names)
      index.prepare(names)
    end

    def sync_recent_packages_incrementally?
      true
    end

    def recently_updated_package_names_limit
      nil
    end

    def recently_updated_package_names
      index.changes
    end

    def sync_recently_updated_packages_async(period: 15.minutes)
      names = recently_updated_package_names
      data = index.snapshot.to_msgpack
      digest = Digest::SHA256.hexdigest(data)
      size = @registry.metadata['key'] == 'CondaForge' ? 50 : [names.size, 1].max
      names.each_slice(size) do |batch|
        raise 'Conda sync was not queued' unless SyncCondaPackagesWorker.perform_async(@registry.id, batch, digest)
      end
      index.checkpoint(data)
    end

    def fetch_package_metadata_uncached(name)
      index.for_package(name)
    end

    def map_package_metadata(pkg_metadata)
      return false if pkg_metadata.blank? || pkg_metadata["name"].blank?
      h = {
        name: pkg_metadata["name"],
        description: pkg_metadata["description"],
        homepage: pkg_metadata["homepage"],
        licenses: pkg_metadata["licenses"],
        repository_url: repo_fallback(pkg_metadata["repository_url"], pkg_metadata["homepage"]),
        versions: pkg_metadata['versions'],
        downloads_period: 'total'
      }

      dl = downloads(pkg_metadata["name"])
      h[:downloads] = dl if dl.present?
      h
    end

    def downloads(name)
      get_json("https://api.anaconda.org/package/#{@registry.metadata['kind']}/#{name}")["ndownloads"]
    rescue
      nil
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      @builds = pkg_metadata[:versions].index_by { |v| v.fetch('number') }
      @builds.values.map do |v|
        {
          number: v['number'],
          integrity: ("sha256-#{v['sha256']}" if v['sha256'].present?),
          published_at: v["published_at"],
          licenses: v['original_license'],
          metadata: {
            arch: v["arch"],
            download_url: v["download_url"]
          }
        }
      end
    end

    def update_existing_versions(package, versions)
      return if package.previously_new_record?

      versions.sort_by { |v| v.fetch(:number) }.each_slice(200) do |batch|
        refresh_versions(package, batch.index_by { |v| v.fetch(:number) })
      end
    end

    def refresh_versions(package, attrs)
      missing = []
      obsolete = []
      Version.transaction do
        package.versions.where(number: attrs.keys).order(:id).lock.preload(:dependencies).each do |version|
          build = attrs.fetch(version.number)
          version.licenses = build[:licenses] if build[:licenses].present?
          archive = build.fetch(:metadata).stringify_keys
          metadata = version.metadata || {}
          if build[:integrity] || metadata['download_url'] != archive['download_url']
            version.integrity = build[:integrity]
          end
          published = build[:published_at] && Time.parse(build[:published_at])
          stored = version.registry_published_at
          version.published_at = published if published && (!stored || stored.year == 1970 || published < stored)
          version.metadata = metadata.merge(archive)
          version.save! if version.changed?
          additions, removals = dependency_changes(version, @builds.fetch(version.number))
          missing.concat(additions)
          obsolete.concat(removals)
        end
        Dependency.where(id: obsolete).delete_all if obsolete.any?
        missing.each_slice(100) { |rows| Dependency.insert_all!(rows) }
      end
    end

    def dependency_changes(version, build)
      desired = build_dependencies(build)
      fields = %i[package_name requirements kind ecosystem]
      existing = version.dependencies.group_by { |dep| dep.values_at(*fields) }
      missing = desired.reject { |dep| existing[dep.values_at(*fields)]&.pop }
      [missing.map { |dep| dep.merge(version_id: version.id) }, existing.values.flatten.map(&:id)]
    end

    def dependencies_metadata(name, version, package)
      build_dependencies(package[:versions].find { |v| v['number'] == version })
    end

    def build_dependencies(version)
      version['dependencies'].map do |dep|
        name, requirements = dep.split(' ', 2)
        {
          package_name: name,
          requirements: requirements,
          kind: 'runtime',
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end
  end
end

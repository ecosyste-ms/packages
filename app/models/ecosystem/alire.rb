# frozen_string_literal: true

require "open3"

module Ecosystem
  class Alire < Base
    INDEX_URL = "https://github.com/alire-project/alire-index.git"
    FETCH_STALL_SECONDS = 30

    def registry_url(package, _version = nil)
      "#{@registry_url}/crates/#{package.name}"
    end

    def install_command(package, version = nil)
      "alr with #{package.name}" + (version ? "=#{version}" : "")
    end

    def download_url(_package, version = nil)
      origin = version&.metadata&.dig("origin")
      origin["url"] if origin && !origin["commit"] && origin["url"]&.start_with?("https://", "http://")
    end

    def version_scheme
      "semver"
    end

    def all_package_names
      package_names(git("ls-tree", "-r", "--name-only", revision, "--", "index"))
    end

    def recently_updated_package_names
      @revision = @last_fetched_key = nil
      @revision = load_index(refresh: true)
      return all_package_names | @registry.existing_package_names unless commit_available?(@cursor)

      package_names(git("diff", "--name-only", "--no-renames", @cursor, @revision, "--", "index"))
    end

    def sync_recent_packages_incrementally?
      true
    end

    def sync_recently_updated_packages_async(period: 15.minutes)
      changed = recently_updated_package_names
      with_index_lock do
        metadata = @registry.metadata.to_h
        names = changed | Array(metadata["alire_pending"])
        next if @revision == @cursor && names.empty?

        pending = enqueue_changes(names, period)
        metadata = metadata.except("alire_pending").merge("alire_revision" => @revision)
        metadata["alire_pending"] = pending if pending.any?
        @registry.update!(metadata: metadata)
      end
      @cursor = @revision
    end

    def with_package_sync_lock(_metadata, &block)
      with_index_lock(&block)
    end

    def after_package_sync(&block)
      ActiveRecord.after_all_transactions_commit(&block)
    end

    # The status is written under the index lock, so Package#check_status only updates last_synced_at.
    def check_status(package)
      data = fetch_package_metadata(package.name)
      with_index_lock { package.reload.update(status: data ? "active" : "removed") }
      false
    end

    def handle_missing_package(name)
      @registry.packages.find_by(name: name)&.check_status
      false
    end

    def fetch_package_metadata_uncached(name)
      return unless name.match?(/\A[a-z][a-z0-9_]+\z/)

      paths = git("ls-tree", "-r", "--name-only", revision, "--", "index/#{name.first(2)}/#{name}")
      manifests = paths.lines(chomp: true).grep(/\.toml\z/).map do |path|
        manifest = TomlRB.parse(git("show", "#{revision}:#{path}"))
        valid = if path.end_with?("-external.toml")
                  manifest["external"].present? && !manifest.key?("version")
                else
                  manifest["version"].present? && manifest["origin"].present?
                end
        raise "Invalid Alire manifest: #{path}" unless valid && manifest["name"] == name

        manifest
      end
      return if manifests.empty?

      releases, external = manifests.partition { |manifest| manifest["version"] }
      latest = releases.max { |a, b| Vers.compare_with_scheme(a["version"], b["version"], version_scheme) }
      {
        package: latest || external.first,
        external: external.first&.fetch("external"),
        versions: releases.index_by { |release| release["version"] }
      }
    end

    def map_package_metadata(data)
      return false unless data

      package = data[:package]
      url = package.dig("origin", "url")
      {
        name: package.fetch("name"),
        description: package["description"],
        licenses: package["licenses"],
        keywords_array: package["tags"],
        homepage: package["website"],
        repository_url: (url.delete_prefix("git+").delete_suffix(".git") if url&.start_with?("git+")),
        metadata: { "external" => data[:external] }.compact,
        versions: data[:versions]
      }
    end

    def maintainers_metadata(name)
      logins = fetch_package_metadata(name)&.dig(:package, "maintainers-logins")
      return if logins.nil?

      Array(logins).map do |login|
        { uuid: login, login: login, url: "https://github.com/#{login}" }
      end
    end

    def sync_empty_maintainers?
      true
    end

    def sync_maintainers_inline?
      true
    end

    def versions_metadata(package, _existing_version_numbers = [])
      package[:versions].map do |number, release|
        {
          number: number,
          licenses: release["licenses"],
          integrity: release.dig("origin", "hashes")&.first&.sub(":", "-")&.downcase,
          metadata: release.slice("origin", "depends-on")
        }
      end
    end

    def dependencies_metadata(_name, version, package)
      dependencies(package[:versions].fetch(version))
    end

    def update_existing_versions(package, versions_metadata)
      releases = versions_metadata.index_by { |release| release[:number] }
      package.versions.includes(:dependencies).find_each do |version|
        release = releases[version.number]
        unless release
          version.update!(status: "removed") unless version.status == "removed"
          next
        end

        version.assign_attributes(release)
        version.status = nil if version.status == "removed"
        version.save! if version.changed?

        rows = dependencies(release[:metadata])
        version.dependencies.each do |dep|
          dep.delete unless rows.delete(dep.attributes.symbolize_keys.slice(:package_name, :requirements, :kind, :ecosystem))
        end
        version.dependencies.insert_all(rows) if rows.any?
      end
    end

    private

    def enqueue_changes(names, period)
      return [] if names.empty?

      jobs = names.map { |name| [@registry.id, name, true] }
      budget = @registry.sync_budget(period)
      ids = if budget && names.size > budget
              start = Time.now.to_f
              times = names.each_index.map { |i| start + i / @registry.rate_limit.to_f }
              SyncPackageWorker.perform_bulk(jobs, at: times)
            else
              SyncPackageWorker.perform_bulk(jobs)
            end
      raise "Incomplete Alire enqueue" unless ids.is_a?(Array) && ids.size == jobs.size

      # A worker holding the unique lock may already have read the previous revision.
      names.zip(ids).filter_map { |name, id| name unless id }
    end

    def with_index_lock
      @registry.with_lock do
        raise Registry::ConcurrentPackageSync, "Alire index changed" if @cursor != @registry.metadata.to_h["alire_revision"]

        yield
      end
    end

    def dependencies(release)
      Array(release["depends-on"]).flat_map do |table|
        table.filter_map do |name, requirement|
          next unless requirement.is_a?(String)

          { package_name: name, requirements: requirement, kind: "runtime", ecosystem: "alire" }
        end
      end.uniq
    end

    def package_names(paths)
      paths.lines.filter_map { |path| path[%r{\Aindex/[^/]+/([^/]+)/[^/]+\.toml$}, 1] }.uniq
    end

    def index_dir
      Rails.root.join("tmp", "cache", "ecosystems", "alire.git")
    end

    def revision
      @revision ||= load_index
    end

    def load_index(refresh: false)
      @cursor = @registry.with_lock { @registry.metadata.to_h["alire_revision"] }
      FileUtils.mkdir_p(index_dir)
      File.open(index_dir.join("sync.lock"), "w") do |lock|
        lock.flock(File::LOCK_EX)
        git("init", "--bare", "--quiet") unless index_dir.join("HEAD").file?
        if refresh || (@cursor ? !commit_available?(@cursor) : !index_dir.join("refs/heads/index").file?)
          git("-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=#{FETCH_STALL_SECONDS}",
              "fetch", "--quiet", "--no-tags", INDEX_URL, "+HEAD:refs/heads/index")
        end
        return @cursor if !refresh && @cursor&.match?(/\A[0-9a-f]{40}\z/)

        git("rev-parse", "--verify", "refs/heads/index").strip
      end
    end

    def commit_available?(sha)
      sha&.match?(/\A[0-9a-f]{40}\z/) &&
        system("git", "-C", index_dir.to_s, "cat-file", "-e", "#{sha}^{commit}", err: File::NULL)
    end

    def git(*args)
      output, error, status = Open3.capture3("git", "-C", index_dir.to_s, *args)
      raise "Alire index unavailable: #{error}" unless status.success?

      output
    end
  end
end

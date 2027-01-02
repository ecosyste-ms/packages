# frozen_string_literal: true

module Ecosystem
  # Use only the root manifest. Uploader-specific and development manifests are separate.
  class Luarocks < Base
    ROCKSPECS_PER_SYNC = 25
    ROCKSPEC_ATTEMPTS = 3
    # One day of polls. Other jobs make attempts too, so the first one must also be a day old.
    UNAVAILABLE_ATTEMPTS = 96
    MAX_INDEXED_BYTES = 1_000
    MAX_DEPENDENCIES = 1_000
    MAX_SAVED_BYTES = 256.kilobytes
    DEPENDENCY_KINDS = { "dependencies" => "runtime", "build_dependencies" => "build", "test_dependencies" => "test" }.freeze

    # LuaRocks core/vers.lua orders the numeric revision separately from the upstream version.
    DELTAS = { "dev" => 120_000_000, "scm" => 110_000_000, "cvs" => 100_000_000,
               "rc" => -1000, "pre" => -10_000, "beta" => -100_000, "alpha" => -1_000_000 }.freeze

    def self.version_parts(number)
      revision = number[/-([0-9]+)\z/, 1]
      main = revision ? number.delete_suffix("-#{revision}") : number
      return [[0], revision&.to_i] if main.start_with?("@")

      parts = []
      index = 0
      main.scan(/[a-zA-Z]+|\d+/).each do |token|
        if token.match?(/\A\d/)
          parts[index] = parts[index] ? parts[index] + token.to_i / 100_000.0 : token.to_i
          index += 1
        else
          parts[index] = DELTAS.fetch(token) { token.ord / 1000.0 }
        end
      end
      [parts, revision&.to_i]
    end

    def self.compare_versions(left, right)
      a, ar = version_parts(left)
      b, br = version_parts(right)
      [a.size, b.size].max.times do |i|
        comparison = (a[i] || 0) <=> (b[i] || 0)
        return comparison unless comparison.zero?
      end
      return ar <=> br if ar && br && ar != br

      left <=> right
    end

    def registry_url(package, version = nil)
      return "#{@registry_url}/#{package.name}-#{version}.rockspec" if version

      "#{@registry_url}/search?q=#{ERB::Util.url_encode(package.name)}"
    end

    def install_command(package, version = nil)
      "luarocks install #{package.name}" + (version ? " #{version}" : "")
    end

    def download_url(package, version = nil)
      arch = (%w[src all] & Array(version&.metadata&.dig("architectures"))).first
      "#{@registry_url}/#{package.name}-#{version}.#{arch}.rock" if arch
    end

    def snapshot(previous = nil)
      headers = {}
      headers["If-Modified-Since"] = previous[:modified] if previous&.dig(:modified)
      response = request("#{@registry_url}/manifest.json", headers: headers)
      return previous if response.status == 304 && previous
      raise "LuaRocks manifest unavailable (HTTP #{response.status})" unless response.status == 200
      raise "Invalid LuaRocks manifest size" if response.body.bytesize > 8.megabytes

      document = JSON.parse(response.body)
      index = document["repository"] if document.is_a?(Hash)
      raise "Invalid LuaRocks manifest" unless index.is_a?(Hash)

      index.each do |name, versions|
        raise "Invalid LuaRocks package" unless versions.is_a?(Hash) && versions.any?

        versions.each do |number, artifacts|
          valid = artifacts.is_a?(Array) && artifacts.all? do |artifact|
            artifact.is_a?(Hash) && artifact["arch"].is_a?(String) && artifact["arch"].match?(/\A[\w.-]+\z/)
          end
          raise "Invalid LuaRocks release" unless valid && artifacts.any? { |a| a["arch"] == "rockspec" }

          versions[number] = artifacts.map { |a| a["arch"] }.uniq.sort
        end
        index[name] = versions.select { |number, _| number.scrub.match?(/\A[a-zA-Z0-9@][\w.@-]{0,254}\z/) }.sort.to_h
      end
      # Skip unexpected names and versions so that the rest can still be imported.
      index.select! { |name, versions| name.scrub.match?(/\A[a-zA-Z0-9][\w.-]{0,254}\z/) && versions.any? }
      raise "Invalid LuaRocks manifest" if index.empty?

      revision = Digest::SHA256.hexdigest(JSON.generate(index.sort))
      data = { index: index, revision: revision, modified: response.headers["Last-Modified"] }
      Rails.cache.write("luarocks/#{revision}", data, expires_in: 1.day)
      data
    rescue JSON::ParserError
      raise "Invalid LuaRocks manifest"
    end

    def state
      @registry.metadata.to_h.fetch("luarocks", {})
    end

    def package_index
      @index ||= begin
        @revision = state["revision"]
        data = (@revision && Rails.cache.read("luarocks/#{@revision}")) || snapshot
        raise Registry::ConcurrentPackageSync, "LuaRocks manifest changed" if @revision && @revision != data[:revision]

        data[:index]
      end
    end

    def all_package_names
      package_index.keys
    end

    def recently_updated_package_names
      @last_fetched_key = nil
      @registry.reload
      @cursor = state
      previous = @cursor["revision"] && Rails.cache.read("luarocks/#{@cursor['revision']}")
      data = snapshot(previous)
      @index = data[:index]
      @revision = data[:revision]
      # Every poll saves the pending names. If they are gone, compare with the saved versions to find lost work.
      intact = REDIS.exists?(pending_names_key)
      return [] if intact && @cursor["revision"] == @revision

      before = intact && previous ? previous[:index] : stored_index
      (before.keys | @index.keys).select { |name| before[name] != @index[name] }
    end

    def stored_index
      entries = @registry.packages.active.pluck(:id, :name).to_h
      index = entries.values.index_with { {} }
      @registry.versions.active.where(package_id: entries.keys).pluck(:package_id, :number, Arel.sql("metadata->'architectures'")).each do |id, version, arches|
        index[entries.fetch(id)][version] = arches
      end
      index
    end

    def sync_recent_packages_incrementally?
      true
    end

    def sync_recently_updated_packages_async(period: 15.minutes)
      changed = recently_updated_package_names
      @registry.with_lock do
        raise Registry::ConcurrentPackageSync, "LuaRocks poll advanced" unless @cursor == state

        # Rotate independently of last_synced_at, which status checks also update.
        refresh = @registry.packages.active.where("name > ?", state["after"].to_s).order(:name).limit(3).pluck(:name)
        tracked = REDIS.hgetall(pending_versions_key)
        delisted = tracked.keys - @index.keys
        REDIS.hdel(pending_versions_key, delisted) if delisted.any?
        unfinished = tracked.select { |_, versions| JSON.parse(versions).any? { |_, (attempts)| !failed?(attempts) } }.keys
        names = changed | JSON.parse(REDIS.get(pending_names_key) || "[]") | unfinished | refresh
        # A package with pending versions reads only those, so add the saved ones when it is its turn.
        (refresh & @index.keys).each do |name|
          saved = @registry.packages.find_by!(name: name).versions.active.pluck(:number) & @index[name].keys
          refreshes = saved.to_h { |number| [number, [[0, 0], @index[name][number]]] }
          record_remaining(name, pending_versions(name).merge(refreshes) { |_, pending, _| pending })
        end
        REDIS.set(pending_names_key, enqueue(names, period).to_json)
        next_state = { "revision" => @revision, "after" => refresh.last }
        @registry.update!(metadata: @registry.metadata.to_h.merge("luarocks" => next_state))
      end
    end

    def enqueue(names, period)
      return [] if names.empty?

      jobs = names.map { |name| [@registry.id, name, true] }
      budget = @registry.sync_budget(period)
      ids = if budget && names.size > budget
              now = Time.now.to_f
              SyncPackageWorker.perform_bulk(jobs, at: names.each_index.map { |i| now + i / @registry.rate_limit.to_f })
            else
              SyncPackageWorker.perform_bulk(jobs)
            end
      raise "Incomplete LuaRocks enqueue" unless ids.is_a?(Array) && ids.size == names.size

      names.zip(ids).filter_map { |name, id| name unless id }
    end

    def pending_names_key
      "luarocks:pending_names:#{@registry.id}"
    end

    def pending_versions_key
      "luarocks:pending_versions:#{@registry.id}"
    end

    def failed?((unreadable, unavailable, since))
      unreadable >= ROCKSPEC_ATTEMPTS || (unavailable >= UNAVAILABLE_ATTEMPTS && since <= 1.day.ago.to_i)
    end

    # Unreadable and unavailable attempts, time of the first unavailable one, and manifest entry by version. Versions at a limit stay here until their entry changes.
    def pending_versions(name)
      JSON.parse(REDIS.hget(pending_versions_key, name) || "{}")
    end

    def with_index_lock
      @registry.with_lock do
        raise Registry::ConcurrentPackageSync, "LuaRocks manifest changed" if @revision != state["revision"]

        yield
      end
    end

    def check_status(package)
      present = package_index.key?(package.name)
      with_index_lock { package.reload.update!(status: present ? "active" : "removed") }
      false
    end

    def handle_missing_package(name)
      @last_fetched_key = nil
      # A queued addition may run before the poll commits, even for a name with no local row.
      unless package_index.key?(name)
        with_index_lock do
          @registry.packages.find_by(name: name)&.update!(status: "removed", last_synced_at: Time.current)
        end
      end
      false
    end

    def with_package_sync_lock(data)
      name = data[:name]
      with_index_lock do
        observed = @registry.packages.where(name: name).pick(:updated_at)
        raise Registry::ConcurrentPackageSync, "LuaRocks package changed" if observed != data[:versions][:observed]

        package = yield
        package.update_column(:versions_updated_at, Time.current)
        record_remaining(name, data[:versions][:remaining])
        package
      end
    ensure
      @last_fetched_key = nil
    end

    def record_remaining(name, versions)
      if versions.any?
        REDIS.hset(pending_versions_key, name, versions.to_json)
      else
        REDIS.hdel(pending_versions_key, name)
      end
    end

    def after_package_sync(&block)
      ActiveRecord.after_all_transactions_commit(&block)
    end

    def fetch_package_metadata_uncached(name)
      entries = package_index[name]
      return unless entries

      package = @registry.packages.find_by(name: name)
      stored = package ? package.versions.active.pluck(:number, Arel.sql("metadata->'architectures'")).to_h.slice(*entries.keys) : {}
      tracked = pending_versions(name).select { |number, (_, entry)| entry == entries[number] }
      attempts = Hash.new([0, 0]).merge(tracked.transform_values(&:first))
      pending = attempts.keys.reject { |number| failed?(attempts[number]) }
      changes = entries.keys.select { |number| stored[number] != entries[number] }
      numbers = (changes - attempts.keys).sort { |a, b| self.class.compare_versions(b, a) } + pending
      numbers = (entries.keys - attempts.keys).sort { |a, b| self.class.compare_versions(b, a) } if numbers.empty?
      releases = {}
      deadline = 1.minute.from_now
      [ROCKSPECS_PER_SYNC, numbers.size].min.times do
        break if Time.current >= deadline

        number = numbers.shift
        rock = rockspec(name, number)
        unreadable, unavailable, since = attempts[number]
        attempts.delete(number)
        if rock
          releases[number] = rock.merge("architectures" => entries.fetch(number))
        elsif stored[number] != entries[number]
          # Saved versions keep their data and wait for the next refresh.
          attempts[number] = rock.nil? ? [unreadable + 1, unavailable, since] : [unreadable, unavailable + 1, since || Time.current.to_i]
        end
      end
      remaining = (numbers | attempts.keys).to_h { |number| [number, [attempts[number], entries[number]]] }
      known = stored.keys | releases.keys
      if package.nil? && known.empty?
        with_index_lock do
          record_remaining(name, remaining) unless @registry.packages.exists?(name: name)
        end
        return
      end

      stable = known.reject { |number| self.class.prerelease?(number) }
      latest = (stable.presence || known).max { |a, b| self.class.compare_versions(a, b) }
      metadata = releases[latest] || (latest && package.versions.find_by!(number: latest).metadata)
      { name: name, latest: metadata, versions: { releases: releases, remaining: remaining, observed: package&.updated_at } }
    end

    def self.prerelease?(number)
      number.scan(/[a-zA-Z]+/).any? { |tag| DELTAS.key?(tag) }
    end

    # Returns nil for a missing or unreadable rockspec, false for any other answer or none.
    def rockspec(name, number)
      response = request("#{@registry_url}/#{name}-#{number}.rockspec")
      return if [404, 410].include?(response.status)
      return false unless response.status == 200

      rock = Rockspec.new(response.body).parse
      return unless rock && rock["package"].to_s.casecmp?(name) && rock["version"].to_s.casecmp?(number)
      return unless rock["source"].is_a?(Hash) && rock["source"]["url"].is_a?(String)
      return if rock.key?("description") && !rock["description"].is_a?(Hash)

      rows = dependencies(rock)
      return unless rows

      rock["description"] = rock["description"].to_h.slice("summary", "detailed", "license", "homepage", "labels", "issues_url")
      return unless rock["description"].except("labels").values.all?(String)
      labels = rock["description"].fetch("labels", [])
      return unless labels.is_a?(Array) && labels.all?(String)

      # PostgreSQL cannot save values that are too long for its indexes.
      indexed = [rock["source"]["url"], rock["description"]["homepage"], *labels, *rows.pluck(:package_name)]
      return if indexed.compact.any? { |value| value.bytesize > MAX_INDEXED_BYTES }

      rock["source"] = rock["source"].slice("url", "tag", "branch", "dir", "file", "md5", "platforms")
      return if JSON.generate(rock).bytesize > MAX_SAVED_BYTES

      rock
    rescue Faraday::Error
      false
    end

    def map_package_metadata(data)
      return false unless data
      return data.except(:latest) unless data[:latest]

      description = data[:latest].fetch("description")
      url = data[:latest].dig("source", "url").delete_prefix("git+")
      {
        name: data[:name], description: description["summary"] || description["detailed"],
        licenses: description["license"], homepage: description["homepage"], keywords_array: description["labels"],
        repository_url: find_repository_url([url, description["homepage"]]),
        versions: data[:versions]
      }
    end

    def versions_metadata(data, _existing = [])
      data[:versions][:releases].map do |number, rock|
        { number: number, licenses: rock.dig("description", "license"), metadata: rock }
      end
    end

    def dependencies_metadata(_name, number, data)
      dependencies(data[:versions][:releases][number].to_h)
    end

    def dependencies(rock)
      total = 0
      DEPENDENCY_KINDS.flat_map do |field, kind|
        list = rock.fetch(field, [])
        if list.is_a?(Hash)
          list = list.except("platforms")
          return unless list.keys.all? { |key| key.match?(/\A\d+\z/) }

          list = list.values
        end
        return unless list.is_a?(Array) && (total += list.size) <= MAX_DEPENDENCIES

        list.filter_map do |spec|
          match = spec.is_a?(String) && spec.match(%r{\A\s*((?:[\w.-]+/)?[a-zA-Z0-9][\w.-]*)\s*([^/]*)\z})
          return unless match
          next if match[1].casecmp?("lua")

          { package_name: match[1].downcase, requirements: match[2].strip.presence || "*", kind: kind, ecosystem: "luarocks" }
        end
      end.uniq
    end

    def update_existing_versions(package, versions)
      releases = versions.index_by { |release| release[:number] }
      listed = package_index.fetch(package.name)
      package.versions.active.where.not(number: listed.keys).update_all(status: "removed", updated_at: Time.current)
      package.versions.where(number: releases.keys).includes(:dependencies).find_each do |version|
        release = releases.fetch(version.number)

        version.assign_attributes(release)
        version.status = nil if version.status == "removed"
        version.save! if version.changed?
        rows = dependencies(release[:metadata]).to_set
        obsolete = version.dependencies.reject do |dep|
          rows.delete?(dep.attributes.symbolize_keys.slice(:package_name, :requirements, :kind, :ecosystem))
        end
        version.dependencies.where(id: obsolete.map(&:id)).delete_all if obsolete.any?
        version.dependencies.insert_all(rows.to_a) if rows.any?
      end
    end
  end
end

# frozen_string_literal: true

require 'msgpack'
require 'tempfile'
require 'zlib'

module Ecosystem
  class Conda
    class Index
      MAIN = %w[linux-64 noarch osx-64 osx-arm64 win-64 linux-aarch64 linux-ppc64le
                linux-s390x linux-32 linux-armv6l linux-armv7l win-32 win-arm64 zos-z].freeze
      FORGE = (MAIN + %w[emscripten-wasm32 freebsd-64 linux-ppc64 linux-riscv64 wasi-wasm32]).freeze
      BULK_THRESHOLD = 500
      MAX_MSGPACK_BYTES = 64.megabytes

      def initialize(registry, &request)
        @request = request
        @registry = registry
        @forge = { 'Main' => false, 'CondaForge' => true }.fetch(registry.metadata.fetch('key'))
        @root = @forge ? 'https://conda.anaconda.org/conda-forge' : 'https://repo.anaconda.com/pkgs/main'
        @platforms = @forge ? FORGE : MAIN
        @platform_order = @platforms.each_with_index.to_h
      end

      def fetch(path, etag = nil)
        headers = etag ? { 'If-None-Match' => etag } : {}
        response = @request.call("#{@root}/#{path}", headers)
        return response if response.success? || (etag && response.status == 304)

        raise "Conda #{path} returned HTTP #{response.status}"
      end

      def decompress(body)
        Tempfile.create('conda', binmode: true) do |file|
          file.write(body)
          file.close
          result = IO.popen(['zstd', '-dc', file.path], 'rb') { |io| yield io }
          raise 'Invalid compressed Conda metadata' unless $?.success?

          result
        end
      end

      def unpack(body)
        decompress(body) do |io|
          data = io.read(MAX_MSGPACK_BYTES + 1).to_s
          raise 'Conda metadata is too large' if data.bytesize > MAX_MSGPACK_BYTES

          MessagePack.unpack(data)
        end
      end

      def channel
        @channel ||= load_channel
      end

      def load_channel
        key = "#{snapshot_key}:channel"
        cached = REDIS.get(key) if @registry.persisted?
        return MessagePack.unpack(Zlib.inflate(cached)) if cached

        data = Oj.load(fetch('channeldata.json').body, mode: :strict).fetch('packages')
        raise 'Invalid Conda channel' unless data.is_a?(Hash) && data.any?

        data.transform_values! { |fields| fields.slice('description', 'home', 'license', 'dev_url', 'subdirs') }
        REDIS.set(key, Zlib.deflate(data.to_msgpack, Zlib::BEST_SPEED), ex: 10.minutes.to_i) if @registry.persisted?
        data
      end

      def names
        @forge ? shards.values.flat_map(&:keys).uniq : channel.keys
      end

      def snapshot_key
        "conda:index:#{@registry.id}"
      end

      def previous
        @previous ||= REDIS.get(snapshot_key)&.then do |data|
          @previous_digest = Digest::SHA256.hexdigest(data)
          MessagePack.unpack(data)
        end || {}
      end

      def snapshot
        @snapshot ||= @platforms.to_h do |arch|
          etag, records = previous[arch]
          file = @forge ? 'repodata_shards.msgpack.zst' : 'repodata.json.zst'
          response = fetch("#{arch}/#{file}", etag)
          if response.status == 304
            [arch, [etag, records]]
          else
            data = @forge ? shard_index(response.body, arch) : fingerprints(response.body)
            [arch, [response.headers['etag'], data]]
          end
        end
      end

      def shard_index(body, arch)
        index = unpack(body)
        info = index.fetch('info')
        raise "Unexpected Conda shard location for #{arch}" unless info.fetch('subdir') == arch &&
          info['shards_base_url'].blank? && info['base_url'].blank?

        records = index.fetch('shards')
        raise "Invalid shard index for #{arch}" unless records.is_a?(Hash) &&
          records.values.all? { |digest| digest.is_a?(String) && digest.bytesize == 32 }

        records
      end

      def fingerprints(body)
        hashes = {}
        each_build(body) do |file, record|
          digest = hashes[record.fetch('name')] ||= Digest::SHA256.new
          digest << [file, record['sha256'], record['depends'], record['timestamp'], record['build_number'], record['license']].to_msgpack
        end
        hashes.transform_values(&:digest)
      end

      def changes
        current = snapshot
        if previous.empty?
          Rails.logger.warn("Missing Conda checkpoint for #{@registry.name}, recording a baseline")
          return []
        end

        current.flat_map do |arch, (_, records)|
          old = previous.dig(arch, 1) || {}
          (records.keys | old.keys).select { |name| records[name] != old[name] }
        end.uniq.select { |name| current.any? { |_, (_, records)| records.key?(name) } }
      end

      def checkpoint(data)
        REDIS.set(snapshot_key, data)
        @previous = @snapshot = @shards = @bulk = @channel = nil
      end

      def prepare_changes(names, digest)
        records = previous
        # A job can start before the scheduler saves its checkpoint.
        return prepare(names) unless records.any? && digest == @previous_digest

        @snapshot = records
        platforms = @platforms.select { |arch| names.any? { |name| records.fetch(arch).last.key?(name) } }
        prepare(names, platforms: platforms)
      end

      def shards
        @shards ||= snapshot.transform_values(&:last)
      end

      def each_build(body, &block)
        decompress(body) { |io| Repodata.new(&block).parse(BoundedArchive.new(io)) }
      end

      def prepare(names, platforms: @platforms)
        @bulk = nil
        return if names.empty? || (@forge && names.size < BULK_THRESHOLD)

        @bulk = bulk_builds(names, platforms)
      end

      def bulk_builds(names, platforms)
        wanted = names.to_set
        builds = {}
        platforms.each do |arch|
          each_build(fetch("#{arch}/repodata.json.zst").body) do |file, record|
            name = record.fetch('name')
            next unless wanted.include?(name)

            select_build(builds[name] ||= {}, arch, file, record)
          end
        end
        wanted.to_h { |name| [name, builds[name]] }
      end

      def for_package(name)
        builds = if @bulk&.key?(name)
                   @bulk[name]
                 elsif @forge
                   shard_builds(name)
                 else
                   subdirs = channel.dig(name, 'subdirs')
                   platforms = subdirs.present? ? @platforms & subdirs : @platforms
                   bulk_builds([name], platforms)[name]
                 end
        return if builds.blank?

        data = channel[name] || {}
        {
          'name' => name, 'description' => data['description'], 'homepage' => data['home'],
          'licenses' => data['license'], 'repository_url' => data['dev_url'],
          'versions' => builds.values.map do |_, published, build|
            build.merge('published_at' => published && Time.at(published / 1000).utc.strftime('%F %T %z'))
          end
        }
      end

      def shard_builds(name)
        builds = {}
        shards.each do |arch, records|
          digest = records[name]
          next unless digest

          body = fetch("#{arch}/#{digest.unpack1('H*')}.msgpack.zst").body
          raise "Bad Conda shard for #{name}" unless Digest::SHA256.digest(body) == digest

          shard = unpack(body)
          %w[packages packages.conda].each do |section|
            shard.fetch(section, {}).each do |file, record|
              raise "Wrong Conda package in shard for #{name}" unless record.fetch('name') == name
              select_build(builds, arch, file, record)
            end
          end
        end
        builds
      end

      def select_build(builds, arch, file, record)
        number = record.fetch('version')
        timestamp = record['timestamp']
        timestamp *= 1000 if timestamp && timestamp < 10_000_000_000
        rank = [record['build_number'].to_i, -@platform_order.fetch(arch), timestamp.to_i, file.end_with?('.conda') ? 1 : 0, file]
        if (current = builds[number])
          timestamp = [current[1], timestamp].compact.min
          current[1] = timestamp
          return if (rank <=> current.first) <= 0
        end

        checksum = record['sha256']
        checksum = checksum.unpack1('H*') if checksum&.bytesize == 32
        builds[number] = [rank, timestamp, {
          'number' => number, 'arch' => arch, 'original_license' => record['license'],
          'sha256' => checksum,
          'download_url' => "#{@root}/#{arch}/#{file}",
          'dependencies' => record.fetch('depends', [])
        }]
      end
    end
  end
end

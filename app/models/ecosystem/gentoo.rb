# frozen_string_literal: true

module Ecosystem
  class Gentoo < Base
    DEFAULT_SNAPSHOT_URL = "https://distfiles.gentoo.org/snapshots/portage-latest.tar.xz"

    ATOM_RE = %r{
      \b
      ( [a-zA-Z0-9+][a-zA-Z0-9+._-]* / [a-zA-Z0-9+][a-zA-Z0-9+._-]*? )
      (?= -[0-9] | [\[\s:,;\)\|] | $ )
    }x

    def sync_in_batches?
      true
    end

    def has_dependent_repos?
      false
    end

    def snapshot_url
      @registry.metadata&.dig("snapshot_url") ||
        @registry.metadata&.dig(:snapshot_url) ||
        DEFAULT_SNAPSHOT_URL
    end

    def purl_params(package, version = nil)
      category, slash, pn = package.name.to_s.partition("/")

      {
        type: "gentoo",
        namespace: slash.present? ? category : nil,
        name: (slash.present? ? pn : package.name).encode("iso-8859-1"),
        version: version.try(:number).try(:encode, "iso-8859-1"),
      }.compact_blank
    end

    def registry_url(package, _version = nil)
      category, pn = package.name.to_s.split("/", 2)
      return "https://packages.gentoo.org/packages/search?q=#{ERB::Util.url_encode(package.name)}" if pn.blank?

      "https://packages.gentoo.org/packages/#{ERB::Util.url_encode(category)}/#{ERB::Util.url_encode(pn)}"
    end

    def documentation_url(package, _version = nil)
      registry_url(package)
    end

    def download_url(_package, version)
      version&.metadata&.dig("download_url")
    end

    def install_command(package, version = nil)
      return "emerge #{package.name}" if version.blank?

      "emerge =#{package.name}-#{version}"
    end

    def check_status(package)
      return nil if md5_cache_root.blank?
      return "removed" if fetch_package_metadata(package.name).blank?
    end

    def cache_slug
      @cache_slug ||= Digest::MD5.hexdigest(snapshot_url)[0, 12]
    end

    def md5_cache_dest
      Rails.root.join("tmp", "cache", "ecosystems", "gentoo-md5-cache-#{cache_slug}")
    end

    def md5_cache_root
      dest = md5_cache_dest
      root = dest.join("metadata", "md5-cache")
      return root if root.directory?

      dest if dest.directory?
    end

    def refresh_md5_cache
      cached_xz = download_and_cache(
        snapshot_url,
        "gentoo-portage-#{cache_slug}.tar.xz",
        ttl: 1.hour
      )

      return nil if cached_xz.blank? || !File.exist?(cached_xz.to_s)

      dest = md5_cache_dest
      FileUtils.mkdir_p(dest.dirname)
      File.open("#{dest}.lock", "w") do |lock|
        lock.flock(File::LOCK_EX)
        return md5_cache_root if dest.join("metadata", "md5-cache").directory? && dest.mtime >= File.mtime(cached_xz)

        Dir.mktmpdir("gentoo-", dest.dirname) do |work|
          tar = File.join(work, 'portage.tar')
          ok = system('xz', '--memlimit-decompress=256MiB', '-dc', cached_xz.to_s,
                      out: tar, rlimit_fsize: BoundedArchive::MAX_STREAM_BYTES)
          ok &&= system("bsdtar", "-xf", tar, "-C", work,
                      "--include", "portage/metadata/md5-cache", "--include", "portage/*/*/metadata.xml",
                      rlimit_fsize: BoundedArchive::MAX_BUFFERED_BYTES, rlimit_cpu: 120)
          extracted = Pathname.new(work).join("portage")
          unless ok && extracted.join("metadata", "md5-cache").directory?
            Rails.logger.error("Gentoo #{registry.name}: failed to extract package metadata from portage snapshot")
            return nil
          end

          FileUtils.touch(extracted)
          File.rename(dest, File.join(work, "previous")) if dest.directory?
          File.rename(extracted, dest)
          @atom_paths = nil
          @last_fetched_key = nil
        end
      end
      md5_cache_root
    end

    def atom_paths
      return @atom_paths if @atom_paths

      root = md5_cache_root
      @atom_paths = Hash.new { |h, k| h[k] = [] }
      return @atom_paths if root.blank? || !root.directory?

      Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).each do |p|
        next if File.directory?(p) || File.basename(p).start_with?(".")
        next if File.extname(p) == ".gz"

        rel = p.delete_prefix("#{root}/")
        category, pf = rel.split("/", 2)
        next if category.blank? || pf.blank?

        pn, pv = split_package_version(pf)
        next if pn.blank? || pv.blank?

        atom = "#{category}/#{pn}"
        @atom_paths[atom] << p
      end

      @atom_paths
    end

    def catalog_version_numbers(name)
      atom_paths.fetch(name, []).map { |path| rec_path_pv(path) }
    end

    def all_package_names
      @incomplete_index = refresh_md5_cache.nil?
      atom_paths.keys.sort
    end

    def recently_updated_package_names
      refresh_md5_cache
      pairs = []

      atom_paths.each do |atom, paths|
        latest = paths.map { |p| File.mtime(p) rescue nil }.compact.max
        pairs << [atom, latest] if latest
      end

      pairs.sort_by { |_a, t| t }.last(100).reverse.map(&:first)
    end

    def fetch_package_metadata_uncached(name)
      paths = atom_paths[name]
      return nil if paths.blank?

      records = paths.map { |path| parse_md5_cache_file(path) }
      { "name" => name, "paths" => paths, "records" => records }
    end

    def remote_ids(name)
      file = md5_cache_dest.join(name, "metadata.xml")
      return {} unless file.file?

      ids = {}
      File.open(file) do |io|
        doc = Nokogiri::XML(io) { |config| config.strict.nonet }
        doc.xpath("/pkgmetadata/upstream/remote-id").each do |node|
          type = node["type"]
          id = node.text.strip
          next if type.blank? || id.empty?

          values = (ids[type] ||= [])
          values << id unless values.include?(id)
        end
      end
      ids
    end

    def github_repository(ids)
      return unless ids&.size == 1
      path = ids.first
      return unless path.match?(%r{\A[\w-]+/(?!\.{1,2}\z)[\w.-]+\z})

      "https://github.com/#{path}"
    end

    def map_package_metadata(pkg_metadata)
      return false if pkg_metadata.blank?

      recs = pkg_metadata["records"]
      return false if recs.blank?

      primary = primary_record(recs, pkg_metadata["paths"])

      category, = pkg_metadata["name"].to_s.split("/", 2)
      ids = remote_ids(pkg_metadata.fetch("name"))
      homepage = primary["HOMEPAGE"].to_s.split(/\s+/).find { |u| u.start_with?("http://", "https://") }

      {
        name: pkg_metadata["name"],
        description: primary["DESCRIPTION"],
        homepage: homepage,
        licenses: primary["LICENSE"]&.tr("\t", " "),
        repository_url: find_repository_url([homepage].compact) || github_repository(ids["github"]),
        keywords_array: primary["KEYWORDS"].to_s.split(/\s+/).reject(&:blank?),
        namespace: category,
        metadata: {
          category: category,
          remote_ids: ids.presence,
          slot: primary["SLOT"],
          eapi: primary["EAPI"],
          inherit: primary["INHERIT"],
          iuse: primary["IUSE"],
        }.compact,
      }
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      raw = fetch_package_metadata(pkg_metadata[:name] || pkg_metadata["name"])
      return [] if raw.blank?

      raw["paths"].zip(raw["records"]).each_with_object([]) do |(path, rec), acc|
        pf = path.split("/").last
        _pn, pv = split_package_version(pf)
        next if pv.blank? || existing_version_numbers.include?(pv.to_s)

        acc << {
          number: pv,
          published_at: File.mtime(path),
          metadata: {
            slot: rec["SLOT"],
            keywords: rec["KEYWORDS"],
            eapi: rec["EAPI"],
            ebuild_md5: rec["_md5_"],
            download_url: src_uri_url(rec),
          }.compact,
        }.compact
      end
    end

    def dependencies_metadata(name, version, _pkg_metadata)
      raw = fetch_package_metadata(name)
      return [] if raw.blank?

      rec = raw["paths"].zip(raw["records"]).find do |path, _rec|
        rec_path_pv(path) == version.to_s
      end&.last

      return [] if rec.blank?

      deps = []

      deps += deps_from_field(rec["RDEPEND"], "runtime")
      deps += deps_from_field(rec["PDEPEND"], "runtime")
      deps += deps_from_field(rec["BDEPEND"], "build")
      deps += deps_from_field(rec["DEPEND"], "build")
      deps += deps_from_field(rec["IDEPEND"], "install") if rec["IDEPEND"].present?

      deps.uniq { |d| [d[:package_name], d[:kind], d[:requirements]] }
    end

    def rec_path_pv(path)
      pf = path.split("/").last
      _, pv = split_package_version(pf)
      pv
    end

    def primary_record(recs, paths)
      idx = paths.each_with_index.max_by do |path, _i|
        File.mtime(path)
      rescue
        Time.zone.at(0)
      end&.last
      idx ||= 0

      recs[idx] || recs.last
    end

    def src_uri_url(rec)
      rec["SRC_URI"].to_s.split(/\s+/).find { |u| u.start_with?("http://", "https://") }
    end

    def parse_md5_cache_file(path)
      parse_md5_cache(File.read(path))
    rescue
      {}
    end

    def parse_md5_cache(content)
      h = {}

      content.each_line do |line|
        line = line.chomp
        next if line.blank?

        k, v = line.split("=", 2)
        h[k] = v if k.present?
      end

      h
    end

    def split_package_version(pf)
      parts = pf.split("-")
      return [nil, nil] if parts.length < 2

      (1...parts.length).each do |i|
        pn = parts[0...i].join("-")
        pv = parts[i..].join("-")
        return [pn, pv] if valid_pv?(pv)
      end

      [nil, nil]
    end

    def valid_pv?(pv)
      return false if pv.blank?

      !!(pv =~ /\A\d+(\.\d+)*[a-z]?(_(alpha|beta|pre|rc|p)\d*)*(-r\d+)?\z/)
    end

    def dep_atoms_from_field(str)
      return [] if str.blank?

      str.to_enum(:scan, ATOM_RE).filter_map do
        atom = Regexp.last_match(1)
        next if blocked_atom?(str, Regexp.last_match.begin(1))

        normalize_dep_atom(atom)
      end.uniq
    end

    def normalize_dep_atom(atom)
      s = atom.strip
      s = s.gsub(/\[[^\]]*\]/, "")
      s = s.sub(/:.*/, "")
      s.presence
    end

    def deps_from_field(field, kind)
      dep_atoms_from_field(field).map do |atom|
        {
          package_name: atom,
          requirements: "*",
          kind: kind,
          ecosystem: self.class.name.demodulize.downcase,
        }
      end
    end

    def blocked_atom?(field, atom_start)
      field[0...atom_start].to_s.match?(/!{1,2}[<>=~]*\z/)
    end
  end
end

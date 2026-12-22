# frozen_string_literal: true

class RpmUpstream
  REGISTRIES = {
    'cargo' => %r{crates\.io/crates/},
    'cpan' => %r{metacpan\.org/(?:release|dist)/},
    'hackage' => %r{hackage\.haskell\.org/package/},
    'cran' => %r{cran\.r-project\.org/(?:package=|web/packages/)},
    'pypi' => %r{(?:pypi\.org/project|pypi\.python\.org/pypi)/},
    'rubygems' => %r{rubygems\.org/gems/}
  }.transform_values { |path| %r{\Ahttps?://#{path}([\w.+-]+)/?\z}i }.freeze

  def initialize(entries)
    homepages = {}
    @sources = entries.transform_values do |entry|
      source = homepages[entry[:url]] ||= identify(entry[:url])
      source.empty? ? provided_source(entry[:provides]) : source
    end
    @sources.values.group_by { |source| source[:upstream_ecosystem] }.each do |ecosystem, sources|
      resolve(ecosystem, sources) if ecosystem
    end
  end

  def metadata(name)
    @sources.fetch(name)
  end

  def provided_source(provides)
    return {} unless provides

    candidates = provides.filter_map do |capability|
      case capability
      when /\Apython3dist\(([\w.-]+)\)\z/ then { upstream_ecosystem: 'pypi', upstream_name: $1 }
      when /\Arubygem\(([\w.-]+)\)\z/ then { upstream_ecosystem: 'rubygems', upstream_name: $1 }
      when %r{\Agolang\((github\.com/[\w.-]+/[\w.-]+)(?:/[^)]*)?\)\z}
        { upstream_repository_url: "https://#{$1}", upstream_repository_source: 'rpm:provides' }
      end
    end.uniq
    candidates.one? ? candidates.first.merge(upstream_inferred_from: 'rpm:provides') : {}
  end

  def identify(url)
    REGISTRIES.each do |ecosystem, pattern|
      match = pattern.match(url)
      return { upstream_ecosystem: ecosystem, upstream_name: match[1] } if match
    end

    repo = repository(url)
    repo ? { upstream_repository_url: repo, upstream_repository_source: 'homepage' } : {}
  end

  def resolve(ecosystem, sources)
    registry = Registry.find_by(ecosystem: ecosystem, default: true)
    return unless registry

    by_name = sources.group_by do |source|
      name = source[:upstream_name]
      ecosystem == 'pypi' ? name.downcase.gsub(/[-_.]+/, '-') : name
    end
    by_name.keys.each_slice(1000) do |names|
      packages = registry.packages.with_repository_url
      rows = if ecosystem == 'pypi'
               key = Arel.sql("metadata->>'normalized_name'")
               packages.where("metadata->>'normalized_name' IN (?)", names).pluck(key, :repository_url)
             else
               packages.where(name: names).pluck(:name, :repository_url)
             end
      rows.group_by(&:first).each do |name, matches|
        next unless matches.one?

        repo = repository(matches.first.last)
        next unless repo

        by_name.fetch(name).each do |source|
          source.merge!(upstream_repository_url: repo, upstream_repository_source: ecosystem)
        end
      end
    end
  end

  def repository(url)
    return if url.blank?
    if url.match?(%r{\Ahttps?://(?:invent\.kde\.org|gitlab\.(?:gnome|freedesktop)\.org)/[\w.-]+/[\w.-]+/?\z})
      return url.chomp('/').delete_suffix('.git').sub(/\Ahttp:/, 'https:')
    end

    UrlParser.try_all(url)
  end
end

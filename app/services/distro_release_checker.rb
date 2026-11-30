require 'open-uri'
require 'json'
require 'yaml'

class DistroReleaseChecker
  Result = Data.define(:missing, :errors)
  PRODUCTS = { 'postmarketos' => 'nura', 'nixpkgs' => 'nixos', 'pkgsrc' => 'netbsd' }.freeze

  def self.feed_url(ecosystem)
    "https://endoflife.date/api/v1/products/#{PRODUCTS.fetch(ecosystem, ecosystem)}/"
  end

  def call
    missing = {}
    errors = {}
    YAML.safe_load_file(Rails.root.join('config/distro_releases.yml')).each do |ecosystem, entries|
      names = entries.is_a?(Hash) ? entries.keys : entries
      seeded = names.reject { |name| %w[edge master unstable].include?(name) }
                    .map { |name| version(ecosystem, name) }
      gaps = (published_versions(ecosystem) - seeded).select { |release| release >= seeded.min }.sort
      missing[ecosystem] = gaps.map(&:to_s) if gaps.any?
    rescue StandardError => e
      errors[ecosystem] = e.message
    end
    Result.new(missing: missing, errors: errors)
  end

  def published_versions(ecosystem)
    body = URI.open(self.class.feed_url(ecosystem), open_timeout: 10, read_timeout: 20, &:read)
    releases = JSON.parse(body).fetch('result').fetch('releases')
    published = releases.filter_map do |release|
      next if Date.iso8601(release.fetch('releaseDate')) > Date.today

      name = release.fetch('name')
      next if Gem::Version.new(name).prerelease?

      version(ecosystem, name)
    end
    raise 'no published releases in feed' if published.empty?

    published.uniq
  end

  def version(ecosystem, name)
    number = name.delete_prefix('v')
    # FreeBSD and NetBSD publish one package set per major release.
    number = number.split('.').first if %w[freebsd pkgsrc].include?(ecosystem)
    Gem::Version.new(number)
  end
end

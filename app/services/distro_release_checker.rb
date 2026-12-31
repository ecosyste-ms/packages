require 'json'
require 'yaml'

class DistroReleaseChecker
  Result = Data.define(:missing, :errors)
  PRODUCTS = { 'postmarketos' => 'nura', 'nixpkgs' => 'nixos', 'pkgsrc' => 'netbsd' }.freeze
  ROLLING = %w[edge master unstable rolling tumbleweed].freeze

  def self.tracked_releases
    YAML.safe_load_file(Rails.root.join('config/distro_releases.yml'))
  end

  def self.feed_url(ecosystem)
    "https://endoflife.date/api/v1/products/#{PRODUCTS.fetch(ecosystem, ecosystem)}/"
  end

  def call
    missing = {}
    errors = {}
    self.class.tracked_releases.each do |ecosystem, entries|
      names = entries.is_a?(Hash) ? entries.keys : entries
      seeded = (names - ROLLING).map { |name| version(ecosystem, name) }
      published = published_releases(ecosystem).map { |release| version(ecosystem, release.fetch('name')) }
      gaps = (published.uniq - seeded).select { |release| release >= seeded.min }.sort
      missing[ecosystem] = gaps.map(&:to_s) if gaps.any?
    rescue StandardError => e
      errors[ecosystem] = e.message
    end
    Result.new(missing: missing, errors: errors)
  end

  def published_releases(ecosystem)
    connection = Faraday.new do |builder|
      builder.use Faraday::FollowRedirects::Middleware
      builder.response :raise_error
      builder.request :instrumentation
    end
    body = connection.get(self.class.feed_url(ecosystem)).body
    releases = JSON.parse(body).fetch('result').fetch('releases')
    published = releases.select do |release|
      next if Date.iso8601(release.fetch('releaseDate')) > Date.today

      !Gem::Version.new(release.fetch('name')).prerelease?
    end
    raise 'no published releases in feed' if published.empty?

    published
  end

  def version(ecosystem, name)
    number = name.delete_prefix('v')
    # FreeBSD and NetBSD publish one package set per major release.
    number = number.split('.').first if %w[freebsd pkgsrc].include?(ecosystem)
    Gem::Version.new(number)
  end
end

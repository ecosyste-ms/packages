require "test_helper"

class SeedsTest < ActiveSupport::TestCase
  def load_seeds
    silence_warnings { load Rails.root.join('db/seeds.rb') }
  end

  test 'seeds every current ubuntu release' do
    load_seeds

    releases = Registry.where(ecosystem: 'ubuntu').to_h { |registry| [registry.version, registry.metadata['codename']] }
    assert_equal({ '26.10' => 'stonking', '26.04' => 'resolute', '25.10' => 'questing', '25.04' => 'plucky' }, releases.slice('26.10', '26.04', '25.10', '25.04'))

    registry = Registry.find_by!(name: 'ubuntu-26.04')
    assert_equal 'https://launchpad.net/ubuntu/resolute', registry.url
    assert_nil registry.metadata['mirror']
    assert_equal 'http://archive.ubuntu.com/ubuntu', registry.ecosystem_instance.mirror_url
  end

  test 'seeding again keeps one registry per ubuntu release and one default' do
    2.times { load_seeds }

    ubuntu = Registry.where(ecosystem: 'ubuntu').reject(&:vendor?)
    assert_equal ubuntu.map(&:version).uniq.size, ubuntu.size
    assert_equal ['ubuntu-24.04'], ubuntu.select(&:default).map(&:name)
  end

  test 'seeds vendor apt repositories as non default registries of the releases they build for' do
    2.times { load_seeds }

    pgdg = Registry.find_by!(name: 'pgdg-debian-12')
    assert_equal 'debian', pgdg.ecosystem
    assert_equal '12', pgdg.version
    assert_not pgdg.default
    assert_equal 'https://apt.postgresql.org/pub/repos/apt/dists/bookworm-pgdg', pgdg.url
    assert_equal({ 'vendor' => 'pgdg', 'codename' => 'bookworm', 'mirror' => 'https://apt.postgresql.org/pub/repos/apt',
                   'suites' => ['bookworm-pgdg'], 'components' => ['main'],
                   'upstream_repository_patterns' => { '\\Apostgresql-\\d+(\\.\\d+)?\\z' => 'https://github.com/postgres/postgres' } },
                 pgdg.metadata.except('funded_packages_count'))
    assert_equal 'https://github.com/postgres/postgres', pgdg.ecosystem_instance.registry_upstream_repository('postgresql-17')[:upstream_repository_url]
    assert_equal({}, pgdg.ecosystem_instance.registry_upstream_repository('postgresql-17-age'))
    assert_equal [{ mirror: 'https://apt.postgresql.org/pub/repos/apt', suite: 'bookworm-pgdg' }], pgdg.ecosystem_instance.suites

    nginx = Registry.find_by!(name: 'nginx.org-ubuntu-24.04')
    assert_equal 'https://nginx.org/packages/ubuntu', nginx.metadata['mirror']
    assert_equal ['noble'], nginx.metadata['suites']
    assert_equal ['nginx'], nginx.metadata['components']
    assert_equal 'https://github.com/nginx/njs', nginx.metadata.dig('upstream_repository_urls', 'nginx-module-njs')

    assert_equal 'https://deb.mariadb.org/11.8/debian', Registry.find_by!(name: 'mariadb-11.8-debian-13').metadata['mirror']
    vendors = Registry.all.select(&:vendor?)
    assert_equal vendors.map(&:url).uniq.size, vendors.size
    assert vendors.none?(&:default)
  end
end

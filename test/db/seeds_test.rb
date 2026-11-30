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

  test 'seeds released distro package indexes' do
    load_seeds

    alpine = Registry.find_by!(name: 'alpine-v3.24')
    assert_equal 'v3.24', alpine.version
    assert_equal %w[main community], alpine.metadata['repos']
    assert_equal 'v26.06', Registry.find_by!(name: 'postmarketos-v26.06').version

    %w[25.05 25.11 26.05].each do |channel|
      nix = Registry.find_by!(name: "nixpkgs-#{channel}")
      assert_equal "https://channels.nixos.org/nixos-#{channel}/packages.json.br", nix.ecosystem_instance.packages_url
    end

    openbsd = Registry.find_by!(name: 'openbsd-8.0-amd64')
    assert_equal 'https://cdn.openbsd.org/pub/OpenBSD/8.0/packages/amd64', openbsd.url
    assert_equal '7.55', openbsd.metadata['sqlports_version']
    netbsd = Registry.find_by!(name: 'pkgsrc-netbsd-x86_64-11.1-all')
    assert_equal 'https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/x86_64/11.1/All/pkg_summary.gz', netbsd.ecosystem_instance.pkg_summary_url
  end

  test 'archived ubuntu releases use the archive for all suites' do
    load_seeds

    { '20.10' => 'groovy', '21.04' => 'hirsute', '21.10' => 'impish', '22.10' => 'kinetic' }.each do |version, codename|
      registry = Registry.find_by!(name: "ubuntu-#{version}")
      suites = registry.ecosystem_instance.suites
      assert_equal [codename, "#{codename}-updates", "#{codename}-security"], suites.pluck(:suite)
      assert_equal ['http://old-releases.ubuntu.com/ubuntu'], suites.pluck(:mirror).uniq
    end
  end

  test 'seeding again keeps one registry per ubuntu release and one default' do
    2.times { load_seeds }

    ubuntu = Registry.where(ecosystem: 'ubuntu')
    assert_equal ubuntu.distinct.count(:version), ubuntu.count
    assert_equal ['ubuntu-24.04'], ubuntu.where(default: true).pluck(:name)
  end
end

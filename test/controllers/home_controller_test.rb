require 'test_helper'

class HomeControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
  end

  test 'renders index' do
    get root_path
    assert_response :success
    assert_template 'home/index'
  end

  test 'links to ecosystem using ecosystem field not github field' do
    # Clear existing registries to avoid interference
    Registry.delete_all

    # Create two alpine registries with different github and ecosystem values
    r1 = Registry.create!(
      name: 'alpine-v3.21',
      url: 'https://pkgs.alpinelinux.org/packages?branch=v3.21',
      ecosystem: 'alpine',
      github: 'alpinelinux',
      version: 'v3.21',
      packages_count: 100,
      default: false
    )
    r2 = Registry.create!(
      name: 'alpine-v3.20',
      url: 'https://pkgs.alpinelinux.org/packages?branch=v3.20',
      ecosystem: 'alpine',
      github: 'alpinelinux',
      version: 'v3.20',
      packages_count: 90,
      default: false
    )

    get root_path
    assert_response :success

    # Verify that the link uses the ecosystem field (alpine) not the github field (alpinelinux)
    assert_match /href="\/ecosystems\/alpine"/, response.body, "Should link to /ecosystems/alpine"
    refute_match /href="\/ecosystems\/alpinelinux"/, response.body, "Should not link to /ecosystems/alpinelinux"
  end

  test 'groups freebsd registries into one ecosystem card' do
    Registry.delete_all

    Registry.create!(
      name: 'freebsd-14-amd64',
      url: 'https://pkg.freebsd.org/FreeBSD:14:amd64/latest',
      ecosystem: 'freebsd',
      github: 'freebsd',
      version: '14',
      packages_count: 100
    )
    Registry.create!(
      name: 'freebsd-15-amd64',
      url: 'https://pkg.freebsd.org/FreeBSD:15:amd64/latest',
      ecosystem: 'freebsd',
      github: 'freebsd',
      version: '15',
      packages_count: 90
    )

    get root_path
    assert_response :success

    assert_match /href="\/ecosystems\/freebsd"/, response.body
    assert_select "div.registry", count: 1
  end

  test 'shows separate registry cards for distributions without a GitHub organisation' do
    { 'kali' => 'rolling', 'pureos' => '11' }.each do |distro, version|
      Registry.create!(name: "#{distro}-#{version}", url: "https://#{distro}.example.org",
                       ecosystem: 'deb', version: version, metadata: { distro: distro })
    end

    get root_path
    assert_select 'h5 a[href=?]', registry_packages_path('kali-rolling'), text: 'kali-rolling'
    assert_select 'h5 a[href=?]', registry_packages_path('pureos-11'), text: 'pureos-11'
  end

  test 'groups versions by distro when Fedora and EPEL share a GitHub organisation' do
    distros = { 'fedora' => %w[44 45], 'epel' => %w[9 10] }
    distros.each do |distro, versions|
      versions.each do |version|
        Registry.create!(name: "#{distro}-#{version}", url: "https://#{distro}.example.org/#{version}",
                         ecosystem: 'rpm', version: version, github: 'fedora-infra', metadata: { distro: distro })
      end
    end

    get root_path
    distros.each do |distro, versions|
      assert_select 'h5 a[href=?]', ecosystem_path('rpm'), text: distro do |links|
        assert_equal versions.sort, links.first.ancestors('.registry').first.css('p a').map(&:text).sort
      end
    end
  end

  test 'keeps versioned registries without a distro or GitHub organisation separate' do
    %w[one two].each do |name|
      Registry.create!(name: name, url: "https://#{name}.example.org", ecosystem: 'deb', version: '1')
    end

    get root_path
    %w[one two].each do |name|
      assert_select 'h5 a[href=?]', registry_packages_path(name), text: name
    end
  end
end

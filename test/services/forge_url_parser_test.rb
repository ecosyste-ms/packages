require "test_helper"

class ForgeUrlParserTest < ActiveSupport::TestCase
  test 'preserves GitLab subgroups and removes project page suffixes' do
    original = ENV['GITLAB_HOSTS']
    ENV.delete('GITLAB_HOSTS')
    assert_equal 'https://gitlab.cern.ch/VecGeom/VecGeom', UrlParser.try_all('https://gitlab.cern.ch/VecGeom/VecGeom')
    assert_equal 'https://gitlab.inria.fr/solverstack/pastix', UrlParser.try_all('https://gitlab.inria.fr/solverstack/pastix/blob/master/README.md')
    assert_equal 'https://gitlab.gnome.org/World/Phosh/gmobile', UrlParser.try_all('https://gitlab.gnome.org/World/Phosh/gmobile/-/tree/main')
    assert_equal 'https://gitlab.freedesktop.org/xorg/app/xdm', UrlParser.try_all('git@gitlab.freedesktop.org:xorg/app/xdm.git')
    assert_nil UrlParser.try_all('https://gitlab.cern.ch/-/project/981/uploads/example.tar.gz')
    assert_nil UrlParser.try_all('https://gitlab.gnome.org/World')
    assert_nil UrlParser.try_all('https://notgitlab.gnome.org/World/Phosh/gmobile')
  ensure
    ENV['GITLAB_HOSTS'] = original
  end

  test 'configured GitLab paths keep subgroups without changing other forges' do
    original = ENV['GITLAB_HOSTS']
    ENV['GITLAB_HOSTS'] = 'https://example.org:8443/lab'
    assert_equal 'https://gitlab.gnome.org/GNOME/glib', UrlParser.try_all('https://gitlab.gnome.org/GNOME/glib.git')
    root = 'https://example.org:8443/lab'
    with_forge_hosts(root) do
      assert_equal "#{root}/org/team/app", UrlParser.try_all("#{root}/org/team/app.git")
    end
    assert_nil UrlParser.try_all('https://example.org:8443/org/team/app')
    assert_equal 'https://codeberg.org/org/app', UrlParser.try_all('https://codeberg.org/org/app/src/branch/main')
  ensure
    ENV['GITLAB_HOSTS'] = original
  end

  test 'parses known forge host urls' do
    [
      ['https://codeberg.org/dnkl/foot/', 'dnkl/foot'],
      ['git+https://codeberg.org/forgejo/forgejo.git', 'forgejo/forgejo'],
      ['ssh://git@codeberg.org:forgejo/forgejo.git', 'forgejo/forgejo'],
      ['https://codeberg.org/forgejo/forgejo/src/branch/main', 'forgejo/forgejo'],
      ['https://gitea.com/gitea/tea', 'gitea/tea'],
      ['git@gitea.com:gitea/tea.git', 'gitea/tea'],
    ].each do |url, full_name|
      assert_equal full_name, ForgeUrlParser.parse(url)
    end
  end

  test 'does not parse unknown forge-like hosts' do
    [
      'https://forgejo.example.com/group/project',
      'https://codeberg.org/project',
      'https://notcodeberg.org/group/project',
      'https://example.com/codeberg.org/group/project',
      'https://gitea.com/project',
    ].each do |url|
      assert_nil ForgeUrlParser.parse(url)
    end
  end

  test 'parses configured self-hosted forge urls' do
    with_forge_hosts('https://gitea.example.com,https://forgejo.example.com/forgejo') do
      assert_equal 'org/repo', ForgeUrlParser.parse('https://gitea.example.com/org/repo')
      assert_equal 'org/repo', ForgeUrlParser.parse('https://gitea.example.com:443/org/repo')
      assert_equal 'group/project', ForgeUrlParser.parse('https://forgejo.example.com/forgejo/group/project')
      assert_equal 'https://forgejo.example.com/forgejo/group/project', ForgeUrlParser.parse_to_full_url('https://forgejo.example.com/forgejo/group/project')
      assert_nil ForgeUrlParser.parse('https://gitea.example.com:8443/org/repo')
      assert_nil ForgeUrlParser.parse('https://forgejo.example.com/group/project')
      assert_nil ForgeUrlParser.parse('git@forgejo.example.com:group/project.git')
    end
  end

  test 'parses a configured forge host with a non-default port' do
    with_forge_hosts('https://gitea.example.com:8443') do
      assert_equal 'org/repo', ForgeUrlParser.parse('https://gitea.example.com:8443/org/repo')
      assert_equal 'https://gitea.example.com:8443/org/repo', ForgeUrlParser.parse_to_full_url('https://gitea.example.com:8443/org/repo')
      assert_nil ForgeUrlParser.parse('https://gitea.example.com/org/repo')
    end
  end

  test 'parses configured hosts with forge-like subdomains' do
    prefixes = %w[git www ssh raw wiki]
    hosts = prefixes.map { |prefix| "https://#{prefix}.example.com" }.join(',')

    with_forge_hosts(hosts) do
      prefixes.each do |prefix|
        assert_equal 'org/repo', ForgeUrlParser.parse("https://#{prefix}.example.com/org/repo")
      end
    end
  end

  test 'ignores invalid configured forge hosts' do
    with_forge_hosts('gitea.example.com,https://forgejo.example.com?source=configuration') do
      assert_nil ForgeUrlParser.parse('https://gitea.example.com/org/repo')
      assert_nil ForgeUrlParser.parse('https://forgejo.example.com/group/project')
    end
  end

  private

  def with_forge_hosts(hosts)
    original_hosts = ENV['FORGE_HOSTS']
    ENV['FORGE_HOSTS'] = hosts
    yield
  ensure
    original_hosts.nil? ? ENV.delete('FORGE_HOSTS') : ENV['FORGE_HOSTS'] = original_hosts
  end
end

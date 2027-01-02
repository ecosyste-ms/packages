default_registries = [
  {name: 'bower.io', url: 'https://bower.io', ecosystem: 'bower', github: 'bower', default: true},
  {name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo', github: 'rust-lang', default: true},
  {name: 'cocoapods.org', url: 'https://cocoapods.org', ecosystem: 'cocoapods', github: 'cocoapods', default: true},
  {name: 'metacpan.org', url: 'https://metacpan.org', ecosystem: 'cpan', github: 'metacpan', default: true},
  {name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go', github: 'golang', default: true, rate_limit: 5},
  {name: 'hex.pm', url: 'https://hex.pm', ecosystem: 'hex', github: 'hexpm', default: true},
  {name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', github: 'npm', default: true, rate_limit: 10},
  {name: 'nuget.org', url: 'https://www.nuget.org', ecosystem: 'nuget', github: 'nuget', default: true, rate_limit: 5},
  {name: 'packagist.org', url: 'https://packagist.org', ecosystem: 'packagist', github: 'packagist', default: true},
  {name: 'pub.dev', url: 'https://pub.dev', ecosystem: 'pub', github: 'dart-lang', default: true},
  {name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi', github: 'pypi', default: true, rate_limit: 2},
  {name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems', github: 'rubygems', default: true},
  {name: 'gem.coop', url: 'https://gem.coop', ecosystem: 'rubygems', github: 'gem-coop', default: false},
  {name: 'spack.io', url: 'https://packages.spack.io', ecosystem: 'spack', github: 'spack', default: true},
  {name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage', github: 'haskell-infra', default: true},
  {name: 'cran.r-project.org', url: 'https://cran.r-project.org', ecosystem: 'cran', github: 'r-project-org', metadata: {'icon_url' => 'https://cran.r-project.org/CRANlogo.png'}, default: true},
  {name: 'f-droid.org', url: 'https://f-droid.org', ecosystem: 'fdroid', github: 'f-droid', default: true},
  {name: 'snapcraft.io', url: 'https://snapcraft.io', ecosystem: 'snap', github: 'snapcore', default: true, rate_limit: 1},
  {name: 'flathub.org', url: 'https://flathub.org', ecosystem: 'flathub', github: 'flathub', default: true},
  {name: 'formulae.brew.sh', url: 'https://formulae.brew.sh', ecosystem: 'homebrew', github: 'homebrew', default: true},
  {name: 'homebrew-cask', url: 'https://formulae.brew.sh/cask/', ecosystem: 'homebrew', github: 'homebrew', default: false, metadata: { 'kind' => 'cask' }},
  {name: 'community.chocolatey.org', url: 'https://community.chocolatey.org', ecosystem: 'chocolatey', github: 'chocolatey', default: true, rate_limit: 0.5},
  {name: 'forge.puppet.com', url: 'https://forge.puppet.com', ecosystem: 'puppet', github: 'puppet', default: true},
  {name: 'alire.ada.dev', url: 'https://alire.ada.dev', ecosystem: 'alire', github: 'alire-project', default: true},
  {name: 'luarocks.org', url: 'https://luarocks.org', ecosystem: 'luarocks', github: 'luarocks', default: true, rate_limit: 1},
  {name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia', github: 'JuliaRegistries', default: true},
  {name: 'package.elm-lang.org', url: 'https://package.elm-lang.org', ecosystem: 'elm', github: 'elm', default: true},
  {name: 'deno.land', url: 'https://deno.land', ecosystem: 'deno', github: 'denoland', default: true},
  {name: 'jsr.io', url: 'https://jsr.io', ecosystem: 'jsr', github: 'jsr-io', default: true},
  {name: 'clojars.org', url: 'https://repo.clojars.org', ecosystem: 'clojars', github: 'clojars', default: true},
  {name: 'registry.bazel.build', url: 'https://registry.bazel.build', ecosystem: 'bazel', github: 'bazelbuild', default: true},
  {name: 'repo1.maven.org', url: 'https://maven-central.storage-download.googleapis.com/maven2', ecosystem: 'maven', github: 'maven-central', default: true, rate_limit: 2, metadata: {'aliases' => ['https://repo.maven.apache.org/maven2', 'https://repo1.maven.org/maven2']}},
  {name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', github: 'jboss-eap', default: false, metadata: {'archetype_catalog' => true}},
  {name: 'repository.apache.org-releases', url: 'https://repository.apache.org/content/repositories/releases', ecosystem: 'maven', github: 'apache', default: false, metadata: {'archetype_catalog' => true}},
  {name: 'repository.apache.org-snapshots', url: 'https://repository.apache.org/content/repositories/snapshots', ecosystem: 'maven', github: 'apache', default: false},
  {name: 'artifacts.alfresco.com', url: 'https://artifacts.alfresco.com/nexus/content/repositories/public', ecosystem: 'maven', github: 'alfresco', default: false, metadata: {'archetype_catalog' => true}},
  {name: 'repository.cloudera.com', url: 'https://repository.cloudera.com/repository/cloudera-repos', ecosystem: 'maven', github: 'cloudera', default: false, rate_limit: 2, metadata: {'aliases' => ['https://repository.cloudera.com/artifactory/cloudera-repos', 'https://repository.cloudera.com/content/repositories/public']}},
  {name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven', github: 'confluentinc', default: false, rate_limit: 2},
  {name: 'repo.osgeo.org', url: 'https://repo.osgeo.org/repository/release', ecosystem: 'maven', github: 'OSGeo', default: false, rate_limit: 2},
  {name: 'repo.spring.io-milestone', url: 'https://repo.spring.io/milestone', ecosystem: 'maven', github: 'spring-projects', default: false, rate_limit: 2},
  {name: 'maven.vaadin.com-addons', url: 'https://maven.vaadin.com/vaadin-addons', ecosystem: 'maven', github: 'vaadin', default: false, rate_limit: 2},
  {name: 'build.shibboleth.net', url: 'https://build.shibboleth.net/nexus/content/repositories/releases', ecosystem: 'maven', github: 'shibboleth', default: false, rate_limit: 2},
  {name: 'repo.jenkins-ci.org', url: 'https://repo.jenkins-ci.org/public', ecosystem: 'maven', github: 'jenkinsci', default: false, rate_limit: 2},
  {name: 'nexus.gael.cloud', url: 'https://nexus.gael.cloud/repository/maven-public', ecosystem: 'maven', github: 'gael-systems', default: false, rate_limit: 2},
  {name: 'pkgs.racket-lang.org', url: 'https://pkgs.racket-lang.org', ecosystem: 'racket', github: 'racket-lang', default: true},
  {name: 'elpa.gnu.org', url: 'https://elpa.gnu.org/packages', ecosystem: 'elpa', github: 'emacs', default: true},
  {name: 'elpa.nongnu.org', url: 'https://elpa.nongnu.org/nongnu', ecosystem: 'elpa', github: 'emacs', default: false},
  {name: 'anaconda.org', url: 'https://anaconda.org', ecosystem: 'conda', github: 'Anaconda', metadata: {'kind' => 'anaconda', 'key' => 'Main', 'api' => 'https://repo.ananconda.com'}, default: true},
  {name: 'conda-forge.org', url: 'https://conda-forge.org', ecosystem: 'conda', github: 'conda-forge', metadata: {'kind' => 'conda-forge', 'key' => 'CondaForge', 'api' => 'https://conda.anaconda.org'}, default: false},
  {name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker', github: 'docker', metadata: {api_url: 'https://registry-1.docker.io'}, default: true, rate_limit: 2},
  {name: 'quay.io', url: 'https://quay.io', ecosystem: 'docker', github: 'quay', default: false, rate_limit: 2},
  {name: 'swiftpackageindex.com', url: 'https://swiftpackageindex.com', ecosystem: 'swiftpm', github: 'SwiftPackageIndex', default: true},
  {name: 'vcpkg.io', url: 'https://vcpkg.io', ecosystem: 'vcpkg', github: 'vcpkg', default: true},
  {name: 'conan.io', url: 'https://conan.io/center', ecosystem: 'conan', github: 'conan-io', default: true},
  {name: "carthage", url: "https://github.com/Carthage/Carthage", ecosystem: "carthage", github: "Carthage", default: true},
  {name: 'github actions', url: 'https://github.com/marketplace/actions/', ecosystem: 'actions', github: 'actions', default: true},
  {name: 'huggingface.co', url: 'https://huggingface.co', ecosystem: 'huggingface', github: 'huggingface', default: true, rate_limit: 3},
  {name: 'ollama.com', url: 'https://ollama.com', ecosystem: 'ollama', github: 'ollama', default: true, rate_limit: 3},
  {name: 'pkg.adelielinux.org', url: "https://pkg.adelielinux.org/current", ecosystem: "adelie", github: "AdelieLinux", default: true, metadata: {repos: ['system', 'user']}},
  {name: 'archlinux.org', url: 'https://archlinux.org', ecosystem: 'arch', github: 'archlinux', default: true, metadata: {'kind' => 'official'}, rate_limit: 2},
  {name: 'aur.archlinux.org', url: 'https://aur.archlinux.org', ecosystem: 'arch', github: 'archlinux', default: false, metadata: {'kind' => 'aur'}, rate_limit: 0.04},
  {name: 'bioconductor.org', url: 'https://bioconductor.org', ecosystem: 'bioconductor', github: 'Bioconductor', default: true},
  {name: 'open-vsx.org', url: 'https://open-vsx.org', ecosystem: 'openvsx', default: true, github: 'open-vsx'},
  {name: 'build.shibboleth.net', url: 'https://build.shibboleth.net/nexus/content/repositories/releases', ecosystem: 'maven', github: 'shibboleth', default: false},
  {name: 'repo.jenkins-ci.org', url: 'https://repo.jenkins-ci.org/public', ecosystem: 'maven', github: 'jenkinsci', default: false},
  {name: 'nexus.gael.cloud', url: 'https://nexus.gael.cloud/repository/maven-public', ecosystem: 'maven', github: 'gael-systems', default: false},
  {name: 'registry.terraform.io', url: 'https://registry.terraform.io', ecosystem: 'terraform', github: 'hashicorp', default: true},
  {name: 'artifacthub.io', url: 'https://artifacthub.io', ecosystem: 'helm', github: 'artifacthub', default: true, rate_limit: 3},
  {name: 'ctan.org', url: 'https://ctan.org', ecosystem: 'ctan', github: 'TeX-82', default: true},
  {name: 'reservoir.lean-lang.org', url: 'https://reservoir.lean-lang.org', ecosystem: 'lean', github: 'leanprover', default: true},
  {name: 'opam.ocaml.org', url: 'https://opam.ocaml.org', ecosystem: 'opam', github: 'ocaml', default: true},
  {name: 'code.dlang.org', url: 'https://code.dlang.org', ecosystem: 'dub', github: 'dlang', default: true},
  {name: 'packages.octave.org', url: 'https://packages.octave.org', ecosystem: 'octave', github: 'gnu-octave', default: true},
]

default_registries.each do |data|
  Registry.seed(data)
end

load Rails.root.join("db/rpm_seeds.rb")
load Rails.root.join("db/deb_seeds.rb")

distro_releases = YAML.safe_load_file(Rails.root.join('config/distro_releases.yml'))

distro_releases.fetch('alpine').each do |version|
  repos = ['main', 'community']
  repos << 'testing' if version == 'edge'
  Registry.seed(
    name: "alpine-#{version}",
    url: "https://pkgs.alpinelinux.org/packages?branch=#{version}",
    ecosystem: 'alpine',
    github: 'alpinelinux',
    default: false,
    version: version,
    metadata: {
      repos: repos
    }
  )
end

distro_releases.fetch('postmarketos').each do |version|
  Registry.seed(
    name: "postmarketos-#{version}",
    url: "https://pkgs.postmarketos.org/packages?branch=#{version}",
    ecosystem: 'postmarketos',
    github: 'postmarketos',
    default: false,
    version: version
  )
end

distro_releases.fetch('nixpkgs').each do |channel|
  Registry.seed(
    name: "nixpkgs-#{channel}",
    url: "https://channels.nixos.org/nixos-#{channel}",
    ecosystem: 'nixpkgs',
    github: 'NixOS',
    default: channel == 'unstable',
    version: channel
  )
end

r = Registry.find_or_initialize_by(url: 'https://guix.gnu.org')
r.assign_attributes(
  name: 'guix',
  url: 'https://guix.gnu.org',
  ecosystem: 'guix',
  github: 'guix-mirror',
  default: true
)
r.save

distro_releases.fetch('ubuntu').each do |version, release|
  codename = release.fetch('codename')
  metadata = { codename: codename }
  metadata[:mirror] = 'http://old-releases.ubuntu.com/ubuntu' if release['archived']
  Registry.seed(
    name: "ubuntu-#{version}",
    url: "https://launchpad.net/ubuntu/#{codename}",
    ecosystem: 'ubuntu',
    github: 'ubuntu',
    default: version == '24.04',
    version: version,
    metadata: metadata
  )
end

distro_releases.fetch('debian').each do |version, release|
  codename = release.fetch('codename')
  metadata = { codename: codename }
  metadata[:mirror] = 'http://archive.debian.org/debian' if release['archived']
  Registry.seed(
    name: "debian-#{version}",
    url: "https://packages.debian.org/#{codename}",
    ecosystem: 'debian',
    github: 'debian',
    default: version == '12',
    version: version,
    metadata: metadata
  )
end

ips_registries = [
  {
    name: 'openindiana-hipster',
    url: 'https://pkg.openindiana.org/hipster',
    ecosystem: 'ips',
    github: 'OpenIndiana',
    default: true,
    metadata: { 'publisher' => 'openindiana.org' }
  },
]

ips_registries.each do |data|
  Registry.seed(data)
end

gentoo_registries = [
  {
    name: 'gentoo-portage',
    url: 'https://packages.gentoo.org/',
    ecosystem: 'gentoo',
    github: 'gentoo',
    default: true,
    metadata: {
      'snapshot_url' => 'https://distfiles.gentoo.org/snapshots/portage-latest.tar.xz',
    }
  },
]

gentoo_registries.each do |data|
  Registry.seed(data)
end

distro_releases.fetch('freebsd').each do |version|
  Registry.seed(
    name: "freebsd-#{version}-amd64",
    url: "https://pkg.freebsd.org/FreeBSD:#{version}:amd64/latest",
    ecosystem: 'freebsd',
    github: 'freebsd',
    version: version,
    default: version == '14'
  )
end

distro_releases.fetch('pkgsrc').each do |version|
  Registry.seed(
    name: "pkgsrc-netbsd-x86_64-#{version}-all",
    url: "https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/x86_64/#{version}/All",
    ecosystem: 'pkgsrc',
    github: 'pkgsrc',
    version: version,
    default: version == '10.1'
  )
end

distro_releases.fetch('openbsd').each do |version, sqlports|
  Registry.seed(
    name: "openbsd-#{version}-amd64",
    url: "https://cdn.openbsd.org/pub/OpenBSD/#{version}/packages/amd64",
    ecosystem: 'openbsd',
    github: 'openbsd',
    default: version == '7.9',
    version: version,
    metadata: { 'arch' => 'amd64', 'sqlports_version' => sqlports }
  )
end

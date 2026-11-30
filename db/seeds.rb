default_registries = [
  {name: 'bower.io', url: 'https://bower.io', ecosystem: 'bower', github: 'bower', default: true},
  {name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo', github: 'rust-lang', default: true},
  {name: 'cocoapods.org', url: 'https://cocoapods.org', ecosystem: 'cocoapods', github: 'cocoapods', default: true},
  {name: 'metacpan.org', url: 'https://metacpan.org', ecosystem: 'cpan', github: 'metacpan', default: true},
  {name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go', github: 'golang', default: true, rate_limit: 5},
  {name: 'hex.pm', url: 'https://hex.pm', ecosystem: 'hex', github: 'hexpm', default: true},
  {name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', github: 'npm', default: true, rate_limit: 3},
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
  {name: 'formulae.brew.sh', url: 'https://formulae.brew.sh', ecosystem: 'homebrew', github: 'homebrew', default: true},
  {name: 'forge.puppet.com', url: 'https://forge.puppet.com', ecosystem: 'puppet', github: 'puppet', default: true},
  {name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia', github: 'JuliaRegistries', default: true},
  {name: 'package.elm-lang.org', url: 'https://package.elm-lang.org', ecosystem: 'elm', github: 'elm', default: true},
  {name: 'deno.land', url: 'https://deno.land', ecosystem: 'deno', github: 'denoland', default: true},
  {name: 'clojars.org', url: 'https://repo.clojars.org', ecosystem: 'clojars', github: 'clojars', default: true},
  {name: 'registry.bazel.build', url: 'https://registry.bazel.build', ecosystem: 'bazel', github: 'bazelbuild', default: true},
  {name: 'repo1.maven.org', url: 'https://maven-central.storage-download.googleapis.com/maven2', ecosystem: 'maven', github: 'maven-central', default: true, rate_limit: 2, metadata: {'aliases' => ['https://repo.maven.apache.org/maven2', 'https://repo1.maven.org/maven2']}},
  {name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', github: 'jboss-eap', default: false, metadata: {'archetype_catalog' => true}},
  {name: 'repository.apache.org-releases', url: 'https://repository.apache.org/content/repositories/releases', ecosystem: 'maven', github: 'apache', default: false, metadata: {'archetype_catalog' => true}},
  {name: 'repository.apache.org-snapshots', url: 'https://repository.apache.org/content/repositories/snapshots', ecosystem: 'maven', github: 'apache', default: false, metadata: {'archetype_catalog' => true}},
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
  {name: 'swiftpackageindex.com', url: 'https://swiftpackageindex.com', ecosystem: 'swiftpm', github: 'SwiftPackageIndex', default: true},
  {name: 'vcpkg.io', url: 'https://vcpkg.io', ecosystem: 'vcpkg', github: 'vcpkg', default: true},
  {name: 'conan.io', url: 'https://conan.io/center', ecosystem: 'conan', github: 'conan-io', default: true},
  {name: "carthage", url: "https://github.com/Carthage/Carthage", ecosystem: "carthage", github: "Carthage", default: true},
  {name: 'github actions', url: 'https://github.com/marketplace/actions/', ecosystem: 'actions', github: 'actions', default: true},
  {name: 'huggingface.co', url: 'https://huggingface.co', ecosystem: 'huggingface', github: 'huggingface', default: true, rate_limit: 3},
  {name: 'ollama.com', url: 'https://ollama.com', ecosystem: 'ollama', github: 'ollama', default: true, rate_limit: 3},
  {name: 'pkg.adelielinux.org', url: "https://pkg.adelielinux.org/current", ecosystem: "adelie", github: "AdelieLinux", default: true, metadata: {repos: ['system', 'user']}},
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

alpine_registries = []
# TODO automate version list from https://dl-cdn.alpinelinux.org/alpine/
alpine_versions = ['edge', 'v3.24', 'v3.23', 'v3.22', 'v3.21', 'v3.20', 'v3.19', 'v3.18', 'v3.17','v3.16','v3.15','v3.14','v3.13','v3.12', 'v3.11', 'v3.10', 'v3.9', 'v3.8', 'v3.7', 'v3.6', 'v3.5', 'v3.4', 'v3.3']

alpine_versions.each do |version|
  repos = ['main', 'community']
  repos << 'testing' if version == 'edge'
  alpine_registries << {
    name: "alpine-#{version}",
    url: "https://pkgs.alpinelinux.org/packages?branch=#{version}",
    ecosystem: 'alpine',
    github: 'alpinelinux',
    default: false,
    version: version,
    metadata: {
      repos: repos
    }
  }
end

alpine_registries.each do |data|
  Registry.seed(data)
end

postmarketos_registries = []
# TODO automate version list from http://mirror.postmarketos.org/postmarketos/
postmarketos_versions = ['master', 'v26.06', 'v25.12', 'v25.06', 'v24.12', 'v24.06', 'v23.12', 'v23.06', 'v22.12', 'v22.06', 'v21.12', 'v21.06', 'v21.03', 'v20.05']

postmarketos_versions.each do |version|
  postmarketos_registries << {
    name: "postmarketos-#{version}",
    url: "https://pkgs.postmarketos.org/packages?branch=#{version}",
    ecosystem: 'postmarketos',
    github: 'postmarketos',
    default: false,
    version: version
  }
end

postmarketos_registries.each do |data|
  Registry.seed(data)
end

nixpkgs_registries = []
# NixOS channels - unstable plus recent stable releases
nixpkgs_channels = ['unstable', '26.05', '25.11', '25.05', '24.11', '24.05', '23.11', '23.05']

nixpkgs_channels.each do |channel|
  nixpkgs_registries << {
    name: "nixpkgs-#{channel}",
    url: "https://channels.nixos.org/nixos-#{channel}",
    ecosystem: 'nixpkgs',
    github: 'NixOS',
    default: channel == 'unstable',
    version: channel
  }
end

nixpkgs_registries.each do |data|
  Registry.seed(data)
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

ubuntu_registries = []
# Ubuntu releases - https://changelogs.ubuntu.com/meta-release
# Releases move to old-releases.ubuntu.com some months after end of life, so give them that mirror once they do
ubuntu_releases = [
  {codename: 'stonking', version: '26.10'},
  {codename: 'resolute', version: '26.04'},   # LTS until 2031
  {codename: 'questing', version: '25.10'},
  {codename: 'plucky', version: '25.04'},
  {codename: 'noble', version: '24.04'},      # LTS until 2029
  {codename: 'jammy', version: '22.04'},      # LTS until 2027
  {codename: 'focal', version: '20.04'},      # LTS, standard support ended 2025
  {codename: 'oracular', version: '24.10', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'mantic', version: '23.10', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'lunar', version: '23.04', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'kinetic', version: '22.10', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'impish', version: '21.10', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'hirsute', version: '21.04', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
  {codename: 'groovy', version: '20.10', mirror: 'http://old-releases.ubuntu.com/ubuntu'},
]
ubuntu_releases.each do |release|
  metadata = { codename: release[:codename] }
  metadata[:mirror] = release[:mirror] if release[:mirror]
  ubuntu_registries << {
    name: "ubuntu-#{release[:version]}",
    url: "https://launchpad.net/ubuntu/#{release[:codename]}",
    ecosystem: 'ubuntu',
    github: 'ubuntu',
    default: release[:version] == '24.04',
    version: release[:version],
    metadata: metadata
  }
end

ubuntu_registries.each do |data|
  Registry.seed(data)
end

debian_registries = []
debian_releases = [
  {codename: 'bookworm', version: '12'},   # oldstable
  {codename: 'bullseye', version: '11'},   # oldoldstable (LTS)
  {codename: 'buster', version: '10', mirror: 'http://archive.debian.org/debian'},  # archived
  {codename: 'trixie', version: '13'},     # stable
]
debian_releases.each do |release|
  metadata = { codename: release[:codename] }
  metadata[:mirror] = release[:mirror] if release[:mirror]
  debian_registries << {
    name: "debian-#{release[:version]}",
    url: "https://packages.debian.org/#{release[:codename]}",
    ecosystem: 'debian',
    github: 'debian',
    default: release[:version] == '12',
    version: release[:version],
    metadata: metadata
  }
end

debian_registries.each do |data|
  Registry.seed(data)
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

freebsd_registries = [
  {
    name: 'freebsd-14-amd64',
    url: 'https://pkg.freebsd.org/FreeBSD:14:amd64/latest',
    ecosystem: 'freebsd',
    github: 'freebsd',
    version: '14',
    default: true
  },
  {
    name: 'freebsd-15-amd64',
    url: 'https://pkg.freebsd.org/FreeBSD:15:amd64/latest',
    ecosystem: 'freebsd',
    github: 'freebsd',
    version: '15',
    default: false
  },
]

freebsd_registries.each do |data|
  Registry.seed(data)
end

pkgsrc_registries = [
  {
    name: 'pkgsrc-netbsd-x86_64-10.1-all',
    # Bump this URL when pkgsrc publishes packages for newer NetBSD releases.
    url: 'https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/x86_64/10.1/All',
    ecosystem: 'pkgsrc',
    github: 'pkgsrc',
    default: true,
  },
  {
    name: 'pkgsrc-netbsd-x86_64-11.1-all',
    url: 'https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/x86_64/11.1/All',
    ecosystem: 'pkgsrc',
    github: 'pkgsrc',
    default: false,
  },
]

pkgsrc_registries.each do |data|
  Registry.seed(data)
end

openbsd_registries = [
  {
    name: "openbsd-7.9-amd64",
    url: "https://cdn.openbsd.org/pub/OpenBSD/7.9/packages/amd64",
    ecosystem: "openbsd",
    github: "openbsd",
    default: true,
    version: "7.9",
    metadata: {
      "arch" => "amd64",
      "sqlports_version" => "7.54",
    },
  },
  {
    name: "openbsd-8.0-amd64",
    url: "https://cdn.openbsd.org/pub/OpenBSD/8.0/packages/amd64",
    ecosystem: "openbsd",
    github: "openbsd",
    default: false,
    version: "8.0",
    metadata: {
      "arch" => "amd64",
      "sqlports_version" => "7.55",
    },
  },
]

openbsd_registries.each do |data|
  Registry.seed(data)
end

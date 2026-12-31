def with_rake_lock(task_name, ttl: 3600, renew: false)
  lock_key = "rake:lock:#{task_name}"
  token = SecureRandom.uuid
  acquired = REDIS.set(lock_key, token, nx: true, ex: ttl)
  unless acquired
    puts "Skipping #{task_name}: already running"
    return
  end
  begin
    if renew
      timer = Concurrent::TimerTask.execute(execution_interval: ttl / 3.0) do
        REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('expire', KEYS[1], ARGV[2]) end return 0",
          keys: [lock_key], argv: [token, ttl])
      end
    end
    yield -> { REDIS.get(lock_key) == token }
  ensure
    timer&.shutdown
    REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) end return 0",
      keys: [lock_key], argv: [token])
  end
end

namespace :packages do
  desc 'Copy stored Debian or Ubuntu upstream IDs into the mirrored column (REGISTRY)'
  task backfill_upstream_repository_ids: :environment do
    registry = Registry.find_by!('lower(name) = ?', ENV.fetch('REGISTRY').downcase)
    raise ArgumentError, 'Expected a Debian or Ubuntu registry' unless registry.ecosystem_instance.is_a?(Ecosystem::Deb)

    updated = 0
    scope = registry.packages.where(clickhouse_upstream_repository_id: nil).where("metadata->>'upstream_repository_id' IS NOT NULL")
    scope.in_batches(of: 500, cursor: [:registry_id, :name]) do |batch|
      updated += RepositoryIdBackfill.with_lock_retries("#{registry.name} upstream IDs") do
        RepositoryIdBackfill.link_upstreams(batch)
      end
    end
    puts "Updated #{updated} upstream repository IDs for #{registry.name}"
  end

  desc 'Recheck missing and homepage-only Debian or Ubuntu upstreams (REGISTRY, optional AFTER package name)'
  task recheck_deb_upstreams: :environment do
    registry = Registry.find_by!('lower(name) = ?', ENV.fetch('REGISTRY').downcase)
    raise ArgumentError, 'Expected a Debian or Ubuntu registry' unless registry.ecosystem_instance.is_a?(Ecosystem::Deb)

    batch = registry.packages.active.where('name > ?', ENV.fetch('AFTER', ''))
      .where("metadata->>'upstream_repository_checked' = latest_release_number")
      .where("coalesce(metadata->>'upstream_repository_url', '') = '' OR metadata->>'upstream_repository_source' = 'homepage'")
      .order(:name).limit(100).pluck(:id, :name)
    batch.each { |id, _| UpdateUpstreamRepositoryWorker.perform_async(id) }
    puts "Selected #{batch.size} packages for #{registry.name}"
    puts "Resume with AFTER=#{batch.last.last}" if batch.any?
  end

  desc 'Populate indexed names for Hugging Face packages with stored model IDs'
  task backfill_huggingface_normalized_names: :environment do
    Registry.where("lower(ecosystem) = ?", "huggingface").find_each do |registry|
      count = registry.ecosystem_instance.backfill_normalized_names
      puts "#{registry.name}: updated #{count} packages"
    end
  end

  desc 'sync Packagist malware flags'
  task sync_packagist_malware: :environment do
    with_rake_lock('packages:sync_packagist_malware') do
      Registry.where('lower(ecosystem) = ?', 'packagist').find_each do |registry|
        registry.ecosystem_instance.sync_malware_async
      end
    end
  end

  desc 'queue dependencies that packages declare against each registry but are missing from the ecosystem'
  task sync_declared_dependencies: :environment do
    ecosystems = Ecosystem::Base.list.select(&:declared_repositories_key).map(&:lowercase_name)
    Registry.where(ecosystem: ecosystems).find_each do |registry|
      names = registry.sync_declared_dependency_packages
      puts "#{registry.name}: #{names.size}"
    end
  end

  desc 'print repositories declared by packages with counts of dependencies no registry in the ecosystem has'
  task :declared_repositories, [:ecosystem, :limit] => :environment do |_t, args|
    Registry.print_declared_repositories(args[:ecosystem], limit: (args[:limit] || 50).to_i)
  end

  desc 'sync recently updated packages'
  task sync_recent: :environment do
    with_rake_lock('packages:sync_recent') do
      Registry.sync_all_recently_updated_packages_async
    end
  end

  desc 'sync recently updated npm packages'
  task sync_recent_npm: :environment do
    with_rake_lock('packages:sync_recent_npm') do
      r = Registry.recent_poll_registry('npm')
      r&.sync_recently_updated_packages_async(period: 5.minutes, dedicated: true)
    end
  end

  desc 'sync recently updated pypi packages'
  task sync_recent_pypi: :environment do
    with_rake_lock('packages:sync_recent_pypi') do
      r = Registry.recent_poll_registry('pypi')
      r&.sync_recently_updated_packages_async(period: 2.minutes, dedicated: true)
    end
  end

  desc 'backfill NuGet verified package metadata'
  task backfill_nuget_verified: :environment do
    with_rake_lock('packages:backfill_nuget_verified') do
      registry = Registry.find_by!(ecosystem: 'nuget')
      packages = registry.packages.where("NOT (COALESCE(metadata::jsonb, '{}'::jsonb) ? 'verified')")

      packages.in_batches(of: 1_000) do |batch|
        SyncPackageWorker.perform_bulk(batch.pluck(:name).map { |name| [registry.id, name, true] })
      end
    end
  end

  desc 'backfill latest_published_release_number'
  task backfill_latest_published_release_number: :environment do
    with_rake_lock('packages:backfill_latest_published_release_number', ttl: 24.hours.to_i) do
      Package.where(latest_release_number: nil).where("versions_count > 0").in_batches(of: 1_000).each_with_index do |batch, i|
        UpdateDetailsWorker.set(wait: i.minutes).perform_bulk(batch.pluck(:id).map { |id| [id] })
      end
    end
  end

  desc 'backfill GitHub Actions release immutability'
  task backfill_github_actions_immutability: :environment do
    with_rake_lock('packages:backfill_github_actions_immutability', ttl: 24.hours.to_i) do
      registry = Registry.find_by!(ecosystem: 'actions')

      registry.packages.in_batches(of: 1_000) do |batch|
        UpdateVersionsWorker.perform_bulk(batch.pluck(:id).map { |id| [id] })
      end
    end
  end

  desc 'sync_worst_one_percent'
  task sync_worst_one_percent: :environment do
    with_rake_lock('packages:sync_worst_one_percent') do
      Registry.sync_worst_one_percent
    end
  end

  desc 'sync all packages'
  task sync_all: :environment do
    Registry.sync_all_packages
  end

  desc 'sync all packages async'
  task sync_all_async: :environment do
    Registry.sync_all_packages_async
  end

  desc 'sync least recently synced packages'
  task sync_least_recent: :environment do
    with_rake_lock('packages:sync_least_recent') do
      Package.sync_least_recent_async
    end
  end

  desc 'sync least recently synced top 1% packages'
  task sync_least_recent_top: :environment do
    with_rake_lock('packages:sync_least_recent_top') do
      Package.sync_least_recent_top_async
    end
  end

  desc 'check package statuses'
  task check_statuses: :environment do
    with_rake_lock('packages:check_statuses') do
      Package.check_statuses_async
    end
  end

  desc "sync missing packages"
  task sync_missing: :environment do
    with_rake_lock('packages:sync_missing') do
      Registry.sync_all_missing_packages_async
    end
  end

  desc 'update repo metadata'
  task update_repo_metadata: :environment do
    with_rake_lock('packages:update_repo_metadata') do
      Package.update_repo_metadata_async
    end
  end

  desc "parse unique maven names"
  task parse_maven_names: :environment do
    names = Set.new

    File.readlines('terms.txt').each_with_index do |line,i|
      parts = line.split('|')
      names.add [[parts[0], parts[1]].join(':')]
      puts "#{i} row (#{names.length} uniq names)" if i % 10000 == 0
    end
  
    puts names.length
    File.write('unique-terms.txt', names.to_a.join("\n"))
  end

  desc 'sync package download counts'
  task sync_download_counts: :environment do
    with_rake_lock('packages:sync_download_counts') do
      Package.sync_download_counts_async
    end
  end

  desc 'walk npm packages by name cursor and refresh download counts'
  task update_download_counts: :environment do
    with_rake_lock('packages:update_download_counts') do
      Registry.where(ecosystem: 'npm').find_each do |r|
        r.enqueue_download_counts
      end
    end
  end

  desc 'refresh npm downloads for critical packages and leaders by downloads or dependent repositories'
  task update_top_download_counts: :environment do
    with_rake_lock('packages:update_top_download_counts') do
      Registry.where(ecosystem: 'npm').find_each do |r|
        r.enqueue_download_counts(top: true)
      end
    end
  end

  desc 'update_extra_counts'
  task update_extra_counts: :environment do
    with_rake_lock('packages:update_extra_counts') do
      Registry.update_extra_counts
    end
  end

  desc 'sync maintainers'
  task sync_maintainers: :environment do
    with_rake_lock('packages:sync_maintainers') do
      Package.sync_maintainers_async
    end
  end

  desc 'update rankings'
  task update_rankings: :environment do
    with_rake_lock('packages:update_rankings') do
      Package.update_rankings_async
    end
  end

  desc 'recompute rankings for every registry'
  task update_registry_rankings: :environment do
    with_rake_lock('packages:update_registry_rankings') do
      Registry.find_each(&:update_rankings_async)
    end
  end

  desc 'update advisories'
  task update_advisories: :environment do
    with_rake_lock('packages:update_advisories') do
      Package.update_advisories
    end
  end

  desc 'update docker usages'
  task update_docker_usages: :environment do
    with_rake_lock('packages:update_docker_usages') do
      Package.update_docker_usages
    end
  end

  desc 'crawl github marketplace'
  task crawl_github_marketplace: :environment do
    registry = Registry.find_by(ecosystem: 'actions')
    repo_names = registry.ecosystem_instance.crawl_marketplace
    registry = Registry.find_by(ecosystem: 'actions')
    repo_names.each do |repo_name|
      registry.sync_package_async(repo_name)
    end
  end

  desc 'crawl recently updated github marketplace'
  task crawl_recently_updated_github_marketplace: :environment do
    with_rake_lock('packages:crawl_recently_updated_github_marketplace') do
      registry = Registry.find_by(ecosystem: 'actions')
      repo_names = registry.ecosystem_instance.crawl_recent_marketplace
      repo_names.each do |repo_name|
        registry.sync_package_async(repo_name)
      end
    end
  end

  desc 'sync docker packages'
  task sync_outdated_docker: :environment do
    with_rake_lock('packages:sync_outdated_docker') do
      registry = Registry.find_by(ecosystem: 'docker')
      registry.packages.active.outdated.limit(1000).order('RANDOM()').select(:id).each_with_index do |package, i|
        SyncPackageByIdWorker.perform_in(i.seconds, registry.id, package.id)
      end
    end
  end

  desc 'sync batch registries outdated'
  task sync_batch_registries_outdated: :environment do
    with_rake_lock('packages:sync_batch_registries_outdated', renew: true) do |lock_owned|
      Registry.sync_in_batches_outdated(&lock_owned)
    end
  end

  desc 'calculate funding domains'
  task calculate_funding_domains: :environment do
    with_rake_lock('packages:calculate_funding_domains') do
      Package.funding_domains
    end
  end

  desc 'update critical packages'
  task update_critical: :environment do
    Registry.all.find_each do |registry|
      registry.find_critical_packages
    end
  end

  desc 'report upstream ecosystem groupings for nixpkgs packages'
  task nixpkgs_upstream_ecosystems: :environment do
    registry = Registry.where(ecosystem: 'nixpkgs').order(packages_count: :desc).first
    abort "No nixpkgs registry found" unless registry

    puts "Registry: #{registry.name} (#{registry.packages_count} packages)"
    puts

    prefix_mappings = {
      /^python\d*Packages\./ => 'pypi',
      /^rubyPackages\./ => 'rubygems',
      /^nodePackages(?:_latest)?\./ => 'npm',
      /^perl\d*Packages\./ => 'cpan',
      /^haskellPackages\./ => 'hackage',
      /^ocamlPackages\./ => 'opam',
      /^lua\d*Packages\./ => 'luarocks',
      /^luajitPackages\./ => 'luarocks',
      /^rPackages\./ => 'cran',
      /^beamPackages\./ => 'hex',
      /^emacsPackages\./ => 'elpa',
      /^coqPackages\./ => 'opam',
      /^idrisPackages\./ => 'hackage',
      /^octavePackages\./ => 'octave',
      /^chickenPackages_\d+\./ => 'chicken',
      /^akkuPackages\./ => 'akku',
    }

    counts = Hash.new(0)
    registry.packages.active.select(:id, :name).each_instance do |pkg|
      ecosystem = prefix_mappings.detect { |pattern, _| pkg.name =~ pattern }&.last
      counts[ecosystem.presence || '(none)'] += 1
      print "."
    end
    puts

    counts.sort_by { |_, v| -v }.each do |label, count|
      puts "  #{label}: #{count}"
    end

    total_with = counts.reject { |k, _| k == '(none)' }.values.sum
    puts
    puts "Total with upstream mapping: #{total_with}"
    puts "Total without: #{counts['(none)']}"
  end

  desc 'report native/system dependencies of nixpkgs python packages'
  task nixpkgs_python_native_deps: :environment do
    registry = Registry.where(ecosystem: 'nixpkgs').order(packages_count: :desc).first
    abort "No nixpkgs registry found" unless registry

    # Build set of known python package bare names
    # e.g. "python311Packages.numpy" -> "numpy"
    python_names = Set.new
    python_package_ids = []
    registry.packages.active.select(:id, :name).each_instance do |pkg|
      next unless pkg.name =~ /^python\d*Packages\./
      bare = pkg.name.sub(/^python\d*Packages\./, '')
      python_names << bare
      next if bare == 'jsonnet'
      python_package_ids << pkg.id
    end
    puts "Known python package names: #{python_names.size}"

    # Nix builtins and python build tooling to ignore
    ignore = Set.new(%w[
      lib stdenv stdenvNoCC fetchurl fetchFromGitHub fetchFromGitLab fetchgit
      fetchzip fetchpatch fetchpatch2 makeWrapper writeText writeScript runCommand
      symlinkJoin buildEnv callPackage mkDerivation overrideAttrs
      optional optionals mkIf then else if inherit src version pname
      meta maintainers platforms homepage description license
      pytestCheckHook pythonImportsCheckHook pythonRelaxDepsHook
      setuptools wheel pip flit-core poetry-core hatchling hatch-vcs
      cython cython_0 meson-python meson ninja cmake pkg-config
      buildPythonPackage fetchPypi python pythonOlder pythonAtLeast
      substituteAll versionCheckHook writePythonModule
      unittestCheckHook sphinxHook autopatchelfHook autoPatchelfHook
      autoreconfHook addOpenGLRunpath installShellFiles unzip
      pkgs python3 python3Packages pythonPackages rustPlatform
      cargo rustc which typing enum34
      toPythonApplication ensureNewerSourcesForZipFilesHook
      removeReferencesTo memorymappingHook memstreamHook
      wrapGAppsHook wrapQtAppsHook npmHooks autoAddOpenGLRunpathHook
      buildPackages pythonForBuild nukeReferences configd
      cc out
    ])

    # For each python package, find deps that aren't python or ignored
    results = Hash.new { |h, k| h[k] = { count: 0, examples: [] } }

    python_package_ids.each_slice(500) do |batch_ids|
      Version.where(package_id: batch_ids)
             .includes(:dependencies, :package)
             .each_instance do |version|
        version.dependencies.each do |dep|
          name = dep.package_name
          next if python_names.include?(name)
          next if ignore.include?(name)

          results[name][:count] += 1
          pkg_bare = version.package.name.sub(/^python\d*Packages\./, '')
          results[name][:examples] << pkg_bare if results[name][:examples].size < 3
        end
        print "."
      end
    end
    puts
    $stderr.puts "Native/system dependencies found: #{results.size}"

    puts "dependency,python_package_count,examples"
    results.sort_by { |_, v| -v[:count] }.each do |name, data|
      puts "#{name},#{data[:count]},#{data[:examples].join(';')}"
    end;nil
  end

  desc 'list nixpkgs python packages and their native/system dependencies'
  task nixpkgs_python_packages_with_native_deps: :environment do
    registry = Registry.where(ecosystem: 'nixpkgs').order(packages_count: :desc).first
    abort "No nixpkgs registry found" unless registry

    python_names = Set.new
    python_package_ids = []
    registry.packages.active.select(:id, :name).each_instance do |pkg|
      next unless pkg.name =~ /^python\d*Packages\./
      bare = pkg.name.sub(/^python\d*Packages\./, '')
      python_names << bare
      next if bare == 'jsonnet'
      python_package_ids << pkg.id
    end
    $stderr.puts "Python packages: #{python_package_ids.size}"

    ignore = Set.new(%w[
      lib stdenv stdenvNoCC fetchurl fetchFromGitHub fetchFromGitLab fetchgit
      fetchzip fetchpatch fetchpatch2 makeWrapper writeText writeScript runCommand
      symlinkJoin buildEnv callPackage mkDerivation overrideAttrs
      optional optionals mkIf then else if inherit src version pname for the
      meta maintainers platforms homepage description license
      pytestCheckHook pythonImportsCheckHook pythonRelaxDepsHook
      setuptools wheel pip flit-core poetry-core hatchling hatch-vcs
      cython cython_0 meson-python meson ninja cmake pkg-config
      buildPythonPackage fetchPypi python pythonOlder pythonAtLeast
      substituteAll versionCheckHook writePythonModule
      unittestCheckHook sphinxHook autopatchelfHook autoPatchelfHook
      autoreconfHook addOpenGLRunpath installShellFiles unzip
      pkgs python3 python3Packages pythonPackages rustPlatform
      cargo rustc which typing enum34
      Security CoreServices CoreFoundation ApplicationServices
      Cocoa Foundation AppKit Accelerate IOKit CoreAudio AudioToolbox
      AudioUnit CoreGraphics CoreVideo CoreMIDI CFNetwork Carbon
      VideoDecodeAcceleration OpenGL GSS PCSC
      toPythonApplication ensureNewerSourcesForZipFilesHook
      removeReferencesTo memorymappingHook memstreamHook
      wrapGAppsHook wrapQtAppsHook npmHooks autoAddOpenGLRunpathHook
      buildPackages pythonForBuild nukeReferences configd
      cc out needed with to docs tests
      findXMLCatalogs darwin
      isPy3k functools32 futures backports backports_os
      AX_CHECK_COMPILE_FLAG moveBuildTree
      pkgs-systemd pkgs-docker
    ])

    results = Hash.new { |h, k| h[k] = [] }

    python_package_ids.each_slice(500) do |batch_ids|
      Version.where(package_id: batch_ids)
             .includes(:dependencies, :package)
             .each_instance do |version|
        pkg_bare = version.package.name.sub(/^python\d*Packages\./, '')
        version.dependencies.each do |dep|
          name = dep.package_name
          next if python_names.include?(name)
          next if ignore.include?(name)
          results[pkg_bare] << "#{name} (#{dep.kind})"
        end
        print "."
      end
    end
    puts
    $stderr.puts "Python packages with native deps: #{results.size}"

    puts "python_package,native_dependency_count,native_dependencies"
    results.sort_by { |_, v| -v.size }.each do |pkg, deps|
      puts "#{pkg},#{deps.size},#{deps.uniq.join(';')}"
    end;nil
  end

  desc 'populate top_dependent_packages cache for packages above threshold'
  task update_top_dependent_packages: :environment do
    with_rake_lock('packages:update_top_dependent_packages', ttl: 24.hours.to_i) do
      ids = Package.where('dependent_packages_count > ?', TopDependentPackage::THRESHOLD)
                   .order(dependent_packages_count: :desc)
                   .pluck(:id)
      ids.each_with_index do |package_id, i|
        package = Package.find_by(id: package_id)
        next unless package
        package.update_top_dependent_packages
        puts "#{i + 1}/#{ids.length} #{package.ecosystem}/#{package.name} (#{package.dependent_packages_count})" if (i % 100).zero?
      end
    end
  end
end

require 'test_helper'

class PackagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @package = @registry.packages.create(ecosystem: 'cargo', name: 'rand', metadata: {foo: 'bar'})
  end

  test 'list packages for a registry' do
    assert_queries_match(/FROM "registries"/, count: 1) do
      get registry_packages_path(registry_id: @registry.name)
    end
    assert_response :success
    assert_same assigns(:registry), assigns(:packages).first.registry
    assert_template 'packages/index', file: 'packages/index.html.erb'
    assert_not_includes response.body, 'Least Stars'
  end

  test 'get a package for a registry' do
    get registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_template 'packages/show', file: 'packages/show.html.erb'
  end

  test 'Homebrew name lookup skips a same-name cask' do
    casks = Registry.create!(name: 'homebrew-cask', url: 'https://formulae.brew.sh/cask/', ecosystem: 'homebrew', metadata: { 'kind' => 'cask' })
    casks.packages.create!(name: 'codex', ecosystem: 'homebrew')
    formulae = Registry.create!(name: 'formulae.brew.sh', url: 'https://formulae.brew.sh', ecosystem: 'homebrew', default: true)
    formula = formulae.packages.create!(name: 'codex', ecosystem: 'homebrew')

    get packages_lookup_path(ecosystem: 'homebrew', name: 'codex')
    assert_redirected_to registry_package_path(formulae, formula)
  end

  test 'lookup by name resolves cocoapods subspec to the root pod' do
    registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    root = registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get packages_lookup_path(ecosystem: 'cocoapods', name: 'KSCrash/Reporting/Filters')

    assert_redirected_to registry_package_path(root.registry, root)
  end

  test 'lookup by name prefers an exact match over its normalized name' do
    registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    root = registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')
    exact = registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash/Reporting')

    get packages_lookup_path(ecosystem: 'cocoapods', name: 'KSCrash/Reporting')

    assert_redirected_to registry_package_path(exact.registry, exact)
  end

  test 'lookup returns bad request without a package selector' do
    get packages_lookup_path(ecosystem: 'docker')
    assert_response :bad_request
    assert_equal 'Missing repository_url, purl or name parameter', response.body
  end

  test 'package name with path traversal segments returns 404' do
    # A package named "./../../../" generates a URL that CDNs normalise to "/",
    # so serving it as 200 with public cache headers poisons the homepage cache.
    # Such names are rejected at validation time; if one already exists in the
    # database the show action must still refuse to serve it.
    package = @registry.packages.build(ecosystem: 'cargo', name: './../../../')
    package.save(validate: false)

    get '/registries/crates.io/packages/.%2F..%2F..%2F..%2F'
    assert_response :not_found
  end

  test 'path traversal segments in any glob route param return 404' do
    # These routes render 200 for arbitrary ids, so without this guard a
    # request like /registries/crates.io/namespaces/..%2F..%2F.. would be
    # cached by the CDN under "/".
    [
      '/keywords/..',
      '/registries/crates.io/namespaces/..%2F..%2F..',
      '/registries/crates.io/keywords/..%2F..%2F..',
      '/registries/crates.io/maintainers/..%2F..%2F..',
      '/registries/crates.io/packages/rand/versions/..',
      '/api/v1/registries/crates.io/packages/..%2F..%2F..%2F..',
      '/api/v1/keywords/..%2F..',
    ].each do |path|
      get path
      assert_response :not_found, "expected 404 for #{path}"
    end
  end

  test 'list packages for a nixpkgs registry' do
    nix_registry = Registry.create(name: 'nixpkgs-23.05', url: 'https://channels.nixos.org/nixos-23.05', ecosystem: 'nixpkgs', version: '23.05')
    nix_registry.packages.create(ecosystem: 'nixpkgs', name: 'python313Packages.numpy', metadata: { 'position' => 'pkgs/development/python-modules/numpy/2.nix:205' })

    get registry_packages_path(registry_id: nix_registry.name)
    assert_response :success
    assert_template 'packages/index', file: 'packages/index.html.erb'
  end

  test 'get a package with nil keywords should not error' do
    package = @registry.packages.create(ecosystem: 'cargo', name: 'test-package', keywords: nil)
    get registry_package_path(registry_id: @registry.name, id: package.name)
    assert_response :success
    assert_template 'packages/show', file: 'packages/show.html.erb'
  end

  test 'get pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'get dependent_packages for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get dependent_packages_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'dependent_packages serves from top_dependent_packages cache when available' do
    dep1 = @registry.packages.create(name: 'dep-one', ecosystem: @registry.ecosystem)
    dep2 = @registry.packages.create(name: 'dep-two', ecosystem: @registry.ecosystem)
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [dep2.id, dep1.id], updated_at: Time.current)

    get dependent_packages_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', order: 'desc')
    assert_response :success
    assert_template 'packages/dependent_packages'
    assert_equal [dep2, dep1], assigns(:dependent_packages)
  end

  test 'dependent_packages returns an empty cached page when page overflows' do
    dependent = @registry.packages.create(name: 'dep-one', ecosystem: @registry.ecosystem)
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [dependent.id], updated_at: Time.current)

    get dependent_packages_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', page: 2)

    assert_response :success
    assert_empty assigns(:dependent_packages)
  end

  test 'dependent_packages skips kinds sidebar above threshold' do
    @package.update_column(:dependent_packages_count, TopDependentPackage::THRESHOLD + 1)

    get dependent_packages_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_nil assigns(:kinds)
    assert_no_match 'Filter by Kind', @response.body
  end

  test 'dependent_packages renders kinds sidebar below threshold' do
    dependent = @registry.packages.create(name: 'needs-rand', ecosystem: @registry.ecosystem)
    v = dependent.versions.create(number: '1.0.0', latest: true)
    v.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_packages_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_equal({ 'runtime' => 1 }, assigns(:kinds))
    assert_match 'Filter by Kind', @response.body
  end

  test 'dependent_packages falls through when no cache row exists' do
    dependent = @registry.packages.create(name: 'needs-rand', ecosystem: @registry.ecosystem)
    v = dependent.versions.create(number: '1.0.0', latest: true)
    v.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_packages_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads')
    assert_response :success
    assert_equal [dependent], assigns(:dependent_packages)
  end

  test 'get maintainers for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get maintainers_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'related cards keep repository fallbacks and funding without embedded tags' do
    @package.update!(repo_metadata: {id: 123})
    snapshot = {id: 123, description: 'Repository description', stargazers_count: 1234,
                host: {name: 'GitHub'}, tags: [{name: 'v1'}]}
    @registry.packages.create!(name: 'lib', ecosystem: 'cargo', repo_metadata: snapshot,
                               metadata: {funding: 'https://example.org/fund'})
    @registry.packages.create!(name: 'lib-core', ecosystem: 'cargo', description: 'Package description',
                               repo_metadata: snapshot.merge(metadata: {funding: {github: 'example'}}))
    @registry.packages.create!(name: 'lib-util', ecosystem: 'cargo',
                               repo_metadata: snapshot.except(:host).merge(owner_record: {login: 'org', metadata: {has_sponsors_listing: true}}))

    get related_packages_registry_package_path(@registry, @package)
    assert_response :success
    assigns(:related_packages).each do |package|
      refute package.repo_metadata.key?('tags'), package.name
    end
    assert_select '.card-title [title="Accepts funding"]', count: 3
    assert_select '.card-body', text: /1,234 stars on GitHub/, count: 2
    assert_select '.card-body', text: /Repository description/, count: 2
    assert_select '.card-body', text: /Package description/, count: 1
    assert_select 'a.nav-link.active span.badge', text: '3'
  end

  test 'related packages with equal star counts appear once across pages' do
    @package.update!(repo_metadata: { id: 123 })
    siblings = 22.times.map do |i|
      @registry.packages.create!(name: "lib-#{i}", ecosystem: 'cargo',
                                 repo_metadata: { id: 123, stargazers_count: 20 })
    end

    ids = (1..5).flat_map do |page|
      get related_packages_registry_package_path(@registry, @package),
          params: { sort: 'stargazers_count', per_page: 5, page: page }
      assert_response :success
      assigns(:related_packages).map(&:id)
    end
    assert_equal siblings.map(&:id), ids
  end

  test 'related cards paginate sorted packages before extracting repository metadata' do
    @package.update!(repo_metadata: { id: 123 })
    [3, 5, 1, 4, 2].each do |stars|
      @registry.packages.create!(name: "lib-#{stars}", ecosystem: 'cargo',
                                 repo_metadata: { id: 123, stargazers_count: stars })
    end
    path = related_packages_registry_package_path(@registry, @package)
    params = { sort: 'stargazers_count', order: 'desc', per_page: 2 }

    assert_queries_match(/json_to_record.*FROM \(SELECT .*LIMIT .*OFFSET .*\) (?:AS )?"?packages"?/i, count: 1) do
      get path, params: params.merge(page: 2)
    end
    assert_response :success
    assert_equal %w[lib-3 lib-2], assigns(:related_packages).map(&:name)
    assert_equal 3, assigns(:pagy).next

    get path, params: params.merge(page: 3)
    assert_equal %w[lib-1], assigns(:related_packages).map(&:name)
    assert_nil assigns(:pagy).next
  end

  test 'related packages and tab count use repository IDs even without a URL' do
    @package.update!(repo_metadata: {id: 123})
    sibling = @registry.packages.create!(name: 'rand-core', ecosystem: 'cargo', repo_metadata: {id: 123})
    @registry.packages.create!(name: 'unlinked', ecosystem: 'cargo')

    get related_packages_registry_package_path(@registry, @package)
    assert_response :success
    assert_select 'a.nav-link.active span.badge', text: '1'
    assert_select '.card-title a', text: sibling.name
  end

  test 'get related_packages for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get related_packages_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'get advisories for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get advisories_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end
end

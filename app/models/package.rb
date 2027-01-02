class Package < ApplicationRecord
  include EcosystemsApiClient

  UnsupportedSortDirection = Class.new(ArgumentError)
  DESCENDING_ONLY_SORTS = %w[
    downloads
    dependent_repos_count
    dependent_packages_count
    stargazers_count
    forks_count
  ].freeze
  REPO_METADATA_REFRESH_CURSOR_KEY = 'packages:update_repo_metadata:cursor'.freeze
  REPO_METADATA_REFRESH_BATCH_SIZE = 400
  REPO_METADATA_REFRESH_INTERVAL = 5.minutes.to_f / REPO_METADATA_REFRESH_BATCH_SIZE
  REPO_METADATA_REFRESH_SCAN_SIZE = 100_000
  REPO_METADATA_REFRESH_MAX_AGE = 1.month
  SYNC_COOLDOWN = 1.day
  POPULAR_SYNC_COOLDOWN = 12.hours
  RANKED_FIELDS = %i[downloads dependent_repos_count dependent_packages_count stargazers_count forks_count docker_downloads_count].freeze
  REPO_METADATA_RANKED_FIELDS = %i[stargazers_count forks_count].freeze
  
  # Matches a name where any /-delimited segment is exactly "." or "..".
  # Such names generate URLs that CDNs and browsers normalise into other
  # paths (e.g. "./../../../" collapses to "/"), causing cache poisoning.
  PATH_TRAVERSAL_SEGMENT = %r{(?:\A|/)\.\.?(?:/|\z)}

  validates_presence_of :registry_id, :name, :ecosystem
  validates_uniqueness_of :name, scope: :registry_id
  validates :name, format: { without: PATH_TRAVERSAL_SEGMENT, message: 'contains path traversal segments' }

  # A name is interpolated into registry URLs, where these characters change
  # which resource is fetched while the name itself stays distinct.
  URL_UNSAFE_CHARACTERS = /[?#%[:cntrl:]]/
  URL_UNSAFE_NAME = Regexp.union(URL_UNSAFE_CHARACTERS, %r{/\z})

  validates :name, format: { without: URL_UNSAFE_NAME, message: 'contains characters that are unsafe in a URL' }, on: :create

  belongs_to :registry
  belongs_to :repository, optional: true
  before_save :assign_repository_id, if: :will_save_change_to_repo_metadata?
  before_save :assign_clickhouse_upstream_repository_id, if: :will_save_change_to_metadata?
  counter_culture :registry
  has_many :versions
  has_many :dependencies # dependents 

  has_many :maintainerships, dependent: :delete_all
  has_many :maintainers, through: :maintainerships
  has_many :top_dependent_packages, dependent: :delete_all

  # SQL counterpart of Ecosystem::Base.normalize_repository_url for a json_array_elements_text alias u.
  def self.normalized_repository_sql
    "regexp_replace(regexp_replace(lower(trim(u)), '/+$', ''), '^https?://', '')"
  end

  def self.sortable_columns
    {
      'updated_at' => 'updated_at',
      'created_at' => 'created_at',
      'name' => 'name',
      'downloads' => 'downloads',
      'dependent_repos_count' => 'dependent_repos_count',
      'dependent_packages_count' => 'dependent_packages_count',
      'latest_release_published_at' => 'latest_release_published_at',
      'versions_count' => 'versions_count',
      'maintainers_count' => 'maintainers_count',
      'docker_downloads_count' => 'docker_downloads_count',
      'docker_dependents_count' => 'docker_dependents_count',
      'stargazers_count' => "(repo_metadata ->> 'stargazers_count')::text::integer",
      'forks_count' => "(repo_metadata ->> 'forks_count')::text::integer",
      'rank' => "(rankings ->> 'average')::float",
    }
  end

  def self.sort_order(sort:, order:, default: 'updated_at')
    requested_sort = sortable_columns.key?(sort)
    sort_key = requested_sort ? sort : default
    direction = order == 'asc' ? :asc : :desc

    if direction == :asc && DESCENDING_ONLY_SORTS.include?(sort_key)
      sort_name = requested_sort ? sort_key : "the default #{sort_key} sort"
      raise UnsupportedSortDirection, "#{sort_name} only supports descending order"
    end

    column_sort_order(sortable_columns.fetch(sort_key), direction)
  end

  scope :ecosystem, ->(ecosystem) { where(ecosystem: ecosystem.downcase) }
  scope :for_ping, -> { select(:id, :name, :registry_id, :last_synced_at, :rankings, :repository_url, :homepage, :repo_metadata_updated_at) }
  # Keep JSON extraction outside the sort so it runs only for the requested page.
  def self.cards_for_page(page)
    page = page.order(:id)
    page.only(:order, :includes).from(page, :packages).for_cards
  end

  scope :for_cards, -> {
    select(:id, :registry_id, :name, :description, :updated_at, :rankings, :status, :versions_count,
           :latest_release_number, :latest_release_published_at, :dependent_packages_count,
           :dependent_repos_count, :downloads, :downloads_period, :maintainers_count,
           Arel.sql(<<~SQL.squish)).readonly
             json_build_object('funding', packages.metadata -> 'funding') AS metadata,
             (SELECT row_to_json(repo) FROM json_to_record(
               CASE WHEN json_typeof(packages.repo_metadata) = 'object' THEN packages.repo_metadata ELSE '{}'::json END
             ) AS repo(description json, stargazers_count json, host json, metadata json, owner_record json)) AS repo_metadata
           SQL
  }
  scope :for_compact_response, -> {
    # Some PURLs need platform qualifiers, and licenses can fall back to the repository.
    select(:id, :registry_id, :name, :namespace, :ecosystem, :description, :updated_at,
           :latest_release_number, :latest_release_published_at, :repository_url, :dependent_packages_count,
           :dependent_repos_count, :downloads, :downloads_period, :licenses, :status, :critical,
           Arel.sql(<<~SQL.squish)).readonly
             (SELECT row_to_json(repo) FROM json_to_record(
               CASE WHEN json_typeof(packages.repo_metadata) = 'object' THEN packages.repo_metadata ELSE '{}'::json END
             ) AS repo(id json, fork json, license json)) AS repo_metadata,
             CASE
               WHEN lower(ecosystem) = 'arch' THEN json_build_object('arch', metadata -> 'arch', 'pkgbase', metadata -> 'pkgbase')
               WHEN lower(ecosystem) = 'freebsd' THEN json_build_object('origin', metadata -> 'origin', 'abi', metadata -> 'abi')
               WHEN lower(ecosystem) = 'julia' THEN json_build_object('uuid', metadata -> 'uuid')
               WHEN lower(ecosystem) = 'pkgsrc' THEN json_build_object('machine_arch', metadata -> 'machine_arch', 'opsys', metadata -> 'opsys')
               WHEN lower(ecosystem) IN ('alpine', 'adelie', 'postmarketos', 'rpm') THEN json_build_object('architecture', metadata -> 'architecture')
             END AS metadata
           SQL
  }
  scope :for_version_response, ->(tags = Arel.sql("packages.repo_metadata -> 'tags'")) {
    fields = %i[id registry_id name namespace ecosystem repository_url metadata advisories]
    if ENV["SHARED_VERSION_TAGS"] == "true"
      # A metadata-only refresh must not hide embedded tags before the first tag sync.
      join = <<~SQL
        LEFT JOIN repositories ON repositories.id = packages.repository_id
          AND (repositories.tags_synced_at IS NOT NULL OR repositories.metadata_synced_at IS NULL
            OR (SELECT true FROM tags WHERE tags.repository_id = repositories.id LIMIT 1))
      SQL
      joins(join).select(*fields, "repositories.id AS tag_repository_id",
        "GREATEST(packages.updated_at, repositories.updated_at) AS updated_at",
        Arel.sql("CASE WHEN repositories.id IS NULL THEN ? END AS recent_tags", tags))
    else
      select(*fields, :updated_at, Arel.sql("? AS recent_tags", tags))
    end
  }
  scope :declaring_repository, ->(key, urls) {
    where("json_typeof(packages.metadata->:key) = 'array' AND EXISTS (SELECT 1 FROM json_array_elements_text(packages.metadata->:key) u WHERE #{normalized_repository_sql} IN (:urls))",
          key: key, urls: Array(urls).map { |url| Ecosystem::Base.normalize_repository_url(url) })
  }
  scope :namespace, ->(namespace) { where(namespace: namespace) }
  scope :created_after, ->(created_at) { where('created_at > ?', created_at) }
  scope :updated_after, ->(updated_at) { where('updated_at > ?', updated_at) }
  scope :created_before, ->(created_at) { where('created_at < ?', created_at) }
  scope :updated_before, ->(updated_at) { where('updated_at < ?', updated_at) }
  scope :active, -> { where(status: 'active') }
  scope :inactive, -> { where.not(status: 'active') }
  scope :with_repository_url, -> { where("repository_url <> ''") }
  scope :without_repository_url, -> { where(repository_url: [nil, '']) }
  scope :with_homepage, -> { where("homepage <> ''") }
  scope :with_repository_or_homepage_url, -> { where("repository_url <> '' OR homepage <> ''") }
  scope :with_repo_metadata, -> { where('length(packages.repo_metadata::text) > 2') }
  scope :without_repo_metadata, -> { where('length(packages.repo_metadata::text) = 2') }
  scope :with_rankings, -> { where('length(rankings::text) > 2') }
  scope :without_rankings, -> { where('length(rankings::text) = 2') }
  scope :top, -> (percent = 1) { where("(rankings->>'average')::text::float < ?", percent) }
 
  scope :repository_url, ->(url) { where("lower(repository_url) IN (?)", Array(url).compact.map { |u| u.to_s.downcase }) }
  # Debian and Ubuntu keep the packaging repository in repository_url and the upstream project in metadata
  scope :upstream_repository_url, ->(url) { where("lower(metadata->>'upstream_repository_url') IN (?)", Array(url).compact.map { |u| u.to_s.downcase }) }

  scope :name_prefix, ->(prefix) { where("lower(name) LIKE ?", "#{prefix.downcase}%") }
  scope :name_postfix, ->(postfix) { where("lower(name) LIKE ?", "%#{postfix.downcase}") }

  scope :outdated, -> { where('last_synced_at < ?', 1.month.ago) }

  scope :keyword, ->(keyword) { where("keywords @> ARRAY[?]::varchar[]", keyword) }
  scope :without_keywords, -> { where(keywords: '{}') }
  scope :with_keywords, -> { where.not(keywords: '{}') }
  scope :with_licenses, -> { where.not(licenses: [nil, '']) }

  scope :without_maintainerships, -> { includes(:maintainerships).where(maintainerships: {package_id: nil}) }

  scope :with_funding, -> { where("length(packages.metadata ->> 'funding') > 2 OR length(packages.repo_metadata -> 'metadata' ->> 'funding') > 2 OR repo_metadata -> 'owner_record' -> 'metadata' ->> 'has_sponsors_listing' = 'true'") }

  scope :with_issue_metadata, -> { where('length(issue_metadata::text) > 2') }
  scope :without_issue_metadata, -> { where(issue_metadata: nil) }
  scope :sole_maintainer, -> { where("json_array_length(issue_metadata->'maintainers') = 1") }
  scope :order_by_maintainer_count_asc, -> { order(Arel.sql("json_array_length(issue_metadata->'maintainers') ASC NULLS LAST")) }

  scope :frequently_synced, -> { joins(:registry).merge(Registry.frequently_synced) }

  scope :repository_owner, ->(owner) { where("repo_metadata->'owner_record'->>'login' = ?", owner) }

  scope :with_advisories, -> { where("json_array_length(advisories) > 0") }

  after_create :update_rankings_async
  after_update :mark_versions_removed, if: :saved_change_to_removed_status?
  before_destroy :delete_versions_and_dependencies

  def self.with_pypi_name(name)
    normalized_name = name.downcase.gsub(/[-_.]+/, '-')
    where(name: [name, normalized_name]).or(where("metadata->>'normalized_name' = ?", normalized_name))
  end

  def self.with_ecosystem_name(name, ecosystem)
    return with_pypi_name(name) if ecosystem == 'pypi'

    normalized_name = Ecosystem::Base.find(ecosystem.to_s)&.normalized_package_name(name)
    return where(name: name) unless normalized_name

    where(name: [name, normalized_name]).or(where("metadata->>'normalized_name' = ?", normalized_name))
  end

  def self.find_by_normalized_name(name, normalized_name: nil)
    explicit_normalization = normalized_name.present?
    normalized_name ||= name.downcase.gsub(/[-_.]+/, '-')
    pkg = where(name: name).limit(1).take
    pkg = where(name: normalized_name).limit(1).take if pkg.nil? && normalized_name != name
    if pkg.nil?
      matches = where("packages.metadata->>'normalized_name' = ?", normalized_name).limit(explicit_normalization ? 2 : 1).to_a
      pkg = matches.first if matches.one?
    end
    return pkg if explicit_normalization

    legacy_normalized_name = name.downcase.tr('_.', '--')
    if pkg.nil? && legacy_normalized_name != normalized_name
      pkg = where(name: legacy_normalized_name).limit(1).take
      pkg = where("packages.metadata->>'normalized_name' = ?", legacy_normalized_name).limit(1).take if pkg.nil?
    end
    pkg
  end

  def self.find_by_normalized_name!(name, **options)
    project = find_by_normalized_name(name, **options)
    raise ActiveRecord::RecordNotFound if project.nil?
    project
  end

  def self.keywords
    Rails.cache.fetch("packages_keywords", expires_in: 1.week) do
      Package.connection.select_rows("SELECT keywords, COUNT(keywords) AS keywords_count FROM (SELECT id, unnest(keywords) AS keywords FROM packages WHERE status = 'active') AS foo GROUP BY keywords ORDER BY keywords_count DESC, keywords ASC LIMIT 50000;").reject{|k,v| k.blank?}
    end
  end

  def self.related_keywords(keyword)
    (keyword(keyword).limit(5000).pluck(:keywords).flatten - [keyword]).tally.sort_by { |_, v| -v }.first(100)
  end

  def self.sync_least_recent_async
    return if Sidekiq::Queue.new('critical').size > 10_000
    Package.active.outdated.frequently_synced.where.not(registry_id: Registry.throttled_ids).order('RANDOM()').limit(4000).select('packages.id, packages.last_synced_at, packages.registry_id, packages.rankings').each(&:sync_async)
  end

  def self.sync_least_recent_top_async
    return if Sidekiq::Queue.new('critical').size > 10_000
    Package.active.frequently_synced.order('RANDOM()').top(1).where('packages.last_synced_at < ?', POPULAR_SYNC_COOLDOWN.ago).select('packages.id, packages.last_synced_at, packages.registry_id, packages.rankings').limit(500).each(&:sync_async)
  end

  def self.check_statuses_async
    return if Sidekiq::Queue.new('default').size > 20_000
    cutoff = 5.weeks.ago
    due = Package.where('packages.last_status_checked_at IS NULL OR packages.last_status_checked_at < ?', cutoff)
      .select(:id, :registry_id)
    deprecated = due.where(status: 'deprecated', registry: Registry.frequently_synced.where('LOWER(ecosystem) = ?', 'npm'))
      .where('packages.last_synced_at IS NULL OR packages.last_synced_at < ?', cutoff)
      .limit(100).to_a
    deprecated.each(&:check_status_async)

    due.frequently_synced.active.where.not(registries: { ecosystem: 'rpm' })
      .where('packages.last_synced_at < ?', cutoff)
      .limit(1000 - deprecated.size).each(&:check_status_async)
  end

  def self.sync_download_counts_async
    return if Sidekiq::Queue.new('default').size > 20_000
    Package.active.frequently_synced
            .where(downloads: nil)
            .where(ecosystem: ['cargo','clojars','conda','hackage','hex','homebrew','julia','nuget','packagist','puppet','rubygems','pypi'])
            .limit(1000).select('packages.id, packages.last_synced_at, packages.registry_id, packages.rankings').each(&:sync_async)
  end

  def self.sync_maintainers_async
    return if Sidekiq::Queue.new('default').size > 20_000
    Package.active.frequently_synced
            .without_maintainerships
            .where(ecosystem: ['cargo','clojars','cpan','cran','elpa','hackage','hex','npm','nuget','packagist','pypi','rubygems','racket','spack'])
            .order('last_synced_at desc nulls last')
            .limit(1000).select('packages.registry_id, packages.id').each(&:sync_maintainers_async)
  end

  def self.update_rankings_async
    return if Sidekiq::Queue.new('default').size > 20_000
    Package.active.without_rankings.order('last_synced_at desc nulls last').limit(1000).select('packages.id').each(&:update_rankings_async)
  end

  def to_param
    name
  end

  def description_with_fallback
    read_attribute(:description).presence || repo_metadata && repo_metadata['description']
  end

  def language
    return read_attribute(:language) || repo_metadata && repo_metadata['language']
  end

  def update_dependent_package_ids
    version_ids = Version.joins(:package).where(packages: { registry_id: registry_id }).select(:id)
    names = [name]
    normalized_name = registry.ecosystem_class.normalized_package_name(name)
    if normalized_name && self.class.dependency_package_id(registry_id, registry.ecosystem, normalized_name) == id
      names << normalized_name
    end
    unlinked_dependencies_named(names.uniq)
      .where(version_id: version_ids)
      .in_batches.update_all(package_id: id)
  end

  def unlinked_dependencies_named(names)
    # A bound ecosystem would hide the value from the planner, which needs it to use a partial index.
    ecosystem = Dependency.connection.quote(registry.ecosystem)
    Dependency.where(package_id: nil, package_name: names).where("dependencies.ecosystem = #{ecosystem}")
  end

  def self.dependency_package_id(registry_id, ecosystem, name)
    if ecosystem.casecmp?('pypi') && name&.include?('[')
      return PypiExtraLinks.resolve(registry_id, [name])[name]
    end
    packages = where(registry_id: registry_id)
    normalized_name = Ecosystem::Base.find(ecosystem)&.normalized_package_name(name)
    return packages.where(name: name).pick(:id) unless normalized_name

    packages.select(:id).find_by_normalized_name(name, normalized_name: normalized_name)&.id
  end

  def update_dependent_packages_count
    update(dependent_packages_count: Dependency.where(package_id: id).joins(:version).count('distinct(versions.package_id)'))
  end

  def update_dependent_packages_count_async
    UpdateDependentPackagesCountWorker.perform_async(id)
  end

  def update_dependent_packages_details
    update_dependent_package_ids
    update_dependent_packages_count
    update_top_dependent_packages
  end

  def update_top_dependent_packages
    if dependent_packages_count.to_i <= TopDependentPackage::THRESHOLD
      top_dependent_packages.delete_all
      return
    end

    ids = latest_dependent_packages.pluck(:id)
    rows = TopDependentPackage::SORTS.map do |key, cfg|
      top = Package.where(id: ids).order(Arel.sql(cfg[:order])).limit(TopDependentPackage::LIMIT).pluck(:id)
      { package_id: id, sort: key, dependent_ids: top, updated_at: Time.current }
    end
    TopDependentPackage.upsert_all(rows, unique_by: [:package_id, :sort])
  end

  def update_maintainers_count
    update(maintainers_count: maintainerships.count)
  end

  def dependent_packages(kind: nil)
    sub = Dependency.where(package_id: id).joins(:version)
    sub = sub.where(dependencies: { kind: kind }) if kind.present?
    Package.where(id: sub.select('versions.package_id'))
  end

  def latest_dependent_packages(kind: nil)
    sub = Dependency.where(package_id: id).joins(:version).where(versions: { latest: true })
    sub = sub.where(dependencies: { kind: kind }) if kind.present?
    Package.where(id: sub.select('versions.package_id'))
  end

  def dependent_package_kinds
    Dependency.where(package_id: id).joins(:version).group(:kind).count('DISTINCT versions.package_id')
  end

  def latest_dependent_package_kinds
    Dependency.where(package_id: id).joins(:version).where(versions: { latest: true }).group(:kind).count('DISTINCT versions.package_id')
  end

  def install_command
    registry.ecosystem_instance.install_command(self)
  end

  def registry_url
    registry.ecosystem_instance.registry_url(self)
  end

  def check_status_url
    registry.ecosystem_instance.check_status_url(self)
  end

  def documentation_url
    registry.ecosystem_instance.documentation_url(self)
  end

  def download_url
    registry.ecosystem_instance.download_url(self, latest_release_version || latest_version)
  end

  # One indexed lookup; latest_version loads every version of the package
  def latest_release_version
    return if latest_release_number.blank?

    versions.active.find_by(number: latest_release_number)
  end

  def archive_basename
    return if download_url.blank?
    File.basename(download_url)
  end

  def purl
    registry.purl(self)
  end

  LIVE_EVENT_ATTRS = [:id, :name, :ecosystem, :description, :homepage, :licenses, :normalized_licenses,
                      :repository_url, :keywords_array, :namespace, :versions_count, :first_release_published_at,
                      :latest_release_published_at, :latest_release_number, :latest_published_release_number, :last_synced_at, :created_at,
                      :updated_at, :dependent_packages_count, :downloads, :downloads_period,
                      :dependent_repos_count, :rankings, :docker_dependents_count, :docker_downloads_count,
                      :status, :critical].freeze
  LIVE_EVENT_METHODS = [:registry_url, :install_command, :documentation_url, :purl, :docker_usage_url,
                        :usage_url, :dependent_repositories_url, :funding_links].freeze

  def as_live_event_json
    as_json(only: LIVE_EVENT_ATTRS, methods: LIVE_EVENT_METHODS)
  end

  def packages_api_url
    "https://packages.ecosyste.ms/api/v1/registries/#{registry.name}/packages/#{ERB::Util.url_encode(name)}"
  end

  def live_event_payload(event:, version: nil)
    payload = {
      event: event,
      registry: registry.name,
      registry_url: "https://packages.ecosyste.ms/api/v1/registries/#{registry.name}",
      package_url: packages_api_url,
      package: as_live_event_json
    }
    if version
      payload[:version_url] = "#{packages_api_url}/versions/#{ERB::Util.url_encode(version.number)}"
      payload[:version] = version.as_live_event_json
    end
    payload
  end

  def emit_new_package_event
    return unless LiveEvent.enabled?
    LiveEvent.emit(live_event_payload(event: 'package.created'))
  rescue StandardError => e
    Rails.logger.warn("LiveEvent package.created failed for #{registry&.name}/#{name}: #{e.class}: #{e.message}")
  end

  def emit_new_version_events(version_records)
    return unless LiveEvent.enabled?
    return if version_records.blank?
    events = version_records.map do |v|
      v.package = self
      live_event_payload(event: 'version.created', version: v)
    end
    LiveEvent.emit(events)
  rescue StandardError => e
    Rails.logger.warn("LiveEvent version.created failed for #{registry&.name}/#{name}: #{e.class}: #{e.message}")
  end

  def update_details
    set_latest_on_latest_version
    normalize_licenses
    set_latest_release_published_at
    set_latest_release_number
    set_latest_published_release_number
    set_first_release_published_at
    combine_keywords_and_topics
    saved = save if changed?
    registry.ecosystem_instance.sync_subpackages_async(self) if saved && saved_change_to_latest_release_number?
    saved
  end

  def update_details_async
    UpdateDetailsWorker.perform_async(id)
  end

  def latest_version
    @latest_version ||= dist_tag_latest_version || latest_version_from(versions.active.to_a)
  end

  def latest_published_version
    @latest_published_version ||= newest_version_in(versions.reject(&:opam_archived?))
  end

  def dist_tag_latest_version
    return unless metadata.is_a?(Hash)

    tag = metadata.dig('dist-tags', 'latest')
    return if tag.blank?

    versions.active.find_by(number: tag)
  end

  def latest_stable_version
    @latest_stable_version ||= newest_version_in(versions.active.reject(&:opam_archived?).select(&:stable?))
  end

  # Mixed formats can switch to date comparisons mid-sort. Opam has its own comparator.
  def use_version_extrema?(releases)
    return false if ecosystem == 'opam'

    releases.all? { |release| release.number.to_s.length <= Vers::Version::MAX_LENGTH && release.valid_number? }
  end

  def newest_version_in(releases)
    use_version_extrema?(releases) ? releases.min : releases.sort.first
  end

  # latest_version's rules applied to versions already in memory, so callers can preload many packages at once
  def latest_version_from(loaded_versions)
    active = loaded_versions.select { |version| version.status.nil? }
    tag = metadata.dig('dist-tags', 'latest') if metadata.is_a?(Hash)
    tagged = active.find { |version| version.number == tag } if tag.present?
    unarchived = active.reject(&:opam_archived?)
    tagged || newest_version_in(unarchived.select(&:stable?)) || newest_version_in(unarchived)
  end

  # Packages whose versions all have a status (e.g. every release deprecated) or are all archived have no
  # latest_version, so use the newest version's date rather than updated_at, which moves on every sync
  def set_latest_release_published_at
    release = latest_version || latest_published_version || versions.sort.first
    self.latest_release_published_at = (release.try(:published_at).presence || updated_at)
  end

  def set_latest_release_number
    self.latest_release_number = latest_version.try(:number)
  end

  def set_latest_published_release_number
    self.latest_published_release_number = latest_published_version.try(:number)
  end

  def set_latest_on_latest_version
    versions.where(latest: [true, nil]).update_all(latest: false)
    reload
    latest_version.update(latest: true) if latest_version
  end

  def first_version
    releases = versions.to_a
    use_version_extrema?(releases) ? releases.max : releases.sort.last
  end

  def set_first_release_published_at
    self.first_release_published_at = first_version.try(:published_at)
  end

  def combine_keywords_and_topics
    self.keywords = ((keywords_array||[]) + topics_array).uniq.compact.reject(&:blank?)
  end

  def topics_array
    return [] unless repo_metadata.present?
    repo_metadata['topics'] || []
  end

  def normalize_licenses
    self.normalized_licenses = LicenseNormalization.normalize(licenses)
  end

  def licenses
    read_attribute(:licenses).presence || repo_metadata && repo_metadata['license']
  end

  def license_expression
    LicenseNormalization.expression(licenses, multiple: multiple_licenses_operator)
  end

  # Maven lists every license a project may be used under, so several licenses mean the user can pick any of them
  # https://maven.apache.org/ref/current/maven-model/maven.html
  def multiple_licenses_operator
    'OR' if ecosystem == 'maven'
  end

  def sync
    return if registry.read_only?

    result = RegistryMetrics.sync(registry.ecosystem, 'by_id', self) do |observe|
      registry.ecosystem_instance.sync_existing_package(self, &observe)
    end
    return if result.nil? # The registry deferred the sync or already handled the status check.

    check_status(after_failed_sync: true) unless result
  end

  def sync_cooldown
    rank = rankings&.fetch('average', nil)
    rank && rank < 1 ? POPULAR_SYNC_COOLDOWN : SYNC_COOLDOWN
  end

  def next_sync_at
    last_synced_at + sync_cooldown if last_synced_at
  end

  def sync_async
    return if next_sync_at && next_sync_at > Time.current
    return if registry&.read_only? || registry&.sync_in_batches?
    SyncPackageByIdWorker.perform_async(registry_id, id)
  end

  def sync_npm_change_async
    return if registry.read_only?
    # Coalesce bursts under the same job lock as recent release polling.
    at = 1.minute.from_now
    at = [at, last_synced_at + 10.minutes].max if last_synced_at
    SyncPackageWorker.perform_at(at, registry_id, name, true)
  end

  def update_versions
    ecosystem = registry.ecosystem_instance
    package_metadata = ecosystem.package_metadata(name)
    return ecosystem.handle_missing_package(name) unless package_metadata
    ecosystem.with_package_sync_lock(package_metadata) do
      if ecosystem.is_a?(Ecosystem::Huggingface)
        lock!
        return unless ecosystem.current_model?(self, package_metadata)
      end
      if ecosystem.is_a?(Ecosystem::Packagist)
        update!(status: package_metadata.fetch(:status), metadata: metadata.to_h.except('packagist_removed_at').merge(package_metadata.fetch(:metadata).slice('malware', 'packagist_snapshot', 'abandoned')))
      end
      if ecosystem.is_a?(Ecosystem::Packagist) || ecosystem.is_a?(Ecosystem::Deb) || ecosystem.is_a?(Ecosystem::Conda)
        existing_numbers = versions.pluck(:number).to_set
      end
      known_numbers = ecosystem.is_a?(Ecosystem::Go) ? versions.pluck(:number) : existing_numbers
      versions_metadata = ecosystem.versions_metadata(package_metadata, known_numbers || [])
      ecosystem.update_existing_versions(self, versions_metadata)

      created_versions = []
      versions_metadata.each do |version|
        if existing_numbers
          next if existing_numbers.include?(version[:number])
          v = nil
        elsif version[:integrity].present?
          v = versions.find{|ver| ver.integrity == version[:integrity] }
        else
          v = versions.find{|ver| ver.number == version[:number] }
        end
        begin
          if v
            version = version.except(:published_at) if self.ecosystem == 'opam' && version[:published_at].nil?
            v.registry_id = registry_id
            metadata_key = version.key?(:metadata) ? :metadata : 'metadata'
            if version.key?(metadata_key)
              version = version.merge(metadata_key => ecosystem.merge_version_metadata(v.metadata, version[metadata_key]))
            end
            v.assign_attributes(version)
            v.save(validate: false)
          else
            created = versions.create(version)
            created_versions << created if created.persisted?
          end
        rescue ActiveRecord::RecordNotUnique
          Rails.logger.warn("Version not unique: #{version[:number]}")
        end
      end
      update_columns(versions_count: versions.count, versions_updated_at: Time.now)
      if self.ecosystem == 'opam'
        update_columns(metadata: (metadata || {}).merge('archived' => package_metadata.dig(:metadata, :archived)))
      elsif self.ecosystem == 'npm'
        update_columns(metadata: (metadata || {}).merge('dist-tags' => package_metadata.dig(:metadata, 'dist-tags')))
      end
      update_details
      ecosystem.after_package_sync { emit_new_version_events(created_versions) }
    end
  end

  def update_versions_async
    return if registry.read_only?

    UpdateVersionsWorker.perform_async(id)
  end

  def update_integrities_async
    return if versions.first.try(:download_url).blank?
    versions.each_instance(&:update_integrity_async)
  end

  def status
    val = read_attribute(:status)
    val == 'active' ? nil : val
  end

  def saved_change_to_removed_status?
    saved_change_to_attribute?(:status) && read_attribute(:status) == 'removed'
  end

  def mark_versions_removed
    versions.update_all(status: 'removed', updated_at: Time.current)
  end

  # There are no foreign keys to cascade, so clear rows that would otherwise keep this package's id
  def delete_versions_and_dependencies
    version_ids = Version.where(package_id: id).select(:id)
    Dependency.where(version_id: version_ids).delete_all
    Version.where(package_id: id).delete_all
    Dependency.where(package_id: id).update_all(package_id: nil)
  end

  def check_status(after_failed_sync: false, importer: registry.ecosystem_instance)
    return registry.sync_package(name, force: true) if registry.syncs_package_status?

    result = importer.check_status(self)
    timestamps = { last_status_checked_at: Time.current }
    next_status = result == false ? self[:status] : (result || 'active')
    # Give failed imports the usual retry interval while the package remains in the active queue.
    timestamps[:last_synced_at] = timestamps[:last_status_checked_at] if after_failed_sync && next_status == 'active'
    return update_columns(timestamps) if result == false

    update(timestamps.merge(status: next_status))
  end

  def check_status_async
    CheckPackageStatusWorker.perform_async(registry_id, id)
  end

  def repository_or_homepage_url
    repository_url.presence || homepage
  end

  def self.update_repo_metadata_async
    cursor = REDIS.get(REPO_METADATA_REFRESH_CURSOR_KEY).to_i
    packages, next_cursor = repo_metadata_refresh_batch(after_id: cursor)
    packages.each_with_index do |package, index|
      package.update_repo_metadata_async(wait: index * REPO_METADATA_REFRESH_INTERVAL)
    end
    REDIS.set(REPO_METADATA_REFRESH_CURSOR_KEY, next_cursor)
  end

  def self.repo_metadata_refresh_batch(after_id:, batch_size: REPO_METADATA_REFRESH_BATCH_SIZE, scan_size: REPO_METADATA_REFRESH_SCAN_SIZE)
    max_id = maximum(:id)
    return [[], 0] unless max_id

    after_id = 0 if after_id >= max_id
    scan_end = [after_id + scan_size, max_id].min
    packages = with_repository_or_homepage_url
      .where(id: (after_id + 1)..scan_end)
      .where('repo_metadata_updated_at IS NULL OR repo_metadata_updated_at < ?', REPO_METADATA_REFRESH_MAX_AGE.ago)
      .order(:id)
      .limit(batch_size)
      .select('packages.id, packages.repository_url, packages.homepage')
      .to_a

    next_cursor = packages.length == batch_size ? packages.last.id : scan_end
    next_cursor = 0 if next_cursor >= max_id
    [packages, next_cursor]
  end

  def refresh_repo_metadata_if_stale
    return if repo_metadata_updated_at && repo_metadata_updated_at > 24.hours.ago

    update_repo_metadata_async
  end

  def update_repo_metadata_async(wait: nil)
    return if repository_or_homepage_url.blank?
    if wait
      UpdateRepoMetadataWorker.perform_in(wait, id)
    else
      UpdateRepoMetadataWorker.perform_async(id)
    end
  end

  def assign_repository_id
    self.repository_id = Repository.snapshot_id(repo_metadata)
  end

  def update_repo_metadata
    if repository_or_homepage_url.blank?
      update(repo_metadata: nil)
      return
    end
    started_at = Time.current
    repo_metadata = fetch_repo_metadata
    if repo_metadata.present?
      tags = fetch_tags(repo_metadata)
      owner = fetch_owner(repo_metadata)
      repo_metadata.merge!({'owner_record' => owner}) if owner
    end

    with_lock do
      return if repo_metadata_updated_at && repo_metadata_updated_at > started_at

      if repo_metadata.blank?
        update(repo_metadata_updated_at: started_at)
        return
      end

      synced_tags = Repository.sync_snapshot(repo_metadata, tags, started_at)
      if tags
        repo_metadata['tags'] = synced_tags
      elsif repo_metadata['host'].present?
        same_repo = repo_metadata['id'].present? && repo_metadata['id'] == self.repo_metadata&.dig('id')
        repo_metadata['tags'] = (same_repo && self.repo_metadata['tags']) || []
      end
      update!(repo_metadata: repo_metadata, repo_metadata_updated_at: started_at)
    end
    ping_issues
    ping_commits
    update_issue_metadata
  end

  def ping_repo
    return if repository_or_homepage_url.blank?
    if repo_metadata.blank?
      fetch_repo_metadata
    else
      connection = Faraday.new 'https://repos.ecosyste.ms' do |builder|
        builder.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
        builder.use Faraday::FollowRedirects::Middleware
        builder.response :json
        builder.request :json
        builder.request :instrumentation
        builder.adapter Faraday.default_adapter, accept_encoding: "gzip"
      end
  
      response = connection.get("/api/v1/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}/ping")
    end
  rescue
    nil
  end

  def ping_usage
    ecosystems_api_get("https://repos.ecosyste.ms/api/v1/usage/#{ecosystem}/#{name}/ping")
  end

  def fetch_repo_metadata
    url = repository_or_homepage_url
    return if url.blank?

    json = fetch_repo_metadata_lookup(url)
    return json if json

    redirect_url = repo_metadata_redirect_url(url)
    return {} unless redirect_url

    fetch_repo_metadata_lookup(redirect_url) || {}
  end

  def upstream_id_from_metadata(data = metadata)
    return unless data.is_a?(Hash) && data['upstream_repository_url'].present?

    id = data['upstream_repository_id']
    id if Repository.valid_id?(id)
  end

  def assign_clickhouse_upstream_repository_id
    self.clickhouse_upstream_repository_id = upstream_id_from_metadata if %w[deb debian ubuntu].include?(ecosystem.to_s.downcase)
  end

  def update_upstream_metadata(data)
    update_columns(metadata: data, clickhouse_upstream_repository_id: upstream_id_from_metadata(data), updated_at: Time.current)
  end

  def resolve_upstream_repository_id
    url = metadata.to_h['upstream_repository_url']
    return if url.blank? || Repository.valid_id?(metadata['upstream_repository_id'])

    upstream_id = Repository.snapshot_id(fetch_repo_metadata_lookup(url))
    return unless upstream_id

    with_lock do
      next unless metadata.to_h['upstream_repository_url'] == url
      next if Repository.valid_id?(metadata['upstream_repository_id'])

      update_upstream_metadata(metadata.merge('upstream_repository_id' => upstream_id))
    end
  end

  def fetch_repo_metadata_lookup(url)
    ecosystems_api_get(
      'https://repos.ecosyste.ms/api/v1/repositories/lookup',
      params: { url: url },
      raise_on_error: true
    )
  rescue EcosystemsApiClient::RequestError => error
    raise unless [400, 404, 410, 422].include?(error.status)
    nil
  end

  def repo_metadata_redirect_url(url)
    return unless repo_metadata_fallback_url?(url)

    uri = URI.parse(url)
    address = repo_metadata_fallback_addresses(uri.hostname).first
    return unless address

    connection = Faraday.new do |builder|
      builder.request :instrumentation
      # Connect to the address that was checked, whatever a later DNS answer says.
      builder.adapter(:net_http) { |http| http.ipaddr = address }
    end
    response = connection.head(url)
    return unless [301, 302, 307, 308].include?(response.status)
    response.headers['location'].presence
  rescue Faraday::Error, URI::InvalidURIError
    nil
  rescue ArgumentError => error
    raise unless error.message == 'invalid byte sequence in UTF-8'
    nil
  end

  def repo_metadata_fallback_url?(url)
    uri = URI.parse(url)
    uri.is_a?(URI::HTTP) && uri.host.present?
  rescue URI::InvalidURIError
    false
  end

  NON_PUBLIC_RANGES = %w[0.0.0.0/8 100.64.0.0/10 ::/128].map { |range| IPAddr.new(range) }.freeze

  # Homepage URLs come from package publishers, so a host with any non-public address is refused.
  def repo_metadata_fallback_addresses(host)
    addresses = Addrinfo.getaddrinfo(host, nil, nil, :STREAM, timeout: 2).map { |info| IPAddr.new(info.ip_address).native }.uniq
    return [] unless addresses.all? { |address| public_address?(address) }

    addresses.sort_by { |address| address.ipv4? ? 0 : 1 }.map(&:to_s)
  rescue SocketError, IPAddr::Error
    []
  end

  def public_address?(address)
    return false if address.loopback? || address.private? || address.link_local?

    NON_PUBLIC_RANGES.none? { |range| range.include?(address) }
  end

  attr_writer :response_tags

  def response_repo_metadata
    @response_tags ? repo_metadata.merge("tags" => @response_tags) : repo_metadata
  end

  def each_version_tag
    tags = has_attribute?(:recent_tags) ? recent_tags : @response_tags || (repo_metadata && repo_metadata['tags'])
    return unless tags.is_a?(Array)

    tags.each do |tag|
      next unless tag.is_a?(Hash) && tag['name'].is_a?(String)

      yield tag['name'].delete_prefix('v'), tag
    end
  end

  def tags_by_version
    index = {}
    each_version_tag { |number, tag| index[number] ||= tag }
    index
  end

  def fetch_tags(repo_metadata)
    return if repository_or_homepage_url.blank?
    return if repo_metadata['host'].blank?

    tags = ecosystems_api_get("https://repos.ecosyste.ms/api/v1/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}/tags?per_page=1000")
    tags if tags.is_a?(Array)
  rescue
    nil
  end

  def fetch_owner(repo_metadata)
    return if repository_or_homepage_url.blank?
    return if repo_metadata['host'].blank?

    host = repo_metadata.dig('host', 'name')
    owner = repo_metadata['owner']
    return if host.blank? || owner.blank?

    url = "https://repos.ecosyste.ms/api/v1/hosts/#{host}/owners/#{owner}"
    Rails.cache.fetch(['repo-owner', url], expires_in: 5.minutes, skip_nil: true) do
      record = ecosystems_api_get(url)
      record if record.is_a?(Hash) && record.present?
    end
  rescue
    nil
  end

  def repos_url
    return if repo_metadata.blank?
    return if repo_metadata['host'].blank?
    "https://repos.ecosyste.ms/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name'].gsub('.', '%2E')}"
  end

  def repos_api_url
    return if repo_metadata.blank?
    return if repo_metadata['host'].blank?
    "https://repos.ecosyste.ms/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name'].gsub('.', '%2E')}"
  end

  def usage_url
    "https://repos.ecosyste.ms/usage/#{ecosystem}/#{to_param}"
  end

  def dependent_repositories_url
    "https://repos.ecosyste.ms/api/v1/usage/#{ecosystem}/#{to_param}/dependencies"
  end

  def fetch_dependent_repos(page = 1)
    ecosystems_api_get("https://repos.ecosyste.ms/api/v1/usage/#{ecosystem}/#{to_param}/dependencies?per_page=1000&page=#{page}")
  rescue
    nil
  end

  def fetch_dependent_repos_count
    ecosystems_api_get("https://repos.ecosyste.ms/api/v1/usage/#{ecosystem}/#{to_param}?per_page=1")
  rescue
    nil
  end

  def update_dependent_repos_count
    update_dependent_packages_details
    json = fetch_dependent_repos_count
    return if json.blank?
    return unless json.is_a?(Hash)

    update(dependent_repos_count: json['dependents_count'])
    update_rankings
  end

  def update_issue_metadata
    return if repo_metadata.blank?
    return if repo_metadata['host'].blank?

    issue_metadata = fetch_issue_metadata
    return if issue_metadata.blank?

    update(issue_metadata: issue_metadata)
  end

  def ping_issues
    return if repo_metadata.blank?
    return if repo_metadata['host'].blank?

    ping_repository_service("https://issues.ecosyste.ms/api/v1/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}/ping")
  end

  def fetch_issue_metadata
    return if repo_metadata.blank?
    
    json = ecosystems_api_get("https://issues.ecosyste.ms/api/v1/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}")
    return nil unless json
    
    json.except('full_name', 'host', 'owner','html_url', 'issue_authors', 'repository_url', 'issue_labels_count', 'pull_request_labels_count', 
      'issue_author_associations_count', 'pull_request_author_associations_count', 'pull_request_authors', 'past_year_issue_labels_count', 'past_year_pull_request_labels_count', 
      'past_year_issue_author_associations_count', 'past_year_pull_request_author_associations_count', 'past_year_issue_authors', 'past_year_pull_request_authors',
      'created_at', 'updated_at', 'status')
  rescue
    nil
  end

  def load_rankings
    rankings = {
      downloads: registry.top_percentage_for(self, :downloads),
      dependent_repos_count: registry.top_percentage_for(self, :dependent_repos_count),
      dependent_packages_count: registry.top_percentage_for(self, :dependent_packages_count),
      stargazers_count: registry.top_percentage_for_json(self, 'stargazers_count'),
      forks_count: registry.top_percentage_for_json(self, 'forks_count'),
      docker_downloads_count: registry.top_percentage_for(self, :docker_downloads_count)
    }
    values = rankings.keys.index_with do |field|
      REPO_METADATA_RANKED_FIELDS.include?(field) ? repo_metadata&.dig(field.to_s) : send(field)
    end
    self.class.with_average_ranking(rankings, values)
  rescue 
    nil # handle database query error
  end

  # Shared with Registry#update_rankings so both paths average the same way
  def self.with_average_ranking(rankings, values)
    # 0% with a zero value means every package ties at zero, which says nothing about this one
    scored = rankings.reject do |field, percentage|
      percentage.nil? || (percentage.zero? && values[field].to_i.zero?)
    end
    rankings.merge(average: scored.any? ? scored.values.sum / scored.length.to_f : 100)
  end

  def update_rankings
    new_rankings = load_rankings
    return if new_rankings.nil?
    update(rankings: new_rankings) if rankings != new_rankings
  end

  def update_rankings_async
    UpdateRankingsWorker.perform_async(id)
  end

  def funding_links
    (package_funding_links + repo_funding_links + owner_funding_links).uniq
  end

  def funding_domains
    funding_links.map{|l| URI.parse(l).host.sub(/^www\./, '') rescue nil }.uniq.compact
  end

  def package_funding_links
    return [] if metadata.blank? || metadata["funding"].blank?
    funding_array = metadata["funding"].is_a?(Array) ? metadata["funding"] : [metadata["funding"]] 
    funding_array.map{|f| f.is_a?(Hash) ? f['url'] : f }
  end

  def owner_funding_links
    return [] if repo_metadata.blank? || repo_metadata['owner_record'].blank? ||  repo_metadata['owner_record']["metadata"].blank?
    return [] unless repo_metadata['owner_record']["metadata"]['has_sponsors_listing']
    ["https://github.com/sponsors/#{repo_metadata['owner_record']['login']}"]
  rescue
    []
  end

  def repo_funding_links
    return [] if repo_metadata.blank? || repo_metadata['metadata'].blank? ||  repo_metadata['metadata']["funding"].blank?
    return [] if repo_metadata['metadata']["funding"].is_a?(String)
    repo_metadata['metadata']["funding"].map do |key,v|
      next if v.blank?
      case key
      when "github"
        github_funding_usernames(v).map{|username| "https://github.com/sponsors/#{username}" }
      when "tidelift"
        "https://tidelift.com/funding/github/#{v}"
      when "community_bridge"
        "https://funding.communitybridge.org/projects/#{v}"
      when "issuehunt"
        "https://issuehunt.io/r/#{v}"
      when "open_collective"
        "https://opencollective.com/#{v}"
      when "ko_fi"
        "https://ko-fi.com/#{v}"
      when "liberapay"
        "https://liberapay.com/#{v}"
      when "custom"
        v
      when "otechie"
        "https://otechie.com/#{v}"
      when "patreon"
        "https://patreon.com/#{v}"
      when "polar"
        "https://polar.sh/#{v}"
      when 'buy_me_a_coffee'
        "https://buymeacoffee.com/#{v}"
      when 'thanks_dev'
        "https://thanks.dev/#{v}"
      else
        v
      end
    end.flatten.compact
  end

  def github_funding_usernames(value)
    Array(value).flat_map { |username| username.to_s.split(",") }.map(&:strip).reject(&:blank?).first(4)
  end

  def stars
    repo_metadata['stargazers_count'] if repo_metadata.present?
  end

  alias_method :stargazers_count, :stars

  def forks
    repo_metadata['forks_count'] if repo_metadata.present?
  end

  alias_method :forks_count, :forks

  def commit_stats
    repo_metadata['commit_stats'] if repo_metadata.present?
  end

  def commits_url
    return unless repo_metadata.present?
    "https://commits.ecosyste.ms/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}"
  end

  def commits_api_url
    return unless repo_metadata.present?
    "https://commits.ecosyste.ms/api/v1/hosts/#{repo_metadata['host']['name']}/repositories/#{repo_metadata['full_name']}"
  end

  def ping_commits
    return unless repo_metadata.present?
    ping_repository_service("#{commits_api_url}/ping")
  end

  def ping_repository_service(url)
    RepositoryPingCooldown.run(url) { ecosystems_api_get(url, status_only: true) }
  end

  def fetch_commit_stats
    return unless commits_api_url.present?
    ecosystems_api_get(commits_api_url)
  rescue
    nil
  end

  # Fetches commit stats from the commits service and stores in repo_metadata['commit_stats']
  # This provides an alternative to relying on the repos service to load commit data
  def update_commit_stats
    return unless repo_metadata.present?
    
    commit_stats = fetch_commit_stats
    if commit_stats.present?
      updated_metadata = repo_metadata.deep_dup
      updated_metadata['commit_stats'] = commit_stats
      update(repo_metadata: updated_metadata)
    end
  end

  def has_repository_stats?
    issue_metadata.present? || commit_stats.present? || repo_metadata&.dig('commit_stats').present?
  end

  def repository_committers_count
    safe_to_int(commit_stats&.dig('total_committers') || repo_metadata&.dig('commit_stats', 'total_committers'))
  end

  def repository_issue_authors_count
    safe_to_int(issue_metadata&.dig('past_year_issue_authors_count'))
  end

  def repository_pr_authors_count
    safe_to_int(issue_metadata&.dig('past_year_pull_request_authors_count'))
  end

  def repository_issues_count
    safe_to_int(issue_metadata&.dig('past_year_issues_count'))
  end

  def repository_prs_count
    safe_to_int(issue_metadata&.dig('past_year_pull_requests_count'))
  end

  def repository_maintainers_count
    issue_metadata&.dig('maintainers')&.length
  end

  def repository_active_maintainers_count
    issue_metadata&.dig('active_maintainers')&.length
  end

  def repository_dds_score
    dds_raw = issue_metadata&.dig('dds') || commit_stats&.dig('dds') || repo_metadata&.dig('commit_stats', 'dds')
    dds_raw.to_f if dds_raw.present?
  end

  def repository_host_name
    repo_metadata&.dig('host', 'name')
  end

  def safe_to_int(value)
    return nil if value.nil?
    return value if value.is_a?(Integer)
    return value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)
    nil
  end
  
  def sync_maintainers
    registry.sync_maintainers(self)
  end

  def sync_maintainers_async
    return if registry.read_only?

    SyncMaintainersWorker.perform_async(id) if registry.maintainers_supported?
  end

  def related_packages
    siblings = registry.packages.where.not(id: id)
    return siblings.none unless repository_id || repository_url.present?
    return siblings.repository_url(repository_url) unless repository_id

    linked = siblings.where(repository_id: repository_id)
    return linked if repository_url.blank?

    linked.or(siblings.where(repository_id: nil).repository_url(repository_url))
  end

  def advisories_url
    "https://advisories.ecosyste.ms/advisories?ecosystem=#{ecosystem}&package_name=#{to_param}"
  end

  def advisories_api_url
    "https://advisories.ecosyste.ms/api/v1/advisories?ecosystem=#{ecosystem}&package_name=#{to_param}"
  end

  def fetch_advisories(url, headers, &block)
    ecosystems_api_get(url, headers: headers, &block)
  rescue StandardError
    nil
  end

  def update_advisories
    url = advisories_api_url
    key = ['advisory-etag', id]
    validator = Rails.cache.read(key, version: cache_key_with_version)
    headers = {}
    headers['If-None-Match'] = validator[:etag] if validator && validator[:url] == url
    etag = nil
    fetched = fetch_advisories(url, headers) do |response|
      if response.status == 304 && headers.any?
        Rails.cache.write(advisory_refresh_key, validator[:revisions], expires_at: validator[:expires_at], unless_exist: true)
        return true
      end
      etag = response.headers['etag'] unless response.headers['cache-control'].to_s.match?(/no-store/i)
    end
    return if fetched.blank?
    return false unless advisories == fetched || update(advisories: fetched)

    revisions = fetched.filter_map { |advisory| Package.advisory_revision(advisory) }
    expires_at = 6.hours.from_now
    Rails.cache.write(advisory_refresh_key, revisions, expires_at: expires_at)
    if etag.present?
      entry = { etag: etag, url: url, revisions: revisions, expires_at: expires_at }
      Rails.cache.write(key, entry, version: cache_key_with_version, expires_at: expires_at)
    elsif validator
      Rails.cache.delete(key)
    end
    true
  end

  def advisory_refresh_key
    "packages:advisory-revisions:#{id}"
  end

  def self.advisory_revision(advisory)
    [advisory['uuid'], advisory['updated_at']] if advisory['uuid'].present? && advisory['updated_at'].present?
  end

  def update_advisories_async
    UpdateAdvisoriesWorker.perform_async(id)
  end

  def self.update_advisories
    advisories = ecosystems_api_get("https://advisories.ecosyste.ms/api/v1/advisories?updated_after=#{1.day.ago.iso8601}")
    return if advisories.nil?
    
    changes = Hash.new { |h, ecosystem| h[ecosystem] = {} }
    advisories.each do |advisory|
      revision = advisory_revision(advisory)
      advisory['packages'].each do |entry|
        ecosystem = entry['ecosystem'].to_s.downcase
        name = entry['package_name']
        next if ecosystem.blank? || name.blank?

        (changes[ecosystem][name] ||= []) << revision
      end
    end

    changes.each do |ecosystem, revisions|
      Registry.where('lower(ecosystem) = ?', ecosystem).each do |registry|
        revisions.keys.each_slice(500) do |names|
          enqueue_advisory_updates(registry.packages.where(name: names).select(:id, :name).to_a, revisions, registry)
        end
      end
    end
  end

  def self.enqueue_advisory_updates(packages, revisions, registry)
    return if packages.empty?

    seen = Rails.cache.read_multi(*packages.map(&:advisory_refresh_key))
    packages.each do |package|
      stored = seen[package.advisory_refresh_key] || []
      next if (revisions.fetch(package.name) - stored).empty?

      package.update_advisories_async
      if registry.ecosystem.casecmp?('maven') && registry.ecosystem_instance.sync_recent_packages_incrementally?
        MavenMirrorWorker.perform_async(registry.id, package.id)
      end
    end
  end

  def self.update_all_advisories
    packages = ecosystems_api_get("https://advisories.ecosyste.ms/api/v1/advisories/packages")
    return if packages.nil?
    
    packages.each do |h|
      Registry.where(ecosystem: h['ecosystem']).each do |registry|
        puts "#{registry.name} #{h['package_name']}"
        registry.packages.where(name: h['package_name']).each do |package|
          package.update_advisories
        end
      end
    end
  end

  def docker_usage_api_url
    "https://docker.ecosyste.ms/api/v1/usage/#{registry.ecosystem_instance.docker_usage_path(self)}"
  end

  def docker_usage_url
    "https://docker.ecosyste.ms/usage/#{registry.ecosystem_instance.docker_usage_path(self)}"
  end

  def fetch_docker_usage
    ecosystems_api_get(docker_usage_api_url)
  rescue
    nil
  end

  def update_docker_usage
    usage = fetch_docker_usage
    return if usage.blank?
    update(docker_dependents_count: usage['dependents_count'], docker_downloads_count: usage['downloads_count'])
  end

  def self.update_docker_usages
    ecosystems = ecosystems_api_get('https://docker.ecosyste.ms/api/v1/usage/')
    return if ecosystems.nil?

    ecosystems.each do |ecosystem|
      ecosystem_name = Ecosystem::Base.purl_type_to_ecosystem ecosystem['name']
      next if ecosystem_name.nil?
      puts "Updating #{ecosystem_name} docker usages"
      registries = Registry.where(ecosystem: ecosystem_name)
      if ecosystem_name == 'deb'
        distros = registries.pluck(:id, Arel.sql("metadata->>'distro'")).to_h
        registry_ids = distros.keys
      else
        registry_ids = registries.pluck(:id)
      end
      next if registry_ids.empty?

      next_url = ecosystem['ecosystem_url']+'?per_page=1000'
      while next_url.present?
        puts next_url
        response = Faraday.get(next_url) do |req|
          req.headers['User-Agent'] = 'packages.ecosyste.ms'
        end
        break unless response.success?
        pkgs = JSON.parse response.body

        updates = pkgs.each_with_object({}) do |pkg, hash|
          hash[pkg['name']] = { docker_dependents_count: pkg['dependents_count'], docker_downloads_count: pkg['downloads_count'] }
        end

        names = if ecosystem_name == 'deb'
                  updates.keys.filter_map do |key|
                    distro, _, name = key.partition('/')
                    name if distros.value?(distro) && name.present?
                  end.uniq
                elsif ecosystem_name == 'rpm'
                  updates.keys.map { |key| key.partition('/').last }.uniq
                else
                  updates.keys
                end
        Package.where(registry_id: registry_ids, name: names).find_each do |package|
          key = case ecosystem_name
                when 'deb' then "#{distros.fetch(package.registry_id)}/#{package.name}"
                when 'rpm' then "#{package.namespace}/#{package.name}"
                else package.name
                end
          data = updates[key]
          package.update(data) if data
        end

        next_url = response.headers['link']&.split(',')&.find{|l| l.include?('rel="next"')}&.split(';')&.first&.gsub(/<|>/, '')&.strip
      end
    end
  end

  def fetch_readme
    return if repo_metadata.blank?
    return if repo_metadata.dig('metadata', 'files', 'readme').blank?

    url = download_url
    return if url.blank?

    # ecosystems_api_get returns nil on HTTP, network and JSON errors
    ecosystems_api_get('https://archives.ecosyste.ms/api/v1/archives/readme', params: { url: url })
  end

  # underproduction

  def usage
    dependent_repos_count
  end

  def quality
    issue_metadata['avg_time_to_close_issue']
  end

  def update_production_ranks
    return unless usage.present? && quality.present?

    usage = calculate_usage_rank
    quality = calculate_quality_rank
    production = Math.log10(usage/quality.to_f)
    
    rankings['underproduction'] = {
      'usage_rank' => usage,
      'quality_rank' => quality,
      'production' => production
    }
    save
  end

  def calculate_usage_rank
    registry.package_ids_sorted_by_usage.index(id) + 1
  end

  def calculate_quality_rank
    registry.package_ids_sorted_by_quality.index(id) + 1
  end

  def outdated?
    last_synced_at && last_synced_at < 1.month.ago
  end

  scope :with_issue_close_time, -> { where.not(issue_metadata: nil).where.not("(issue_metadata->'avg_time_to_close_issue')::text = ?", 'null') }
  scope :production, -> { active.where('dependent_repos_count > 0').with_issue_close_time }

  # TODO some combination of quality factors that works for all projects in an ecosystem (even if repo unknown)
  # TODO some combination of usage factors that works for all projects in an ecosystem (i.e. avg ranking)

  scope :critical, -> { where(critical: true) }

  def self.purl(purl_strings)
    purl_strings = Array(purl_strings)
    return none if purl_strings.empty?

    by_ecosystem = Hash.new { |h, k| h[k] = [] }
    repo_urls = []
    registry_groups = {}

    purl_strings.each do |purl_string|
      purl = Purl.parse(purl_string.gsub('npm/@', 'npm/%40'))
      if purl.type == 'github'
        repo_urls << "https://github.com/#{purl.namespace}/#{purl.name}".downcase
        next
      end
      if %w[alpm apk brew deb docker rpm].include?(purl.type)
        namespace = purl.type == "docker" ? nil : purl.namespace
        key = [purl.type, namespace, purl.qualifiers.to_h.slice('distro', 'repository_url')]
        resolver = PurlLookupResolver.new(purl)
        group = registry_groups[key] ||= { registry_ids: resolver.registry_ids, names: [] }
        group[:names] << resolver.package_name
        next
      end
      next if purl.type == 'oci' && PurlLookupResolver.new(purl).registry_ids.empty?
      ecosystem = Ecosystem::Base.purl_type_to_ecosystem(purl.type)
      name = [purl.namespace, purl.name].compact.join(Ecosystem::Base.purl_type_to_namespace_separator(purl.type))
      name = name.downcase if ecosystem == 'nuget'
      by_ecosystem[ecosystem] << name
      by_ecosystem[ecosystem] << (Ecosystem::Base.find(ecosystem.to_s)&.normalized_package_name(name) || name)
    rescue => e
      Rails.logger.warn("Invalid PURL in bulk lookup: #{purl_string} - #{e.message}")
    end

    ids = registry_groups.values.flat_map do |group|
      where(registry_id: group[:registry_ids], name: group[:names].uniq).pluck(:id)
    end
    by_ecosystem.each do |ecosystem, names|
      registry_ids = Registry.where(ecosystem: ecosystem).pluck(:id)
      next if registry_ids.empty?
      if ecosystem == 'pypi'
        normalized = names.map { |n| n.downcase.gsub(/[-_.]+/, '-') }.uniq
        ids.concat(where(registry_id: registry_ids, name: (names + normalized).uniq).pluck(:id))
        ids.concat(where(registry_id: registry_ids).where("metadata->>'normalized_name' IN (?)", normalized).pluck(:id))
      else
        ids.concat(where(registry_id: registry_ids, name: names.uniq).pluck(:id))
      end
    end
    ids.concat(where("lower(repository_url) IN (?)", repo_urls.uniq).pluck(:id)) if repo_urls.any?

    ids.empty? ? none : where(id: ids.uniq)
  end

  def self.funding_domains
    Rails.cache.fetch("funding:domains", expires_in: 1.week) do
      counts = Hash.new(0)
      Package.with_funding.active.select(:id, :metadata, :repo_metadata).each_instance do |package|
        package.funding_domains.each { |domain| counts[domain] += 1 }
      end
      counts.sort_by { |_k, v| -v }.to_h
    end
  end

  def self.critical_funding_domains
    counts = Hash.new(0)
    Package.critical.with_funding.active.select(:id, :metadata, :repo_metadata).each_instance do |package|
      package.funding_domains.each { |domain| counts[domain] += 1 }
    end
    counts.sort_by { |_k, v| -v }.to_h
  end

  def clean_up_duplicate_maintainerships
    maintainer_ids = maintainerships.group(:maintainer_id).count.select{|k,v| v > 1}.keys
    return if maintainer_ids.blank?
    maintainerships.where(maintainer_id: maintainer_ids).group(:maintainer_id).count.each do |maintainer_id, count|
      maintainerships.where(maintainer_id: maintainer_id).order('created_at desc').offset(1).destroy_all
    end
    update_maintainers_count
  end

  def scorecard_slug
    return unless repository_url.present?
    repository_url.gsub('https://', '').gsub('http://', '').gsub('www.', '')
  end

  def scorecard_api_url
    return unless scorecard_slug.present?
    "https://api.scorecard.dev/projects/#{scorecard_slug}"
  end

  def scorecard_url
    return unless scorecard_slug.present?
    "https://scorecard.dev/viewer/?uri=#{scorecard_slug}"
  end
end

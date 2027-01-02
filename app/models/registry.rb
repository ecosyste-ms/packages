class Registry < ApplicationRecord
  class ConcurrentPackageSync < StandardError; end

  validates_presence_of :name, :url, :ecosystem

  validates_uniqueness_of :name, :url

  validate :rate_limit_must_be_positive
  validates :downloads_rate_limit, numericality: { greater_than: 0, only_numeric: true }, allow_nil: true

  has_many :packages
  has_many :versions
  has_many :maintainers
  has_many :registry_growth_stats

  include RegistryLifecycle

  THROTTLE_CACHE_TTL = 60
  DEFAULT_DOWNLOADS_RATE_LIMIT = 0.5
  DAILY_DOWNLOAD_RANK_LIMIT = 10_000

  # Merges seeded metadata so values computed at runtime, like funded_packages_count, survive a re-seed.
  def self.seed(data)
    registry = find_or_initialize_by(url: data[:url])
    registry.with_lock do
      registry.metadata = registry.metadata.to_h.merge(data[:metadata].to_h.stringify_keys)
      registry.assign_attributes(data.except(:metadata))
      registry.save
    end
    registry
  end

  def self.throttle_cache
    if @throttle_cache.nil? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > @throttle_cache_expires_at
      @throttle_cache = pluck(:id, :url, :metadata).each_with_object({}) do |(id, url, meta), h|
        limit = meta.is_a?(Hash) ? meta['rate_limit'] : nil
        downloads = meta['downloads_rate_limit'] if meta.is_a?(Hash)
        h[id] = { host: extract_host(url), rate_limit: (limit.to_f if limit), downloads_rate_limit: downloads }
      end
      @throttle_cache_expires_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + THROTTLE_CACHE_TTL
    end
    @throttle_cache
  end

  def self.extract_host(url)
    uri = Addressable::URI.heuristic_parse(url)
    uri&.host.presence || url
  rescue Addressable::URI::InvalidURIError
    url
  end

  def self.reset_throttle_cache
    @throttle_cache = nil
  end

  def self.host_for(id)
    throttle_cache.dig(id, :host)
  end

  def self.rate_limit_for(id)
    throttle_cache.dig(id, :rate_limit)
  end

  def self.downloads_rate_limit_for(id)
    rate = throttle_cache.dig(id, :downloads_rate_limit)
    rate.is_a?(Numeric) && rate.positive? ? rate.to_f : DEFAULT_DOWNLOADS_RATE_LIMIT
  end

  def self.throttle_limit_for(id)
    rl = rate_limit_for(id)
    return nil if rl.nil?
    rl >= 1 ? rl.round : 1
  end

  def self.throttle_period_for(id)
    rl = rate_limit_for(id)
    return 1 if rl.nil? || rl >= 1
    (1.0 / rl).ceil
  end

  def self.throttled_ids
    throttle_cache.select { |_, v| v[:rate_limit] }.keys
  end

  def rate_limit
    metadata && metadata['rate_limit']
  end

  def downloads_rate_limit
    metadata && metadata['downloads_rate_limit']
  end

  def downloads_rate_limit=(value)
    self.metadata = metadata.to_h.merge('downloads_rate_limit' => value).compact
  end

  def sync_budget(period)
    rate_limit ? (rate_limit * period.to_i).floor : nil
  end

  def rate_limit=(value)
    self.metadata = (metadata || {}).merge('rate_limit' => value).compact
  end

  def rate_limit_must_be_positive
    return if rate_limit.nil?
    errors.add(:rate_limit, 'must be a positive number') unless rate_limit.is_a?(Numeric) && rate_limit > 0
  end

  def self.for_ecosystem_lookup(ecosystem)
    registries = where(ecosystem: ecosystem)
    return registries unless ecosystem == "homebrew"

    registries.where("metadata->>'kind' IS DISTINCT FROM 'cask'")
  end

  def self.find_by_name!(name)
    name = 'cocoapods.org' if name == 'cocoapod.org'
    Registry.find_by!(name: name)
  end

  def self.update_extra_counts
    all.each(&:update_extra_counts)
  end

  def merge_metadata_key(key, value)
    Registry.where(id: id).update_all([
      "metadata = (COALESCE(metadata, '{}')::jsonb || jsonb_build_object(?::text, ?::jsonb))::json",
      key.to_s, value.to_json
    ])
    reload
  end

  def packages_for_download_counts
    packages.where("status IS NULL OR status NOT IN (?)", %w[removed unpublished])
  end

  def enqueue_download_counts(top: false)
    scope = packages_for_download_counts
    today = Time.current.utc.beginning_of_day
    if top
      names = daily_download_names(scope, today)
      return UpdateDownloadCountsWorker.enqueue_batches(id, names)
    end

    return if UpdateDownloadCountsWorker.backlogged?(id)

    cursor = metadata.to_h['download_counts_cursor'].to_s
    scope = scope.where('downloads_updated_at IS NULL OR downloads_updated_at < ?', today)
    names = download_cursor_names(scope, cursor)
    UpdateDownloadCountsWorker.enqueue_batches(id, names)
    merge_metadata_key('download_counts_cursor', names.last.to_s)
  end

  def daily_download_names(scope, today)
    groups = [
      scope.order(Arel.sql('downloads DESC NULLS LAST')).limit(DAILY_DOWNLOAD_RANK_LIMIT),
      scope.order(Arel.sql('dependent_repos_count DESC NULLS LAST')).limit(DAILY_DOWNLOAD_RANK_LIMIT),
      scope.critical
    ]
    groups.flat_map do |group|
      group.pluck(:name, :downloads_updated_at).filter_map { |name, updated| name if !updated || updated < today }
    end.uniq
  end

  def download_cursor_names(scope, cursor)
    remaining = UpdateDownloadCountsWorker.cursor_budget(id)
    names = []
    unscoped = 0
    loop do
      page = scope.where('name > ?', cursor).order(:name).limit(2000).pluck(:name)
      page.each do |name|
        if name.start_with?('@')
          remaining -= 1
        else
          remaining -= 1 if unscoped % Ecosystem::Npm::BULK_DOWNLOADS_LIMIT == 0
          unscoped += 1
        end
        return names if remaining.negative?
        names << name
      end
      break if page.size < 2000
      cursor = page.last
    end
    names
  end

  def update_download_counts(names)
    batch = packages_for_download_counts.where(name: names)
                    .where('downloads_updated_at IS NULL OR downloads_updated_at < ?', Time.current.utc.beginning_of_day)
                    .pluck(:name, :id, :downloads).index_by(&:first)
    return if batch.empty?

    counts = ecosystem_instance.fetch_download_counts(names.select { |name| batch.key?(name) })
    return if counts.empty?

    changed_ids = []
    values = counts.map do |name, count|
      _, package_id, previous = batch.fetch(name)
      changed_ids << package_id if previous != count
      "(#{Integer(package_id)},#{Integer(count)})"
    end

    Package.transaction do
      Package.connection.exec_update(<<~SQL)
        UPDATE packages SET downloads = v.downloads, downloads_updated_at = CURRENT_TIMESTAMP,
          updated_at = CASE WHEN packages.downloads IS DISTINCT FROM v.downloads THEN CURRENT_TIMESTAMP ELSE packages.updated_at END
        FROM (VALUES #{values.join(',')}) AS v(id, downloads)
        WHERE packages.id = v.id
      SQL
      Maintainer.refresh_download_totals(changed_ids) if changed_ids.any?
    end
  end

  def self.sync_all_recently_updated_packages_async
    frequently_synced.each do |registry|
      next if Rails.cache.read(registry.dedicated_poll_key)

      registry.sync_recently_updated_packages_async
    rescue => error
      Rails.logger.error("Recent package sync failed for #{registry.name}: #{error.class}: #{error.message}")
    end
  end

  def self.recent_poll_registry(ecosystem)
    where('lower(ecosystem) = ?', ecosystem.downcase).order(Arel.sql('"default" DESC NULLS LAST, id ASC')).first
  end

  def self.each_sync_registry
    frequently_synced.find_each(batch_size: 1) do |registry|
      yield registry
    rescue => error
      raise unless %w[rpm conda].include?(registry.ecosystem) || error.is_a?(Ecosystem::Base::CatalogUnavailable)
      Rails.logger.error("Package sync failed for #{registry.name}: #{error.class}: #{error.message}")
    end
  end

  def self.sync_all_packages
    each_sync_registry(&:sync_all_packages)
  end

  def self.sync_all_packages_async
    each_sync_registry(&:sync_all_packages_async)
  end

  def self.sync_all_missing_packages_async
    each_sync_registry do |registry|
      registry.sync_missing_packages_async
      GC.start
    end
  end

  delegate :syncs_package_status?, :sync_in_batches?, to: :ecosystem_instance
  
  def self.sync_in_batches
    Registry.all.select(&:sync_in_batches?)
  end

  def self.sync_in_batches_outdated(&lock_owned)
    frequently_synced.find_each(batch_size: 1) do |registry|
      break if lock_owned && !lock_owned.call
      next unless registry.sync_in_batches?

      # An obsolete name can stay outdated across runs when it disappears from an index.
      names = registry.packages.active.outdated.order('RANDOM()').limit(1000).pluck(:name)
      next if names.empty?
      registry.ecosystem_instance.prepare_batch_sync
      registry.sync_packages(names, &lock_owned)
    rescue => error
      Rails.logger.error("Outdated package sync failed for #{registry.name}: #{error.class}: #{error.message}")
    end
  end

  def to_param
    name
  end

  def homepage_group
    [ecosystem, metadata&.dig('distro').presence || github.presence || id]
  end

  def to_s
    return name if %w[deb rpm].include?(ecosystem)
    if version.present?
      "#{ecosystem} #{version}"
    else
      name
    end
  end

  def all_package_names
    ecosystem_instance.all_package_names
  end

  def recently_updated_package_names
    names = ecosystem_instance.recently_updated_package_names
    limit = ecosystem_instance.recently_updated_package_names_limit
    (limit ? names.first(limit) : names).to_a
  end

  def recently_updated_package_names_excluding_recently_synced
    package_names = Array(recently_updated_package_names).compact.map(&:to_s)
    return [] if package_names.empty?
    existing_packages = packages.where(name: package_names)
    existing_package_names = existing_packages.map(&:name).compact.map(&:to_s)

    missing_names = package_names - existing_package_names

    outdated_package_names = existing_packages
                              .where("last_synced_at < ?", 10.minutes.ago)
                              .pluck(:name)
                              .compact

    outdated_package_names.map(&:to_s) + missing_names
  end

  def existing_package_names
    packages.pluck(:name)
  end

  MISSING_PACKAGE_NAMES_LIMIT = 5_000

  def missing_package_names(&compare_versions)
    coverage = ImportCoverage.for(self)
    all_names = all_package_names
    all_names = all_names.keys if all_names.is_a?(Hash)
    all_names = Array(all_names)
    all_names = all_names.compact_blank.uniq if coverage
    if all_names.empty?
      coverage&.record('failed')
      return []
    end

    missing = []
    missing_count = 0
    compare_versions = nil if compare_versions && !ecosystem_instance.respond_to?(:catalog_version_numbers)
    scanned = 0
    all_names.each_slice(10_000) do |batch|
      scanned += batch.length
      existing_in_batch = if coverage
                            coverage.existing_names(batch, &compare_versions)
                          else
                            packages.where(name: batch).pluck(:name).to_set
                          end
      absent = batch.reject { |name| existing_in_batch.include?(name) }
      missing_count += absent.length
      missing.concat(absent.first(MISSING_PACKAGE_NAMES_LIMIT - missing.length))
      break if missing_count >= MISSING_PACKAGE_NAMES_LIMIT && !compare_versions
    end
    coverage&.finish(all_names.length, scanned)
    if missing_count >= MISSING_PACKAGE_NAMES_LIMIT
      more = scanned < all_names.length ? '+' : ''
      Rails.logger.warn("missing_package_names for #{name} (#{ecosystem}) found #{missing_count}#{more} names; capping at #{MISSING_PACKAGE_NAMES_LIMIT}")
    end
    missing
  rescue Ecosystem::Base::CatalogUnavailable
    # Raise so a missing-package sync fails visibly instead of finishing with nothing to import
    coverage&.record('failed')
    raise
  rescue => e
    coverage&.record('failed')
    Rails.logger.error("Error in missing_package_names for registry #{id} (#{ecosystem}): #{e.message}")
    []
  end

  def sync_all_packages
    sync_packages(all_package_names)
  end

  CATALOG_REFRESH_LIMIT = 1_000

  def packages_missing_versions(names_by_id)
    versions = Version.where(package_id: names_by_id.keys).where("status IS DISTINCT FROM 'removed'")
    stored = versions.pluck(:package_id, :number).to_set
    names_by_id.filter_map do |id, name|
      numbers = ecosystem_instance.catalog_version_numbers(name)
      name if numbers.any? { |number| number.present? && !stored.include?([id, number.to_s]) }
    rescue StandardError => error
      Rails.logger.error("Version comparison failed for #{self.name}/#{name}: #{error.class}: #{error.message}")
      nil
    end
  end

  def sync_missing_packages
    changed = []
    names = missing_package_names do |names_by_id|
      changed.concat(packages_missing_versions(names_by_id))
    rescue StandardError => error
      Rails.logger.error("Version comparison failed for #{name} (#{ecosystem}): #{error.class}: #{error.message}")
    end
    sync_packages(names)
    if changed.size > CATALOG_REFRESH_LIMIT
      Rails.logger.warn("Version refresh for #{name} (#{ecosystem}): #{changed.size} packages need updates, " \
                        "deferring #{changed.size - CATALOG_REFRESH_LIMIT}")
    end
    # Sample so repeated failures cannot hold up the same packages on every scan.
    sync_packages(changed.sample(CATALOG_REFRESH_LIMIT), force: true) if changed.any?
    if names.any? && ecosystem_instance.is_a?(Ecosystem::Rpm)
      remaining = missing_package_names & names
      if remaining.any?
        Rails.logger.warn("RPM sync for #{name} left #{remaining.size} unfinished (#{remaining.first(5).join(', ')})")
      end
      update_extra_counts
    end
    names
  end

  def sync_recently_updated_packages
    sync_packages(recently_updated_package_names_excluding_recently_synced, force: true)
  end

  def sync_all_packages_async
    return if read_only?
    return sync_packages_spread_async(all_package_names, period: 1.minute) if ecosystem_instance.is_a?(Ecosystem::Chocolatey)

    sync_in_batches? ? sync_all_packages : sync_packages_async(all_package_names)
  end

  def sync_missing_packages_async
    return if read_only?
    if ecosystem_instance.sync_missing_packages_incrementally?
      return ecosystem_instance.sync_missing_packages_async
    end

    sync_in_batches? ? sync_missing_packages : sync_packages_async(missing_package_names, period: 1.hour)
  end

  def dedicated_poll_key
    "registry:#{id}:dedicated_poll"
  end

  def sync_recently_updated_packages_async(period: 15.minutes, dedicated: false)
    return if read_only?
    if ecosystem_instance.sync_recent_packages_incrementally?
      return ecosystem_instance.sync_recently_updated_packages_async(period: period)
    end
    return if sync_in_batches?
    names = Array(recently_updated_package_names).compact.map(&:to_s).uniq
    budget = sync_budget(period)
    names = names.first(budget) if budget
    recent_syncs = packages.where(name: names).where('last_synced_at > ?', 10.minutes.ago).pluck(:name, :last_synced_at)
    recent_syncs.each do |name, last_synced_at|
      SyncPackageWorker.perform_at(last_synced_at + 10.minutes, id, name, true)
    end
    sync_packages_async(names - recent_syncs.map(&:first), period: period, force: true)
    Rails.cache.write(dedicated_poll_key, true, expires_in: period * 2) if dedicated && names.any?
  end

  def sync_packages(package_names, force: false)
    ecosystem_instance.prepare_package_batch(package_names)
    package_names.each_with_index do |name, index|
      break if block_given? && !yield
      begin
        sync_package(name, force: force)

        # Force garbage collection every 100 packages for system package managers
        # to prevent memory buildup from memoized package indexes
        if ecosystem_instance.sync_in_batches? && (index + 1) % 100 == 0
          GC.start
          logger.info "Forced GC after #{index + 1} packages"
        end
      rescue => e
        puts "error syncing #{name} (#{ecosystem}}"
        puts e.message
      end
    end
  end

  # Queues every name, one sync budget's worth per period, instead of dropping what exceeds the budget.
  def sync_packages_spread_async(package_names, period: 15.minutes)
    return if read_only?
    budget = sync_budget(period)
    return sync_packages_async(package_names, period: period) unless budget
    if budget.zero?
      budget = 1
      period = (1.0 / rate_limit).ceil.seconds
    end
    package_names.each_slice(budget).with_index do |slice, index|
      slice.each_slice(1_000) do |batch|
        SyncPackageWorker.set(wait: index * period).perform_bulk(batch.map { |name| [id, name] })
      end
    end
  end

  def sync_packages_async(package_names, period: 15.minutes, force: false)
    return if read_only?
    budget = sync_budget(period)
    package_names = package_names.first(budget) if budget
    package_names.each_slice(1_000) do |batch|
      SyncPackageWorker.perform_bulk(batch.map{|name| force ? [id, name, true] : [id, name]})
    end
  end

  def with_package_metadata_lock(package, &block)
    # Debian and Ubuntu workers update upstream fields in the same JSON column.
    return yield unless package.persisted? && ecosystem_instance.is_a?(Ecosystem::Deb)

    package.with_lock(&block)
  end

  def sync_package(name, force: false, version: nil, maintenance: false)
    if maintenance
      unless ecosystem_instance.is_a?(Ecosystem::Packagist) || ecosystem_instance.is_a?(Ecosystem::Conan)
        raise ArgumentError, 'Maintenance sync is only supported for Packagist and Conan'
      end
      existing_package = packages.find_by!(name: name)
    end
    # A trailing slash is allowed here because some ecosystems resolve it to the canonical name.
    if new_url_unsafe_name?(name, Package::URL_UNSAFE_CHARACTERS)
      logger.error "Failed to sync #{name.inspect}: name contains characters that are unsafe in a URL"
      return false
    end
    if !force && !version && !maintenance && (ecosystem_instance.is_a?(Ecosystem::Npm) || ecosystem_instance.is_a?(Ecosystem::Go))
      recent = packages.active.select(:name, :rankings, :last_synced_at).find_by(name: name)
      if recent && recent.name == name && recent.next_sync_at&.future?
        SyncPackageWorker.perform_at(recent.next_sync_at, id, name)
        return
      end
    end
    logger.info "Syncing #{name}"
    package_metadata = if version
                         ecosystem_instance.package_metadata(name, version: version)
                       else
                         ecosystem_instance.package_metadata(name)
                       end
    unless package_metadata
      yield missing: true if block_given?
      logger.error "Failed to sync #{name}: package_metadata returned nil or false"
      if maintenance && ecosystem_instance.is_a?(Ecosystem::Packagist)
        return ecosystem_instance.handle_missing_package(name, package_id: existing_package.id)
      end
      return ecosystem_instance.handle_missing_package(name)
    end
    if package_metadata[:name].blank?
      logger.error "Failed to sync #{name}: package_metadata returned blank name"
      return false
    end
    if new_url_unsafe_name?(package_metadata[:name])
      logger.error "Failed to sync #{name}: package_metadata returned a name that is unsafe in a URL"
      return false
    end
    package_metadata[:ecosystem] = ecosystem.downcase
    if maintenance && !package_metadata[:name].casecmp?(name)
      raise 'Maintenance sync returned a different package name'
    end
    if maintenance && ecosystem_instance.is_a?(Ecosystem::Packagist)
      package_metadata[:packagist_package_id] = existing_package.id
    end

    package = ecosystem_instance.with_package_sync_lock(package_metadata) do
      if ecosystem_instance.is_a?(Ecosystem::Huggingface)
        package = ecosystem_instance.package_for_sync(name, package_metadata)
        unless package
          logger.warn "Skipping ambiguous Hugging Face sync for #{name} as #{package_metadata[:name]}"
          return false
        end
      elsif !sync_in_batches? && !maintenance && package_metadata[:name] != name
        packages.find_by_name(name).try(:destroy)
      end

      normalized_name = ecosystem_class.normalized_package_name(package_metadata[:name])
      package = existing_package if maintenance
      package = packages.find_by_normalized_name(package_metadata[:name], normalized_name: normalized_name) if normalized_name
      if normalized_name && package.nil? && packages.where("metadata->>'normalized_name' = ?", normalized_name).exists?
        logger.error "Failed to sync #{name}: ambiguous normalized package name"
        return false
      end
      package ||= packages.find_or_initialize_by(name: package_metadata[:name])

      restoring = package.status == 'removed' && ecosystem_instance.is_a?(Ecosystem::Deb)
      if !force && !restoring && !package.will_save_change_to_name? && package.next_sync_at && package.next_sync_at > Time.current
        unless sync_in_batches?
          SyncPackageWorker.perform_at(package.next_sync_at, id, name)
        end
        return
      end

      yield previous: package.last_synced_at if block_given?
      new_package = package.new_record?
      update_repo_metadata_after_save = with_package_metadata_lock(package) do
        previous_repository_url = package.repository_or_homepage_url if maintenance
        existing_metadata = package.metadata if package.persisted?
        package.assign_attributes(package_metadata.except(:name, :releases, :versions, :version, :dependencies, :properties, :page, :time, :download_stats, :tags_url, :releases_url, :packagist_malware_constraint, :packagist_package_id))
        # merged on the package only, so package_metadata keeps the keys versions_metadata and dependencies_metadata read
        if existing_metadata && package_metadata.key?(:metadata)
          package.metadata = ecosystem_instance.merge_existing_metadata(existing_metadata, package.metadata)
        end
        if maintenance && previous_repository_url != package.repository_or_homepage_url
          package.assign_attributes(repo_metadata: {}, repo_metadata_updated_at: nil, issue_metadata: nil)
        end

        changed = package.changed?
        package.save!
        changed
      rescue ActiveRecord::RecordNotUnique => error
        raise unless new_package && error.message.include?('index_packages_on_registry_id_and_name')
        raise ConcurrentPackageSync, "#{self.name} package #{package.name} was created by another sync"
      rescue ActiveRecord::RecordInvalid
        raise unless new_package && package.errors.of_kind?(:name, :taken)
        raise ConcurrentPackageSync, "#{self.name} package #{package.name} was created by another sync"
      end

      ecosystem_instance.after_package_sync do
        if new_package && !maintenance
          package.emit_new_package_event
          UpdateDownloadCountsWorker.perform_async(id, [package.name]) if ecosystem_instance.is_a?(Ecosystem::Npm)
        end
        package.update_repo_metadata_async if update_repo_metadata_after_save && !maintenance
      end

      new_versions = []
      indexed_go = version.present? && ecosystem_instance.is_a?(Ecosystem::Go)
      if indexed_go && !new_package && package.versions.exists?
        versions_metadata = [ecosystem_instance.indexed_version_metadata(name, version)]
        existing_version_numbers = package.versions.where(number: version).pluck(:number)
      else
        existing_version_numbers = package.versions.pluck(:number)
        versions_metadata = ecosystem_instance.versions_metadata(package_metadata, existing_version_numbers)
      end
      ecosystem_instance.update_existing_versions(package, versions_metadata)

      existing_numbers = existing_version_numbers.to_set
      versions_metadata.each do |version|
        attributes = version.with_indifferent_access
        next if attributes[:status].nil? && existing_numbers.include?(attributes[:number].to_s)

        new_versions << version.merge(package_id: package.id, registry_id: id, created_at: Time.now, updated_at: Time.now)
      end

      if new_versions.any?
        new_versions.uniq! { |v| v.with_indifferent_access[:number].to_s }

        new_versions.each_slice(100) do |s|
          Version.upsert_all(s, unique_by: [:package_id, :number], update_only: s.first.keys.map(&:to_s) - %w[package_id number created_at])
        end

        new_numbers = new_versions.map { |v| v.with_indifferent_access[:number].to_s }.reject { |number| existing_numbers.include?(number) }
        if !maintenance && LiveEvent.enabled?
          ecosystem_instance.after_package_sync do
            package.emit_new_version_events(package.versions.where(number: new_numbers).to_a) if new_numbers.any?
          end
        end

        all_versions = package.versions
        all_versions = all_versions.where(number: new_numbers) if indexed_go
        begin
          import_version_dependencies(package, name, all_versions, package_metadata)
        rescue Ecosystem::Cargo::IndexUnavailable => error
          delay = [60, error.retry_after].max + rand(60)
          args = [id, package.id]
          args << package_metadata[:cargo_unlisted].to_a if package_metadata[:cargo_unlisted].present?
          RetryCargoDependenciesWorker.perform_in(delay, *args)
        end
      end

      package.sync_artifacts(package_metadata, ecosystem_instance)
      package.status = 'active' if restoring
      package.update(versions_count: package.versions.count, last_synced_at: Time.zone.now)
      package.update_details
      package
    end
    return package if maintenance

    ecosystem_instance.update_dependency_links(package)
    ecosystem_instance.after_package_synced(package)
    if maintainers_supported?
      if ecosystem_instance.sync_maintainers_inline?
        sync_maintainers(package)
      else
        package.sync_maintainers_async
      end
    end

    if ecosystem_instance.is_a?(Ecosystem::Cargo)
      package.update(status: 'active', last_status_checked_at: Time.current)
    elsif !sync_in_batches? && !syncs_package_status?
      package.check_status(importer: ecosystem_instance)
    end

    # package.update_integrities_async
    return package
  end

  def import_version_dependencies(package, name, all_versions, package_metadata)
    all_deps = []
    version_ids_without_dependencies = all_versions
      .left_joins(:dependencies)
      .where(dependencies: { id: nil })
      .pluck(:id)
      .to_set

    retry_offset = 0
    all_versions.each do |version|
      next unless version_ids_without_dependencies.include?(version.id)

      deps = begin
              ecosystem_instance.dependencies_for_version(name, version, package_metadata)
            rescue Ecosystem::Cargo::IndexUnavailable
              raise
            rescue Ecosystem::Base::DependenciesUnavailable => error
              delay = [60, error.retry_after].max + retry_offset + rand(60)
              RetryVersionDependenciesWorker.perform_in(delay, id, version.id)
              retry_offset += 1
              []
            rescue StandardError
              []
            end
      next unless deps&.any?

      all_deps << deps.map do |dep|
        dep.merge(version_id: version.id)
      end
    end

    all_deps.flatten!
    insert_missing_dependencies(package, all_deps)
  end

  def insert_missing_dependencies(package, rows)
    PypiExtraLinks.assign(package, rows) if ecosystem_instance.is_a?(Ecosystem::Pypi)
    by_version = rows.group_by { |row| row.fetch(:version_id) }
    by_version.keys.sort.each_slice(100) do |ids|
      Version.transaction do
        locked = package.versions.where(id: ids).reorder(:id).lock.pluck(:id)
        # A concurrent sync may have committed while we waited for the version locks.
        filled = Dependency.uncached { Dependency.where(version_id: locked).distinct.pluck(:version_id) }
        (locked - filled).flat_map { |id| by_version.fetch(id) }.each_slice(100) do |batch|
          Dependency.insert_all!(batch)
        end
      end
    end
  end

  # Existing packages keep syncing whatever their name.
  def new_url_unsafe_name?(name, pattern = Package::URL_UNSAFE_NAME)
    name.to_s.match?(pattern) && !packages.exists?(name: name.to_s)
  end

  def sync_package_async(name)
    return if read_only?
    return if ecosystem_class && sync_in_batches?

    SyncPackageWorker.perform_async(id, name)
  end

  def ecosystem_instance
    @ecosystem_instance ||= ecosystem_class.new(self)
  end

  def ecosystem_class
    Ecosystem::Base.find(ecosystem)&.for_registry(self)
  end

  def purl(package, version = nil)
    ecosystem_instance.purl(package, version)
  rescue
    nil
  end
  
  def purl_type
    ecosystem_instance.purl_type
  end

  def top_percentage_for(package, field)
    return nil if package.send(field).nil?
    Rails.cache.fetch("top_percentage_for/#{id}/#{field}/#{package.send(field)}", expires_in: 1.day) do
      packages.active.where("#{field} > ?", package.send(field)).count.to_f / packages_count * 100
    end
  end

  def top_percentage_for_json(package, json_field)
    value = package.repo_metadata&.dig(json_field)
    return if value.nil? || (json_field == 'forks_count' && value.to_s == '-1')

    Rails.cache.fetch("top_percentage_for_json/#{id}/#{json_field}/#{value}", expires_in: 1.day) do
      packages.active.where("(repo_metadata ->> '#{json_field}')::text::integer > ?", value).count.to_f / packages_count * 100
    end
  end

  RANKINGS_BATCH_SIZE = 1000

  # Re-ranks every package in one pass with the same rules as Package#load_rankings.
  # Each field counts active packages with a strictly greater value through a window
  # function, so the cost is one sort per field rather than a count query per package.
  # Results go into a temporary table first, so writes run in short batches instead of
  # holding row locks for a whole registry.
  def update_rankings(batch_size: RANKINGS_BATCH_SIZE)
    return 0 if packages_count.zero?

    table = "registry_rankings_#{id.to_i}"
    connection = self.class.connection
    connection.execute("DROP TABLE IF EXISTS #{table}")
    connection.execute(rankings_snapshot_sql(table))
    connection.execute("CREATE INDEX ON #{table} (id)")

    updated = 0
    last_id = 0
    loop do
      rows = connection.select_all("SELECT * FROM #{table} WHERE id > #{last_id.to_i} ORDER BY id LIMIT #{batch_size.to_i}").to_a
      break if rows.empty?
      last_id = rows.last['id'].to_i
      updated += write_rankings(rows.filter_map { |row| ranking_change(row) })
    end
    updated
  ensure
    connection.execute("DROP TABLE IF EXISTS #{table}") if table && connection
  end

  def update_rankings_async
    UpdateRegistryRankingsWorker.perform_async(id)
  end

  def update_extra_counts
    self.active_packages_count = packages.active.count
    self.namespaces_count = packages.where.not(namespace: nil).distinct.count(:namespace)
    funded = fetch_funded_packages_count
    self.keywords_count = count_keywords
    self.versions_count = packages.sum(:versions_count)
    self.downloads = packages.where(status: 'active').or(packages.where.not(status: ['removed', 'unpublished'])).sum(:downloads)
    self.dependent_repos_count = packages.where(status: 'active').or(packages.where.not(status: ['removed', 'unpublished'])).sum(:dependent_repos_count)
    Registry.transaction do
      current = Registry.lock.where(id: id).pick(:metadata)
      self.metadata = current.to_h.merge('funded_packages_count' => funded)
      save
    end
  end

  def fetch_funded_packages_count
    packages.active.with_funding.count
  end

  def funded_packages_count
    metadata['funded_packages_count'] || 0
  end

  def funded_packages_percentage
    return 0 if packages_count.zero?
    funded_packages_count.to_f / packages_count * 100
  end

  def maintainers_supported?
    ecosystem_class.instance_method(:maintainers_metadata).owner != Ecosystem::Base
  end

  def sync_maintainers(package)
    maintainers_json = ecosystem_instance.maintainers_metadata(package.name)
    maintainer_records = []

    return unless maintainers_json.present? || (maintainers_json == [] && ecosystem_instance.sync_empty_maintainers?)

    identity_candidates = maintainers_json.flat_map do |maintainer|
      maintainer.values_at(:uuid, :login).compact.flat_map do |identifier|
        [identifier.to_s, identifier.to_s.downcase]
      end
    end.uniq
    hidden_identifiers = maintainers.hidden
                                    .where(uuid: identity_candidates)
                                    .or(maintainers.hidden.where(login: identity_candidates))
                                    .pluck(:uuid, :login)
                                    .flatten
                                    .compact
                                    .map(&:downcase)
                                    .to_set

    maintainers_json.each do |maintainer|
      identifiers = maintainer.values_at(:uuid, :login).compact.flat_map do |identifier|
        [identifier.to_s, identifier.to_s.downcase]
      end
      next if identifiers.any? { |identifier| hidden_identifiers.include?(identifier) }

      m = maintainers.find_or_create_by(uuid: maintainer[:uuid])
      m.email = maintainer[:email]
      m.login = maintainer[:login]
      m.name = maintainer[:name]
      m.url = maintainer[:url]
      m.role = maintainer[:role]
      m.save if m.changed?
      maintainer_records << m
    end

    existing_maintainers = package.maintainers

    new_maintainers = maintainer_records - existing_maintainers
    new_maintainers.each do |maintainer|
      package.maintainerships.create(maintainer: maintainer, role: maintainer.role)
    end

    removed_maintainers = existing_maintainers - maintainer_records
    removed_maintainers.each do |maintainer|
      package.maintainerships.find { |rp| rp.maintainer == maintainer }.destroy
      maintainer.update_packages_count
      maintainer.update_total_downloads
    end
    package.update_maintainers_count
    package.maintainers.reload.each do |maintainer|
      maintainer.update_packages_count
      maintainer.update_total_downloads
    end

  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def maintainer_url(maintainer)
    ecosystem_instance.maintainer_url(maintainer)
  end

  def namespace_maintainers(namespace)
    # packages.where(namespace: namespace).map(&:maintainers).flatten.uniq
    Maintainer.joins(:packages).where(packages: { namespace: namespace, registry_id: id }).distinct
  end

  def namespaces
    packages.where.not(namespace: nil).group(:namespace).order('COUNT(id) desc').count.to_a.map(&:first)
  end

  def self.declared_repositories(ecosystem)
    key = Ecosystem::Base.find(ecosystem).declared_repositories_key
    return [] unless key
    sql = Package.sanitize_sql_array([
      "SELECT #{Package.normalized_repository_sql} AS repo, count(DISTINCT packages.namespace) AS namespaces, array_agg(packages.id) AS package_ids " \
      "FROM packages CROSS JOIN LATERAL json_array_elements_text(packages.metadata->:key) u " \
      "WHERE packages.registry_id IN (:ids) AND json_typeof(packages.metadata->:key) = 'array' " \
      "GROUP BY 1 ORDER BY 2 DESC",
      { ids: where(ecosystem: ecosystem).pluck(:id), key: key }
    ])
    Package.connection.select_rows(sql).filter_map do |repo, namespaces, package_ids|
      next if repo.blank?
      package_ids = package_ids.is_a?(Array) ? package_ids : package_ids.to_s.delete('{}').split(',')
      { repo: repo, namespaces: namespaces.to_i, package_ids: package_ids.map(&:to_i) }
    end
  end

  # Dependencies of these packages' latest versions that no registry in the ecosystem has.
  def self.unresolved_dependency_names(ecosystem, package_ids)
    version_ids = package_ids.each_slice(1_000).flat_map { |ids| Version.where(package_id: ids, latest: true).pluck(:id) }
    names = version_ids.each_slice(1_000).flat_map do |ids|
      Dependency.where(version_id: ids, ecosystem: ecosystem).distinct.pluck(:package_name)
    end.uniq
    ecosystem_class = Ecosystem::Base.find(ecosystem)
    names = names.select { |name| ecosystem_class.resolvable_dependency_name?(name) }
    ids = where(ecosystem: ecosystem).pluck(:id)
    names - names.each_slice(1_000).flat_map { |batch| Package.where(registry_id: ids, name: batch).pluck(:name) }
  end

  def self.print_declared_repositories(ecosystem, limit: 50, io: $stdout)
    registries = where(ecosystem: ecosystem).each_with_object({}) do |registry, h|
      registry.repository_urls.each { |url| h[Ecosystem::Base.normalize_repository_url(url)] = registry.name }
    end
    tracked, untracked = declared_repositories(ecosystem).partition { |row| registries.key?(row[:repo]) }

    io.puts "=== tracked registries ==="
    io.puts %w[namespaces unresolved registry repo].join("\t")
    tracked.each do |row|
      io.puts [row[:namespaces], unresolved_dependency_names(ecosystem, row[:package_ids]).size, registries[row[:repo]], row[:repo]].join("\t")
    end

    io.puts "=== untracked repositories ==="
    io.puts %w[namespaces unresolved repo].join("\t")
    untracked.first(limit).each do |row|
      io.puts [row[:namespaces], unresolved_dependency_names(ecosystem, row[:package_ids]).size, row[:repo]].join("\t")
    end
  end

  def declaring_package_ids
    key = ecosystem_class.declared_repositories_key
    return [] unless key
    Package.where(registry_id: Registry.where(ecosystem: ecosystem).select(:id)).declaring_repository(key, repository_urls).pluck(:id)
  end

  def dependent_repo_source
    return "rubygems.org" if ecosystem.casecmp?("rubygems") && name == "gem.coop"

    name
  end

  # Other URLs that serve this registry's packages, such as Central's repo1 and repo.maven.apache.org.
  def repository_urls
    [url] + Array(metadata.to_h['aliases'])
  end

  def declared_dependency_names
    self.class.unresolved_dependency_names(ecosystem, declaring_package_ids)
  end

  def sync_declared_dependency_packages
    names = declared_dependency_names
    sync_packages_spread_async(names) if names.any?
    names
  end

  def sync_missing_namespace_packages
    @existing_package_names = existing_package_names
    namespaces.each do |namespace|
      begin
        sleep 1
        names = ecosystem_instance.namespace_package_names(namespace)
        names = names.keys if names.is_a?(Hash)
        missing_names = Array(names) - @existing_package_names
        puts "Syncing #{missing_names.count} missing packages for #{namespace}"
        sync_packages_async(missing_names)
      rescue => e
        puts "Error syncing missing packages for #{namespace}: #{e.class} #{e.message}"
      end
    end
  end 

  def keywords
    Rails.cache.fetch("registries_keywords/#{id}", expires_in: 1.week) do
      result = Package.connection.select_rows("SELECT keywords, COUNT(keywords) AS keywords_count FROM (SELECT id, registry_id, unnest(keywords) AS keywords FROM packages WHERE registry_id = #{id} AND status = 'active') AS foo GROUP BY keywords ORDER BY keywords_count DESC, keywords ASC LIMIT 50000;")
      result || []
    end
  end

  def count_keywords
    Package.connection.select_rows("SELECT COUNT(DISTINCT keywords) AS keywords_count FROM (SELECT unnest(keywords) AS keywords FROM packages WHERE registry_id = #{id} AND status = 'active') AS foo;").first.first.to_i
  end

  def icon_url
    metadata&.dig('icon_url') || "https://github.com/#{github}.png"
  end

  def outdated_packages_count
    Rails.cache.fetch("outdated_packages_count/#{id}", expires_in: 1.hour) do
      packages.active.outdated.count
    end
  end

  def outdated_percentage
    return 0 if active_packages_count.zero?
    outdated_packages_count.to_f / active_packages_count * 100
  end

  def least_recently_synced_package_id
    Rails.cache.fetch("least_recently_synced_package_id/#{id}", expires_in: 1.hour) do
      return nil if outdated_packages_count.zero?
      packages.active.outdated.order('last_synced_at asc').first.try(:id)
    end
  end

  def least_recently_synced_package
    return nil if least_recently_synced_package_id.nil?
    packages.find_by_id(least_recently_synced_package_id)
  end

  def one_percent_of_packages_count
    count = (active_packages_count * 0.01).ceil
    return 4000 if count > 4000
    return 300 if count < 200
    count
  end

  def sync_one_percent_of_packages(period: 20.minutes)
    return if read_only? || sync_in_batches?

    budget = sync_budget(period)
    pending, historical = pending_package_syncs(period, historical_only: budget.nil?)
    return if pending.nil?

    historical_limit = ecosystem_instance.historical_sync_limit(budget) if budget
    limit = if historical_limit
      [one_percent_of_packages_count, historical_limit - historical, budget - pending].min
    else
      [one_percent_of_packages_count, budget].compact.min - pending
    end
    return unless limit.positive?

    ids = packages.active.outdated.order('RANDOM()').limit(limit).pluck(:id)
    return if ids.empty?

    start = Time.current.to_f
    times = ids.each_index.map { |i| start + i * period.to_f / ids.size }
    SyncPackageByIdWorker.set(queue: 'low').perform_bulk(ids.map { |package_id| [id, package_id, true] }, at: times)
  end

  def pending_package_syncs(period, historical_only:)
    versions = Sidekiq::Queue.new('versions') if !historical_only && ecosystem_instance.uses_version_sync_queue?
    return if versions && versions.size > 10_000

    # Redis scans can return the same job more than once.
    pending = Set.new
    historical = 0
    record = lambda do |job|
      next unless %w[SyncPackageByIdWorker SyncPackageWorker SyncPackageVersionWorker].include?(job.klass) && job.args.first == id
      next if job.klass == 'SyncPackageVersionWorker' && !versions

      refresh = job.klass == 'SyncPackageByIdWorker' && job.queue == 'low'
      next if historical_only && !refresh
      next unless pending.add?(job.jid)
      historical += 1 if refresh
    end

    versions&.each(&record)
    queues = historical_only ? %w[low] : %w[critical low]
    queues.each { |queue| Sidekiq::Queue.new(queue).each(&record) }
    cutoff = Time.current + period
    [Sidekiq::ScheduledSet.new, Sidekiq::RetrySet.new].each do |set|
      set.scan('SyncPackage').each { |job| record.call(job) if job.at <= cutoff }
    end
    [pending.size, historical]
  end

  def self.sync_worst_one_percent
    return if %w[critical low].any? { |queue| Sidekiq::Queue.new(queue).size > 10_000 }
    Registry.frequently_synced.sort_by(&:outdated_percentage).last.sync_one_percent_of_packages
  end

  # underproduction

  def package_ids_sorted_by_usage
    @package_ids_sorted_by_usage ||= packages.production.order(dependent_repos_count: :asc).pluck(:id)
  end

  def package_ids_sorted_by_quality
    @package_ids_sorted_by_quality ||= packages.production.order(Arel.sql("(issue_metadata->>'avg_time_to_close_issue')::text::float desc")).pluck(:id)
  end

  def update_production_rankings
    packages.production.each_instance(&:update_production_ranks)
  end

  def downloads
    read_attribute(:downloads) || 0
  end

  def calculate_growth_stats(force: false)
    min_year = RegistryGrowthStat::MIN_YEAR
    end_year = Time.current.year

    # Batch load existing stats
    existing_stats = registry_growth_stats.where(year: min_year..end_year).index_by(&:year)
    last_year_stat = existing_stats[end_year - 1]

    # Fast path: if we have last year's stats and aren't forcing, just update current year
    # using registry totals instead of expensive counts
    if last_year_stat && !force
      (min_year...end_year).each do |year|
        yield(year, :skipped) if block_given?
      end

      new_packages_count = packages_count.to_i - last_year_stat.packages_count
      new_versions_count = versions_count.to_i - last_year_stat.versions_count

      stat = existing_stats[end_year] || registry_growth_stats.new(year: end_year)
      stat.update!(
        packages_count: packages_count.to_i,
        versions_count: versions_count.to_i,
        new_packages_count: new_packages_count,
        new_versions_count: new_versions_count
      )

      yield(end_year, :calculated, stat) if block_given?
      return
    end

    # Slow path: count from database using small weekly chunks
    running_packages = 0
    running_versions = 0

    (min_year..end_year).each do |year|
      existing = existing_stats[year]

      if existing && !force && year < end_year
        running_packages = existing.packages_count
        running_versions = existing.versions_count
        yield(year, :skipped) if block_given?
        next
      end

      year_start = Date.new(year, 1, 1).beginning_of_day
      year_end = Date.new(year, 12, 31).end_of_day

      chunk_size = versions_count.to_i > 1_000_000 ? 1.day : 1.week

      new_packages_count = count_in_chunks(year_start, year_end, chunk_size) do |chunk_start, chunk_end|
        packages.where(first_release_published_at: chunk_start..chunk_end).count
      end

      new_versions_count = count_in_chunks(year_start, year_end, chunk_size) do |chunk_start, chunk_end|
        versions.where(published_at: chunk_start..chunk_end).count
      end

      running_packages += new_packages_count
      running_versions += new_versions_count

      stat = existing || registry_growth_stats.new(year: year)
      stat.update!(
        packages_count: running_packages,
        versions_count: running_versions,
        new_packages_count: new_packages_count,
        new_versions_count: new_versions_count
      )

      yield(year, :calculated, stat) if block_given?
    end
  end

  def count_in_chunks(start_date, end_date, chunk_size)
    total = 0
    current = start_date.to_date
    while current <= end_date
      chunk_start = current.beginning_of_day
      chunk_end = [(current + chunk_size - 1.day).end_of_day, end_date].min
      total += yield(chunk_start, chunk_end)
      current += chunk_size
    end
    total
  end

  def find_critical_packages
    # only calculate critical packages for registries with more than 4000 packages
    return if packages_count < 4_000 
  
    if downloads > 0 && ecosystem != 'hackage' # hackage download numbers are not reliable
  
      # remove all existing critical packages
      packages.critical.update_all(critical: false)
  
      target_downloads = (downloads * 0.8).round
  
      count = 0
      critical_packages = []
      packages.active.order('downloads desc nulls last').each_instance do |p| 
        count += p.downloads
        critical_packages << p
        break if count > target_downloads
      end
  
      critical_packages.map(&:id).in_groups_of(1000, false) do |group|
        Package.where(id: group).update_all(critical: true)
      end
  
    elsif dependent_repos_count > 0
  
      # remove all existing critical packages
      packages.critical.update_all(critical: false)
  
      target_dependent_repos_count = (dependent_repos_count * 0.8).round
  
      count = 0
      critical_packages = []
      packages.active.order('dependent_repos_count desc nulls last').each_instance do |p|
        count += p.dependent_repos_count
        critical_packages << p
        break if count > target_dependent_repos_count
      end
  
      critical_packages.map(&:id).in_groups_of(1000, false) do |group|
        Package.where(id: group).update_all(critical: true)
      end
    end
  end

  private

  # Repo metadata counts are cast the same way as top_percentage_for_json
  def rankings_snapshot_sql(table)
    columns = Package::RANKED_FIELDS.map do |field|
      next "packages.#{field}" unless Package::REPO_METADATA_RANKED_FIELDS.include?(field)
      value = "(packages.repo_metadata ->> '#{field}')::text::integer"
      value = "NULLIF(#{value}, -1)" if field == :forks_count
      "#{value} AS #{field}"
    end
    # Active packages up to and including this value, minus the active packages tied at it.
    # Frame exclusion (EXCLUDE GROUP) would do the same but scales quadratically.
    counts = Package::RANKED_FIELDS.map do |field|
      active = "count(*) FILTER (WHERE status = 'active')"
      "#{active} OVER (ORDER BY #{field} DESC NULLS LAST RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) - " \
        "#{active} OVER (PARTITION BY #{field}) AS #{field}_above"
    end
    <<~SQL
      CREATE TEMPORARY TABLE #{table} AS
      SELECT id, rankings::text AS rankings, #{Package::RANKED_FIELDS.join(', ')}, #{counts.join(', ')}
      FROM (
        SELECT packages.id, packages.status, packages.rankings, #{columns.join(', ')}
        FROM packages
        WHERE packages.registry_id = #{id.to_i}
      ) ranked
    SQL
  end

  # Keys other than the ranked fields, such as underproduction, are kept
  def ranking_change(row)
    values = Package::RANKED_FIELDS.index_with { |field| row[field.to_s]&.to_i }
    rankings = Package::RANKED_FIELDS.index_with do |field|
      values[field].nil? ? nil : row["#{field}_above"].to_i.to_f / packages_count * 100
    end
    existing = begin
      JSON.parse(row['rankings'].presence || '{}')
    rescue JSON::ParserError
      {}
    end
    existing = {} unless existing.is_a?(Hash)
    merged = existing.merge(Package.with_average_ranking(rankings, values).stringify_keys)
    [row['id'].to_i, merged] unless merged == existing
  end

  def write_rankings(changes)
    return 0 if changes.empty?

    connection = self.class.connection
    values = changes.map { |package_id, rankings| "(#{package_id.to_i}, #{connection.quote(rankings.to_json)})" }
    connection.exec_update(<<~SQL)
      UPDATE packages
      SET rankings = changes.rankings::json, updated_at = #{connection.quote(Time.current)}
      FROM (VALUES #{values.join(', ')}) AS changes(id, rankings)
      WHERE packages.id = changes.id
    SQL
    changes.length
  end
end

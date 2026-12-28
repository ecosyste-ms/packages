class RepositoryRefresh
  def self.bulk_ping(repositories)
    groups = repositories.group_by { |repo| repo[:repository_url].downcase }
    matches = Package.repository_url(groups.keys).distinct.pluck(Arel.sql('lower(repository_url)'))
    jobs = matches.map do |url|
      group = groups.fetch(url)
      [group.first[:repository_url], group.pluck(:repository_id).uniq]
    end
    RepositoryPingWorker.perform_bulk(jobs) if jobs.any?
  end

  def self.process_ping(url, ids)
    packages = Package.repository_url(url)
    stale(packages.where(repository_id: ids)).distinct.pluck(:repository_id).each do |id|
      RefreshRepositoryWorker.perform_async(id, url)
    end

    fallback = packages.where.not(repository_id: ids).or(packages.where(repository_id: nil))
    fallback.for_ping.preload(:registry).limit(1000).each do |package|
      package.sync_async
      package.refresh_repo_metadata_if_stale
    end
  end

  def self.packages_for_ping(url, raw_id)
    packages = Package.repository_url(url)
    return packages unless url.is_a?(String) && url.present?
    return packages unless raw_id.is_a?(String) && raw_id.match?(/\A[1-9]\d{0,18}\z/)

    id = raw_id.to_i
    return packages unless Repository.valid_id?(id)

    refresh = new(id, url)
    RefreshRepositoryWorker.perform_async(id, url) if refresh.stale_packages.exists?
    packages.where('repository_id IS DISTINCT FROM ?', id)
  end

  def initialize(id, url)
    @id = id
    @url = url
  end

  def self.stale(packages)
    packages.where('repo_metadata_updated_at IS NULL OR repo_metadata_updated_at <= ?', 24.hours.ago)
  end

  def stale_packages
    self.class.stale(Package.repository_url(@url).where(repository_id: @id))
  end

  def perform
    started_at = Time.current
    packages = stale_packages
    package = packages.select(:id, :repository_url).take
    return unless package

    snapshot = package.fetch_repo_metadata
    return unless Repository.snapshot_id(snapshot) == @id && snapshot['host'].present?

    tags = package.fetch_tags(snapshot)
    owner = package.fetch_owner(snapshot)
    snapshot['owner_record'] = owner if owner
    package.repo_metadata = snapshot
    package.ping_issues
    package.ping_commits
    issues = package.fetch_issue_metadata

    synced_tags = Repository.sync_snapshot(snapshot, tags, started_at)
    repository = Repository.find(@id)
    return if repository.metadata_synced_at && repository.metadata_synced_at > started_at

    attributes = { repo_metadata: metadata_with_tags(repository.metadata, synced_tags),
                   repo_metadata_updated_at: started_at, updated_at: Time.current }
    attributes[:issue_metadata] = issues if issues.present?
    packages.in_batches(of: 100) { |batch| batch.update_all(attributes) }
  end

  def metadata_with_tags(metadata, tags)
    return metadata.merge('tags' => tags) if tags

    # A failed tag request must preserve each package's last successful lookup.
    Arel.sql("jsonb_set(?::jsonb, '{tags}', COALESCE(repo_metadata->'tags', '[]')::jsonb)::json", metadata.to_json)
  end
end

class PackageResponseTags
  def initialize(packages)
    @packages = packages
    ids = packages.filter_map(&:repository_id).uniq
    @repositories = Repository.where(id: ids).select(:id, :updated_at, :tags_synced_at).order(:id).index_by(&:id)
  end

  def cache_key
    @repositories.values.map(&:cache_key_with_version)
  end

  def load
    return if @repositories.empty?

    tags = Tag.where(repository_id: @repositories.keys)
              .group(:repository_id)
              .pluck(:repository_id, Arel.sql("json_agg(metadata ORDER BY position)")).to_h
    @packages.each do |package|
      repo = @repositories[package.repository_id]
      next unless repo && Repository.snapshot_id(package.repo_metadata) == repo.id

      # An empty sync is authoritative, but an unsynced repository can lack tags.
      package.response_tags = tags[repo.id] || (repo.tags_synced_at && [])
    end
  end
end

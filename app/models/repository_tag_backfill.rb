class RepositoryTagBackfill
  Snapshot = Data.define(:id, :metadata, :tags) do
    def rank
      RepositoryTagBackfill.rank(tags.size, metadata["last_synced_at"])
    end
  end

  def initialize(checkpoint)
    @checkpoint = checkpoint
  end

  def run(batch_size: 25, delay: 0, max_batches: nil)
    raise ArgumentError, "expected positive batch size and limit" unless batch_size.positive? && (!max_batches || max_batches.positive?)
    raise ArgumentError, "invalid delay" unless delay.finite? && delay >= 0

    File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
      raise "backfill already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

      state = if File.exist?(@checkpoint)
        JSON.parse(File.read(@checkpoint))
      else
        { "after" => 0, "upper" => Package.maximum(:id).to_i }
      end
      upper = state.fetch("upper")
      batches = 0
      while state.fetch("after") < upper
        rows = Package.where(id: (state["after"] + 1)..upper).order(:id).limit(batch_size)
          .pluck(:id, Arel.sql("repo_metadata::text AS raw_metadata"))
        written = import(rows)
        state["after"] = rows.size < batch_size ? upper : rows.last.first
        File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
        File.rename("#{@checkpoint}.tmp", @checkpoint)
        puts "Through package #{state['after']}/#{upper}, wrote #{written} repositories"
        batches += 1
        break if batches == max_batches
        sleep delay if delay.positive?
      end
    end
  end

  def self.rank(count, synced_at)
    # Package refresh attempts can advance even when the repository lookup failed.
    date = begin
      Time.iso8601(synced_at.to_s)
    rescue ArgumentError
      Time.at(0)
    end
    [count.positive? ? 1 : 0, date, count]
  end

  def snapshot(metadata)
    id = Repository.snapshot_id(metadata)
    return unless id

    tags = metadata["tags"]
    tags = [] unless tags.is_a?(Array)
    tags = tags.select { |tag| tag.is_a?(Hash) && tag["name"].is_a?(String) }
    Snapshot.new(id, metadata.except("tags"), tags)
  end

  def import(rows)
    candidates = {}
    rows.each do |_, raw|
      next unless raw
      copy = snapshot(JSON.parse(raw, max_nesting: false))
      next unless copy

      current = candidates[copy.id]
      candidates[copy.id] = copy if !current || (copy.rank <=> current.rank).positive?
    end
    return 0 if candidates.empty?

    Repository.transaction do
      attributes = candidates.values.sort_by(&:id).map { |copy| { id: copy.id, metadata: copy.metadata } }
      inserted = Repository.insert_all(attributes, returning: [:id]).rows.flatten
      existing = Repository.where(id: candidates.keys - inserted).lock.order(:id)
      existing.pluck(:id, :tags_synced_at, Arel.sql("metadata ->> 'last_synced_at'"),
        Arel.sql("(SELECT count(*) FROM tags WHERE repository_id = repositories.id)")).each do |id, synced, date, count|
        candidates.delete(id) if synced || (candidates.fetch(id).rank <=> self.class.rank(count, date)) <= 0
      end

      replacements = candidates.keys - inserted
      if replacements.any?
        update = Arel.sql(<<~SQL)
          metadata = CASE WHEN repositories.metadata_synced_at IS NULL
            THEN EXCLUDED.metadata ELSE repositories.metadata END,
          updated_at = EXCLUDED.updated_at
        SQL
        Repository.upsert_all(attributes.select { |row| replacements.include?(row[:id]) }, on_duplicate: update)
        Tag.where(repository_id: replacements).delete_all
      end
      candidates.each_value.lazy.flat_map do |copy|
        copy.tags.each_with_index.map do |tag, position|
          { repository_id: copy.id, position: position, metadata: tag }
        end
      end.each_slice(1000) { |tags| Tag.insert_all!(tags) }
      candidates.size
    end
  end
end

class Repository < ApplicationRecord
  has_many :tags, -> { order(:position) }

  def self.snapshot_id(snapshot)
    id = snapshot["id"] if snapshot.is_a?(Hash)
    id if valid_id?(id)
  end

  def self.valid_id?(id)
    id.is_a?(Integer) && id.between?(1, 2**63 - 1)
  end

  def self.sync_snapshot(snapshot, raw_tags, started_at)
    id = snapshot_id(snapshot)
    return raw_tags unless id

    metadata = snapshot.except('tags')
    transaction do
      insert_all([{ id: id, metadata: metadata }], returning: false)
      repository = lock.find(id)
      repository.apply_metadata(metadata, started_at)
      current = repository.tags.pluck(:metadata) if raw_tags
      refresh_tags = raw_tags && (!repository.tags_synced_at || repository.tags_synced_at < started_at)
      repository.tags_synced_at = started_at if refresh_tags
      repository.save! if repository.changed?
      next current unless refresh_tags

      tags = raw_tags.select { |tag| tag.is_a?(Hash) && tag['name'].is_a?(String) }
      next raw_tags if current == tags

      Tag.where(repository_id: id).delete_all
      Tag.insert_all!(tags.each_with_index.map do |tag, position|
        { repository_id: id, position: position, metadata: tag }
      end)
      raw_tags
    end
  end

  def apply_metadata(snapshot, started_at)
    # Older rows only recorded the tag sync that wrote their metadata.
    last_sync = metadata_synced_at || tags_synced_at
    return if last_sync && last_sync >= started_at

    if snapshot['owner_record'].blank? && metadata['owner_record'].present? && same_owner?(snapshot)
      snapshot['owner_record'] = metadata['owner_record']
    end
    self.metadata = snapshot
    self.metadata_synced_at = started_at
  end

  def same_owner?(snapshot)
    return false unless snapshot['owner'].present? && snapshot['owner'] == metadata['owner']
    return false unless snapshot['host'].is_a?(Hash) && metadata['host'].is_a?(Hash)

    snapshot['host']['name'].present? && snapshot['host']['name'] == metadata['host']['name']
  end
end

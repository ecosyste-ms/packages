class Repository < ApplicationRecord
  has_many :tags, -> { order(:position) }

  def self.sync_tags(snapshot, raw_tags, started_at)
    id = snapshot['id']
    return raw_tags unless id.is_a?(Integer) && id.between?(1, 2**63 - 1)

    metadata = snapshot.except('tags')
    tags = raw_tags.select { |tag| tag.is_a?(Hash) && tag['name'].is_a?(String) }
    transaction do
      insert_all([{ id: id, metadata: metadata }], returning: false)
      repository = lock.find(id)
      current = repository.tags.pluck(:metadata)
      next current if repository.tags_synced_at && repository.tags_synced_at >= started_at

      repository.update!(metadata: metadata, tags_synced_at: started_at)
      next raw_tags if current == tags

      Tag.where(repository_id: id).delete_all
      Tag.insert_all!(tags.each_with_index.map do |tag, position|
        { repository_id: id, position: position, metadata: tag }
      end)
      raw_tags
    end
  end
end

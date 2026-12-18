class Repository < ApplicationRecord
  has_many :tags, -> { order(:position) }

  def self.sync_tags(snapshot, started_at)
    id = snapshot['id']
    return unless id.is_a?(Integer) && id.between?(1, 2**63 - 1)

    metadata = snapshot.except('tags')
    tags = snapshot.fetch('tags')
    transaction do
      insert_all([{ id: id, metadata: metadata }], returning: false)
      repository = lock.find(id)
      next if repository.tags_synced_at && repository.tags_synced_at >= started_at

      repository.update!(metadata: metadata, tags_synced_at: started_at)
      next if repository.tags.pluck(:metadata) == tags

      Tag.where(repository_id: id).delete_all
      Tag.insert_all!(tags.each_with_index.map do |tag, position|
        { repository_id: id, position: position, metadata: tag }
      end)
    end
  end
end

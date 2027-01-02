class Artifact < ApplicationRecord
  SYNC_ATTRIBUTES = %i[
    identifier
    filename
    kind
    download_url
    size
    published_at
    status
    integrity
    metadata
  ].freeze

  validates_presence_of :version_id, :identifier
  validates_uniqueness_of :identifier, scope: :version_id

  belongs_to :version

  def self.sync_files(files_by_version)
    incoming = {}
    files_by_version.each do |version_id, files|
      files.each do |file|
        row = file.symbolize_keys.slice(*SYNC_ATTRIBUTES)
        raise ArgumentError, 'Artifact identifier is required' if row[:identifier].blank?

        row[:metadata] = row[:metadata]&.deep_stringify_keys
        row[:published_at] = type_for_attribute('published_at').cast(row[:published_at])
        incoming[[version_id, row[:identifier]]] = SYNC_ATTRIBUTES.index_with { |key| row[key] }.merge(version_id: version_id)
      end
    end

    transaction do
      removed = []
      where(version_id: files_by_version.keys).pluck(:id, :version_id, *SYNC_ATTRIBUTES).each do |id, version_id, *values|
        stored = SYNC_ATTRIBUTES.zip(values).to_h.merge(version_id: version_id)
        key = [version_id, stored[:identifier]]
        if incoming.key?(key)
          incoming.delete(key) if incoming[key] == stored
        elsif stored[:status] != 'removed'
          removed << id
        end
      end
      where(id: removed).update_all(status: 'removed', updated_at: Time.current) if removed.any?
      if incoming.any?
        upsert_all(incoming.values, unique_by: [:version_id, :identifier], update_only: SYNC_ATTRIBUTES - [:identifier])
      end
    end
  end

  def self.lookup(params)
    exact_integrity = params[:integrity].presence&.to_s
    normalized_integrity = Version.normalize_integrity(params)
    return if exact_integrity.blank? && normalized_integrity.blank?
    return where(integrity: normalized_integrity) if exact_integrity == normalized_integrity

    if exact_integrity.present?
      exact_matches = where(integrity: exact_integrity)
      return exact_matches if exact_matches.exists?
    end

    where(integrity: normalized_integrity)
  end
end

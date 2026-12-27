class Tag < ApplicationRecord
  belongs_to :repository

  def self.related_versions(package, tags)
    numbers = tags.filter_map(&:version_number).uniq
    candidates = numbers.flat_map { |number| [number, "v#{number}"] }
    package.versions.where(number: candidates).order(:number).select(:number)
           .group_by { |version| version.number.delete_prefix("v") }
  end

  def self.for_versions(pairs)
    matches = Hash.new { |hash, id| hash[id] = [] }
    pairs.group_by { |_, number| number.bytesize <= 2048 }.each do |indexed, group|
      keys = group.map { |id, number| { id: id, number: number } }
      # The partial index omits long names. Keep those lookups separate.
      rows = find_by_sql([<<~SQL, JSON.generate(keys)])
        SELECT wanted.id AS repository_id, hit.metadata
        FROM jsonb_to_recordset(?::jsonb) AS wanted(id bigint, number text)
        CROSS JOIN LATERAL (
          SELECT metadata FROM tags
          WHERE repository_id = wanted.id AND version_number = wanted.number
          #{"AND octet_length(version_number) <= 2048" if indexed}
          ORDER BY position LIMIT 1
        ) hit
      SQL
      rows.each { |row| matches[row.repository_id] << row.metadata }
    end
    matches
  end

  def self.for_version(number)
    version = number.delete_prefix("v")
    matches = where(version_number: version)
    return matches if version.bytesize > 2048

    matches.where("octet_length(version_number) <= 2048")
  end
end

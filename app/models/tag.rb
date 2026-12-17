class Tag < ApplicationRecord
  belongs_to :repository

  def self.for_version(number)
    version = number.delete_prefix("v")
    matches = where(version_number: version)
    return matches if version.bytesize > 2048

    matches.where("octet_length(version_number) <= 2048")
  end
end

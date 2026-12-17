class Repository < ApplicationRecord
  has_many :tags, -> { order(:position) }
end

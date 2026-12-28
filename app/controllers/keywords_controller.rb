class KeywordsController < ApplicationController
  include KeywordReads
  prepend_around_action :keyword_read_headers

  def index
    @pagy, @keywords = pagy_array(keyword_counts || Package.keywords)
  end

  def show
    @keyword = params[:id]

    @related_keywords = read_keywords(active: true, source: "mixed", &:related) || Rails.cache.fetch(["related_keywords", "html", @keyword], expires_in: 1.day) do
      Package.active.related_keywords(@keyword)
    end

    scope = Package.active.keyword(@keyword).includes(:registry).order(Arel.sql("(rankings->>'average')::text::float").asc)
    @pagy, @packages = pagy_countless(scope.for_cards)
  end
end
class Api::V1::KeywordsController < Api::V1::ApplicationController
  include KeywordReads
  prepend_around_action :keyword_read_headers

  def index
    keywords = keyword_counts || Package.keywords

    @pagy, @keywords = pagy_array(keywords)
  end

  def show
    @keyword = params[:id]

    scope = Package.keyword(@keyword).includes(:registry, maintainers: :registry)
    if (page = keyword_page(scope))
      @pagy, @packages, @related_keywords = page
    else
      @related_keywords = Rails.cache.fetch(["related_keywords", "api", @keyword], expires_in: 1.day) do
        Package.related_keywords(@keyword)
      end
      @pagy, @packages = pagy_countless(scope)
    end
    fresh_when(@packages, public: true)
  end
end
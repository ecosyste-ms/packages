class RegistriesController < ApplicationController
  include KeywordReads
  prepend_around_action :keyword_read_headers, only: %i[keywords keyword]

  def index
    redirect_to root_path
  end

  def status
    @registries = Registry.supports_scheduled_sync.sort_by(&:outdated_percentage).reverse.select{|r| r.outdated_packages_count > 500 }
  end

  def show
    redirect_to registry_packages_path(params[:id])
  end

  def keywords
    @registry = Registry.find_by_name!(params[:id])
    @scope = keyword_counts || @registry.keywords || []
    raise ActiveRecord::RecordNotFound if @scope.empty?
    @pagy, @keywords = pagy_array(@scope)
    @keywords ||= []
  end

  def keyword
    @registry = Registry.find_by_name!(params[:id])
    @keyword = params[:keyword]
    scope = @registry.packages.keyword(@keyword)
    if (page = keyword_page(scope.for_cards))
      @pagy, @packages, @related_keywords = page
      return
    end

    @related_keywords = Rails.cache.fetch(["related_keywords", @registry.id, @keyword], expires_in: 1.day) do
      @registry.packages.related_keywords(@keyword)
    end

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    else
      scope = scope.order('updated_at desc')
    end
    @pagy, @packages = pagy_package_cards(scope)
  end
end

class Api::V1::ApplicationController < ApplicationController
  MAX_PAGE = 100

  before_action :set_api_cache_headers
  before_action :reject_deep_pagination
  after_action { pagy_headers_merge(@pagy) if @pagy }

  def stale_nested_version_response?(packages, records: nil, etag: nil)
    if ENV["SHARED_PACKAGE_TAGS"] == "true"
      tags = PackageResponseTags.new(packages)
      return false unless stale?(etag: [:shared_package_tags, etag || records, tags.cache_key], public: true)

      tags.load
      true
    elsif etag
      stale?(etag: etag, public: true)
    else
      stale?(records, public: true)
    end
  end

  def default_url_options(options = {})
    Rails.env.production? ? { :protocol => "https" }.merge(options) : options
  end

  def set_api_cache_headers
    set_cache_headers(cdn_ttl: 1.hour)
  end

  def reject_deep_pagination
    return unless params[:page].to_i > MAX_PAGE
    render json: { error: "Pagination is capped at page #{MAX_PAGE}. Use the data exports at https://packages.ecosyste.ms/open-data for bulk access." }, status: :bad_request
  end
end

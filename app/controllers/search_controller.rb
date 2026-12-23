class SearchController < ApplicationController
  include PackageSearchReads

  def index
    return head :not_acceptable unless request.format.html? || request.format.all?
    load_package_search
  rescue ClickhouseReader::Unavailable
    no_store
    @unavailable = true
    render :index, status: :service_unavailable
  end

  def invalid_search(_message)
    head :bad_request
  end

  def missing_search_page
    head :not_found
  end
end

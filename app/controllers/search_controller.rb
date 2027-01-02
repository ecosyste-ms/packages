class SearchController < ApplicationController
  include PackageSearchReads

  def index
    return head :not_acceptable unless request.format.html? || request.format.all?
    load_package_search
  rescue ClickhouseReader::Unavailable => error
    no_store
    @unavailable = true
    busy = error.is_a?(ClickhouseReader::Busy)
    response.set_header("Retry-After", "2") if busy
    render :index, status: busy ? :too_many_requests : :service_unavailable
  end

  def invalid_search(_message)
    head :bad_request
  end

  def missing_search_page
    head :not_found
  end
end

class Api::V1::NamespacesController < Api::V1::ApplicationController
  include NamespaceReads

  def index
    @registry = Registry.find_by_name!(params[:registry_id])
    @pagy, @namespaces = namespace_page
    fresh_when(etag: @namespaces, public: true)
  end

  def show
    @registry = Registry.find_by_name!(params[:registry_id])
    @namespace = params[:id]
    @packages_count = @registry.packages.namespace(@namespace).count
    fresh_when(@packages_count, public: true)
  end

  def packages
    @registry = Registry.find_by_name!(params[:registry_id])
    @namespace = params[:id]
    @pagy, @packages = pagy_countless(@registry.packages.includes(:registry,{maintainers: :registry}).namespace(@namespace).order('latest_release_published_at DESC'))
    fresh_when(@packages, public: true)
  end
end
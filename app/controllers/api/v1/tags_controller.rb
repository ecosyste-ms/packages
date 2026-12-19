class Api::V1::TagsController < Api::V1::ApplicationController
  def index
    registry = Registry.find_by_name!(params[:registry_id])
    packages = registry.packages.select(:id, :repository_id)
    package = find_package_with_normalization!(registry, params[:package_id], packages: packages)
    @pagy, tags = pagy_countless(Tag.where(repository_id: package.repository_id).order(:position))
    render json: tags.map(&:metadata)
  end
end

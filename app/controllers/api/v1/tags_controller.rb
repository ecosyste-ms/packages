class Api::V1::TagsController < Api::V1::ApplicationController
  def index
    registry = Registry.find_by_name!(params[:registry_id])
    packages = registry.packages.select(:id, :name, :repository_id)
    package = find_package_with_normalization!(registry, params[:package_id], packages: packages)
    @pagy, tags = pagy_countless(Tag.where(repository_id: package.repository_id).order(:position))
    versions = Tag.related_versions(package, tags).transform_values do |matches|
      matches.map do |version|
        { number: version.number, version_url: api_v1_registry_package_version_url(registry, package, version) }
      end
    end
    render json: tags.map { |tag| tag.metadata.merge("related_versions" => versions.fetch(tag.version_number, [])) }
  end
end

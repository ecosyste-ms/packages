module NamespaceReads
  extend ActiveSupport::Concern
  include ClickhouseReads

  included do
    prepend_around_action :namespace_headers, only: :index
  end

  def namespace_headers(&block)
    with_clickhouse_headers(clickhouse_enabled?("CLICKHOUSE_NAMESPACES_REGISTRIES", params[:registry_id]), &block)
  end

  def namespace_page
    page = clickhouse_result do
      ClickhouseNamespaces.page(@registry.id, pagy_get_page({}), pagy_get_limit({}))
    end
    return page if page

    counts = @registry.packages.where.not(namespace: nil).group(:namespace)
                      .order(Arel.sql('COUNT(id) DESC, namespace COLLATE "C" ASC')).count
    pagy_array(counts.to_a)
  end
end

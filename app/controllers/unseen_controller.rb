class UnseenController < ApplicationController
  include ClickhouseReads
  prepend_around_action :unseen_headers, only: :index

  def unseen_headers(&block)
    with_clickhouse_headers(clickhouse_enabled?("CLICKHOUSE_UNSEEN_REGISTRIES", params[:registry] || "global"), &block)
  end

  def index
    @registry = Registry.find_by_name!(params[:registry]) if params[:registry]
    scope = Package.includes(:registry).with_repo_metadata.where('packages.downloads > ?', 100_000)
                   .where("(repo_metadata ->> 'stargazers_count')::text::integer BETWEEN 1 AND 99")
    filtered = scope.for_cards
    filtered = filtered.where(registry_id: @registry.id) if @registry
    page = clickhouse_result do
      pagy = Pagy::Countless.new(page: pagy_get_page({}), limit: pagy_get_limit({}))
      ClickhouseDiscovery.unseen(@registry, filtered, pagy)
    end

    if page
      @pagy, @packages, counts = page
    else
      counts = Rails.cache.fetch("unseen_registry_counts", expires_in: 1.hour) { scope.pluck(:registry_id).tally }
      @pagy, @packages = pagy_countless(filtered.order(Arel.sql("(repo_metadata ->> 'stargazers_count')::text::integer ASC"), :id))
    end
    @registries = Registry.where(id: counts.keys).map { |r| [r, counts.fetch(r.id)] }.sort_by { |_, count| -count }
  end

  def ecosystem
    @ecosystem = params[:ecosystem]
    @registry = Registry.for_ecosystem_lookup(@ecosystem).take || Registry.find_by(name: @ecosystem)
    raise ActiveRecord::RecordNotFound, "Registry with ecosystem or name '#{@ecosystem}' not found" if @registry.nil?
    redirect_to unseen_path(registry: @registry.name)
  end
end

# frozen_string_literal: true

module Ecosystem
  class Huggingface < Base
    class RetryableError < RuntimeError; end

    API_URL = "https://huggingface.co/api/models"
    PAGE_SIZE = 1_000
    MAX_PAGES_PER_SYNC = 50
    SYNC_MISSING_CURSOR_KEY = "sync_missing_packages_cursor"

    def historical_sync_budget(period)
      # Reserve a third of the throttle for new models and recent updates.
      budget = super
      budget - budget / 3 if budget
    end

    def has_dependent_repos?
      false
    end

    def sync_missing_packages_incrementally?
      true
    end

    def sync_missing_packages_async
      url = sync_missing_packages_cursor
      enqueued = 0

      MAX_PAGES_PER_SYNC.times do
        response = request(url)
        raise "Hugging Face models API returned #{response.status}" unless response.success?

        names = Oj.load(response.body).filter_map { |model| model["id"].presence || model["modelId"].presence }.uniq
        existing_names = @registry.packages.where(name: names).pluck(:name).to_set
        jobs = names.reject { |name| existing_names.include?(name) }.map { |name| [@registry.id, name] }
        jobs.each_slice(1_000) { |batch| SyncPackageWorker.perform_bulk(batch) }
        enqueued += jobs.length

        # The last page has no next link; staying on it picks up models created after it.
        next_url = next_page_url(response.headers["link"])
        break if next_url.blank?

        url = next_url
        save_sync_missing_packages_cursor(url)
      end

      enqueued
    rescue => e
      Rails.logger.error("Error syncing missing Hugging Face models for registry #{@registry.id}: #{e.message}")
      enqueued.to_i
    end

    def request(url, options = {})
      token = ENV["HF_TOKEN"]
      if token.present? && URI.parse(url).host == "huggingface.co"
        options[:headers] ||= {}
        options[:headers]["Authorization"] = "Bearer #{token}"
      end
      super
    end

    def purl_params(package, version = nil)
      namespace, name = package.name.split("/", 2)
      {
        type: purl_type,
        namespace: name.present? ? namespace : nil,
        name: (name || namespace).encode("iso-8859-1"),
        version: version.try(:number).try(:encode, "iso-8859-1")
      }
    end

    def registry_url(package, version = nil)
      url = "#{@registry_url}/#{package.name}"
      version.present? ? "#{url}/tree/#{version}" : url
    end

    def download_url(_package, _version = nil)
      nil
    end

    def documentation_url(package, version = nil)
      registry_url(package, version)
    end

    def install_command(package, version = nil)
      command = "hf download #{package.name}"
      version.present? ? "#{command} --revision #{version}" : command
    end

    def check_status(package)
      metadata = fetch_package_metadata(package.name)
      return "removed" if metadata == false
      return false if metadata.nil?
      return false unless current_model?(package, map_package_metadata(metadata))

      nil
    rescue RetryableError, Faraday::TimeoutError, Faraday::ConnectionFailed
      false
    end

    def current_model?(package, data)
      return false unless data && package.name == data[:name]

      stored = package.metadata.to_h["huggingface_id"]
      incoming = data.dig(:metadata, :huggingface_id)
      stored.blank? || incoming.blank? || stored == incoming
    end

    def with_package_sync_lock(data)
      Package.transaction do
        # A new name has no row to lock until the first sync commits.
        if (key = data.dig(:metadata, :normalized_name))
          connection = Package.connection
          lock = connection.quote("huggingface:#{registry.id}:#{key}")
          connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{lock}, 0))")
        end
        yield
      end
    end

    def after_package_sync(&block)
      ActiveRecord.after_all_transactions_commit(&block)
    end

    def after_package_synced(package)
      # update_details reloads the package. Reuse this registry's cached model for the status check.
      package.registry = registry
    end

    def backfill_normalized_names(batch_size: 500)
      # Model IDs were first stored on 2026-12-15.
      cursor = [Time.utc(2026, 12, 15, 9), 0]
      packages = registry.packages
      updated = 0
      loop do
        rows = packages.where("(updated_at, id) > (?, ?)", *cursor)
                       .order(:updated_at, :id).limit(batch_size).pluck(:updated_at, :id)
        break if rows.empty?

        missing = packages.where(id: rows.map(&:last))
                          .where("metadata->>'normalized_name' IS NULL")
                          .where("json_typeof(metadata->'huggingface_id') = 'string'")
                          .where("metadata->>'huggingface_id' ~ '[^[:space:]]'")
        updated += missing.update_all(<<~SQL.squish)
          metadata = jsonb_set(metadata::jsonb, '{normalized_name}', to_jsonb('hf:' || (metadata->>'huggingface_id')))::json
        SQL
        cursor = rows.last
      end
      updated
    end

    def package_for_sync(requested, data)
      canonical = data.fetch(:name)
      records = registry.packages.where(name: [requested, canonical]).order(:id).lock.index_by(&:name)
      source = records[requested]
      target = records[canonical]
      return skip_sync(source) if source && target && source != target
      return skip_sync(target) if target && !current_model?(target, data)

      package = source || target
      identifier = data.dig(:metadata, :huggingface_id)
      if (key = data.dig(:metadata, :normalized_name))
        return target if target && target.metadata.to_h["huggingface_id"] == identifier

        matches = registry.packages.where("metadata->>'normalized_name' = ?", key).limit(2).lock.to_a
        return skip_sync(package) if matches.size > 1
        return skip_sync(package) if package && matches.any? && matches.first != package

        package ||= matches.first
      end
      return registry.packages.new(name: canonical) unless package
      return package if package.name == canonical
      return skip_sync(package) unless identifier && package.metadata.to_h["huggingface_id"] == identifier

      package.name = canonical
      package
    end

    def skip_sync(package)
      package&.update_columns(last_synced_at: Time.current)
      nil
    end

    def all_package_names
      names = []
      url = catalogue_url

      while url.present?
        response = request(url)
        raise "Hugging Face models API returned #{response.status}" unless response.success?

        names.concat(Oj.load(response.body).filter_map { |model| model["id"].presence || model["modelId"].presence })
        url = next_page_url(response.headers["link"])
      end

      names.uniq
    rescue => e
      Rails.logger.warn("Error listing Hugging Face models: #{e.message}")
      []
    end

    def recently_updated_package_names
      get_json_array("#{API_URL}?limit=300&sort=lastModified&direction=-1")
        .filter_map { |model| model["id"].presence || model["modelId"].presence }
    rescue => e
      Rails.logger.warn("Error listing recently updated Hugging Face models: #{e.message}")
      []
    end

    def fetch_package_metadata_uncached(name)
      response = request("#{API_URL}/#{encoded_model_name(name)}")
      # Anonymous requests for missing or private models get 401, not 404
      return false if [400, 401, 404, 410].include?(response.status)
      if response.status == 429 || response.status.between?(500, 599)
        raise RetryableError, "Hugging Face model #{name} returned HTTP #{response.status}"
      end
      return nil unless response.success?

      Oj.load(response.body)
    rescue RetryableError, Faraday::TimeoutError, Faraday::ConnectionFailed
      raise
    rescue => e
      Rails.logger.warn("Error fetching Hugging Face model #{name}: #{e.message}")
      nil
    end

    def map_package_metadata(model)
      return false unless model.is_a?(Hash)

      name = model["id"].presence || model["modelId"].presence
      return false if name.blank?

      namespace = name.split("/", 2).first if name.include?("/")
      identifier = model["_id"].presence if model["_id"].is_a?(String)
      card_data = sanitize_card_data(model["cardData"])
      tags = sanitize_card_value(Array(model["tags"]))

      {
        name: name,
        namespace: namespace,
        licenses: license_for(card_data, tags),
        keywords_array: tags.reject(&:blank?),
        downloads: model["downloads"],
        downloads_period: "last-month",
        versions: [model],
        metadata: {
          huggingface_id: identifier,
          normalized_name: identifier && "hf:#{identifier}",
          author: model["author"],
          created_at: model["createdAt"],
          last_modified: model["lastModified"],
          likes: model["likes"],
          pipeline_tag: model["pipeline_tag"],
          library_name: model["library_name"],
          gated: model["gated"],
          private: model["private"],
          disabled: model["disabled"],
          card_data: card_data,
          files: Array(model["siblings"]).filter_map { |file| file["rfilename"] }.presence
        }.compact
      }
    end

    def merge_existing_metadata(existing, metadata)
      existing.slice("huggingface_id", "normalized_name").merge(metadata)
    end

    def dependencies_metadata(_name, version, package)
      model = Array(package[:versions]).first
      return [] unless model.is_a?(Hash) && model["sha"] == version

      # Tags are "base_model:<id>" or "base_model:<relation>:<id>"
      base_models = {}
      Array(model["tags"]).each do |tag|
        prefix, *rest = tag.split(":")
        next unless prefix == "base_model"

        if rest.length == 2
          base_models[rest[1]] = rest[0]
        elsif rest.length == 1
          base_models[rest[0]] ||= "base_model"
        end
      end

      base_models.map do |base_model, relation|
        { package_name: base_model, requirements: "*", kind: relation, optional: false, ecosystem: "huggingface" }
      end
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      Array(pkg_metadata[:versions]).filter_map do |model|
        revision = model["sha"].presence
        next if revision.blank? || existing_version_numbers.include?(revision)

        {
          number: revision,
          published_at: model["lastModified"],
          metadata: {
            revision: revision,
            created_at: model["createdAt"],
            last_modified: model["lastModified"]
          }.compact
        }
      end.uniq { |version| version[:number] }
    end

    def next_page_url(link_header)
      link_header.to_s.split(",").each do |link|
        next unless link.match?(/rel=[\"']?next[\"']?/)

        url = link.match(/<([^>]+)>/)&.captures&.first
        return URI.join(API_URL, url).to_s if url.present?
      end

      nil
    end

    def sync_missing_packages_cursor
      @registry.metadata.to_h[SYNC_MISSING_CURSOR_KEY].presence || catalogue_url
    end

    def save_sync_missing_packages_cursor(cursor)
      @registry.update!(metadata: @registry.metadata.to_h.merge(SYNC_MISSING_CURSOR_KEY => cursor))
    end

    def license_for(card_data, tags)
      return card_data["license"] if card_data.is_a?(Hash) && card_data["license"].present?

      Array(tags).find { |tag| tag.start_with?("license:") }&.delete_prefix("license:")
    end

    def sanitize_card_data(card)
      sanitize_card_value(card)
    end

    # PostgreSQL rejects NULs in text columns and when evaluating metadata indexes.
    def sanitize_card_value(value)
      case value
      when String
        value.tr("\u0000", "\uFFFD")
      when Array
        value.map { |item| sanitize_card_value(item) }
      when Hash
        value.to_h { |key, item| [sanitize_card_value(key), sanitize_card_value(item)] }
      else
        value
      end
    end

    def encoded_model_name(name)
      name.to_s.split("/").map { |segment| CGI.escape(segment) }.join("/")
    end

    def catalogue_url
      "#{API_URL}?limit=#{PAGE_SIZE}&sort=createdAt&direction=1"
    end
  end
end

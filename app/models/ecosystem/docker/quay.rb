# frozen_string_literal: true

module Ecosystem
  class Docker
    class Quay < Docker
      CURSOR_KEY = 'sync_missing_packages_cursor'
      API_COOLDOWN = "packages:#{Rails.env}:quay.io:cooldown".freeze

      def request(url, options = {})
        return super unless url.start_with?('https://quay.io/')

        with_request_cooldown(API_COOLDOWN, url) { super }
      end

      def sync_missing_packages_incrementally?
        true
      end

      def sync_missing_packages_async
        state = @registry.metadata.to_h[CURSOR_KEY]
        cursor = state.is_a?(Hash) ? state.fetch('token') : state
        page = listing_page(cursor, state)
        names = public_image_names(page)
        next_cursor = page['next_page']
        if !next_cursor.nil? && (!next_cursor.is_a?(String) || next_cursor.blank? || next_cursor == cursor)
          raise CatalogUnavailable, 'Invalid Quay listing cursor'
        end

        signature = Digest::SHA256.hexdigest(names.to_json) if names.any?
        first_page = state.is_a?(Hash) ? state['first_page'] : nil
        @registry.with_lock do
          next 0 if @registry.read_only? || @registry.metadata.to_h[CURSOR_KEY] != state

          # Quay can return page one with HTTP 200 for an invalid cursor.
          if cursor && signature && signature == first_page
            Rails.logger.warn("Quay repeated the first page for registry #{@registry.id}, resuming with its new cursor")
            names = []
          end

          missing = names - @registry.packages.where(name: names).pluck(:name)
          jobs = missing.map { |name| [@registry.id, name] }
          queued = jobs.empty? ? [] : SyncPackageWorker.perform_bulk(jobs)
          first_page = signature unless cursor
          progress = { 'token' => next_cursor, 'first_page' => first_page } if next_cursor
          @registry.merge_metadata_key(CURSOR_KEY, progress)
          queued.compact.size
        end
      end

      def listing_page(cursor, state)
        response = request(listing_url(cursor))
        if cursor && [400, 410].include?(response.status)
          @registry.with_lock do
            if !@registry.read_only? && @registry.metadata.to_h[CURSOR_KEY] == state
              @registry.merge_metadata_key(CURSOR_KEY, nil)
            end
          end
        end
        raise CatalogUnavailable, "Quay listing returned HTTP #{response.status}" unless response.success?

        JSON.parse(response.body)
      rescue JSON::ParserError, Faraday::Error, RateLimited => error
        raise CatalogUnavailable, "Quay listing failed (#{error.class})"
      end

      def public_image_names(page)
        unless page.is_a?(Hash) && page['repositories'].is_a?(Array)
          raise CatalogUnavailable, 'Invalid Quay repository listing'
        end

        page['repositories'].each_with_index.filter_map do |repo, index|
          unless repo.is_a?(Hash) && %w[namespace name kind].all? { |key| repo[key].is_a?(String) && repo[key].present? } &&
                 [true, false].include?(repo['is_public'])
            Rails.logger.warn("Skipping malformed Quay repository at position #{index} for registry #{@registry.id}")
            next
          end
          next unless repo['is_public'] == true && repo['kind'] == 'image'

          "#{repo['namespace']}/#{repo['name']}"
        end.uniq
      end

      def registry_url(package, _version = nil)
        "https://quay.io/repository/#{package.name}"
      end

      def check_status_url(package)
        "https://quay.io/api/v1/repository/#{package.name}?includeTags=false"
      end

      def check_status(package)
        metadata = fetch_package_metadata(package.name)
        return 'removed' if metadata.nil?
        return false unless metadata

        nil
      rescue CatalogUnavailable
        false
      end

      def fetch_package_metadata_uncached(name)
        url = "https://quay.io/api/v1/repository/#{name}?includeTags=false&includeStats=true"
        response = request(url, headers: { 'Accept' => 'application/json' })
        return nil if [404, 410].include?(response.status)
        return false if [400, 401, 422].include?(response.status)
        if response.status == 403
          error = JSON.parse(response.body)
          return false if error.is_a?(Hash) && error['status'] == 403 && error['type'].to_s.start_with?('https://quay.io/api/v1/error/')
        end
        raise CatalogUnavailable, "Quay metadata returned HTTP #{response.status}" unless response.success?

        json = JSON.parse(response.body)
        unless json.is_a?(Hash) && %w[namespace name].all? { |key| json[key].is_a?(String) && json[key].present? }
          raise CatalogUnavailable, 'Invalid Quay repository metadata'
        end
        json
      rescue JSON::ParserError, Faraday::Error => error
        raise CatalogUnavailable, "Quay metadata failed (#{error.class})"
      end

      def map_package_metadata(package)
        return nil unless package && package['name']
        full_name = "#{package['namespace']}/#{package['name']}"
        {
          name: full_name,
          namespace: package['namespace'],
          description: package['description'],
          repository_url: find_repository_url(URI.extract(package['description'].to_s, %w[http https]).map { |u| u.chomp(')').chomp('.') }),
          downloads: Array(package['stats']).sum { |d| d['count'].to_i },
          downloads_period: 'last-90-days',
          status: package['state'] == 'NORMAL' ? nil : package['state']&.downcase,
        }
      end

      def versions_metadata(pkg_metadata, existing_version_numbers = [])
        page = 1
        tags = []
        loop do
          response = request("https://quay.io/api/v1/repository/#{pkg_metadata[:name]}/tag/?limit=100&onlyActiveTags=true&page=#{page}")
          raise CatalogUnavailable, "Quay tag page #{page} returned HTTP #{response.status}" unless response.success?

          json = JSON.parse(response.body)
          unless json.is_a?(Hash) && json['tags'].is_a?(Array) && [true, false].include?(json['has_additional'])
            raise CatalogUnavailable, "Invalid Quay tag page #{page}"
          end
          if json['page'] != page || (json['has_additional'] && json['tags'].empty?)
            raise CatalogUnavailable, "Incomplete Quay tag page #{page}"
          end
          unless json['tags'].all? { |tag| tag.is_a?(Hash) && tag['name'].present? }
            raise CatalogUnavailable, "Invalid tag on Quay page #{page}"
          end
          tags.concat(json['tags'])
          break unless json['has_additional']
          page += 1
        end
        tags.map do |t|
          {
            number: t['name'],
            published_at: t['last_modified'],
            metadata: {
              digest: t['manifest_digest'],
              size: t['size'],
            },
          }
        end
      end

      def all_package_names
        list_repositories
      end

      def namespace_package_names(namespace)
        list_repositories(namespace: namespace)
      end

      def listing_url(cursor, namespace = nil)
        url = "https://quay.io/api/v1/repository?public=true"
        url += "&namespace=#{CGI.escape(namespace)}" if namespace
        url += "&next_page=#{CGI.escape(cursor)}" if cursor
        url
      end

      def list_repositories(namespace: nil)
        names = []
        cursor = nil
        10_000.times do
          json = get_json(listing_url(cursor, namespace))
          break unless json && json['repositories'].present?
          names.concat(json['repositories'].map { |r| "#{r['namespace']}/#{r['name']}" })
          cursor = json['next_page']
          break unless cursor
        end
        names
      rescue
        []
      end
    end
  end
end

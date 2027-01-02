# frozen_string_literal: true

module Ecosystem
  class Elpa < Base
    def sync_maintainers_inline?
      true
    end

    def self.purl_type
      'melpa'
    end

    def version_scheme
      # ELPA releases can have any number of dot-separated numeric components.
      'gem'
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/#{package.name}.html"
    end

    def download_url(package, version)
      return nil unless version.present?
      single = version.respond_to?(:metadata) && version.metadata&.dig('archive_type') == 'single'
      extension = single ? 'el' : 'tar'
      "#{@registry_url}/#{package.name}-#{version}.#{extension}"
    end

    def install_command(package, version = nil)
      "M-x package-install RET #{package.name} RET"
    end

    def check_status(package)
      pkg = fetch_package_metadata(package.name)
      return nil if pkg.present? && pkg.is_a?(Hash) && pkg[:name].present?

      # Fall back to a direct request if not cached
      url = check_status_url(package)
      response = Faraday.head(url)
      return "removed" if [400, 404, 410].include?(response.status)
    end

    def all_package_names
      get_html("#{@registry_url}").css('table td a:first').map(&:text)
    rescue
      []
    end

    def recently_updated_package_names
      all_package_names
    end

    def fetch_package_metadata_uncached(name)
      page = get_html("#{@registry_url}/#{name}.html", headers: { "Accept" => "text/html" })
      {
        name: name,
        page: page
      }
    rescue
      {}
    end

    def extract_fields(page)
      page.at_css('dl').element_children.slice_before { |node| node.name == 'dt' }.to_h do |term, *values|
        texts = values.map(&:text)
        [term.text, term.text == 'Maintainer' ? texts : texts.join(', ')]
      end
    end

    def map_package_metadata(package)
      return nil if package[:page].blank?
      fields = extract_fields(package[:page])
      {
        name: package[:name],
        description: fields["Description"],
        homepage: fields["Home page"] || fields["Website"],
        repository_url: repo_fallback(fields["Home page"], fields["Website"]),
        page: package[:page]
      }
    rescue
      nil
    end

    def versions_metadata(pkg_metadata, existing_version_numbers = [])
      fields = extract_fields(pkg_metadata[:page])
      filename, date = fields['Latest'].to_s.split(', ', 3)
      name = pkg_metadata[:name]
      if filename.to_s.delete_suffix(' (.sig)') == "#{name}.tar"
        return single_file_versions(name, existing_version_numbers)
      end

      version = filename.to_s[/\A#{Regexp.escape(name)}-(\S+)\.tar(?: \(\.sig\))?\z/, 1]
      return [] unless version

      [{ number: version, published_at: date }]
    end

    def single_file_versions(name, existing)
      number = single_file_index[name]
      # Older imports included the file extension in the version number.
      return [] if number.nil? || existing.include?(number) || existing.include?("#{number}.el")

      response = request("#{@registry_url}/#{name}-#{number}.el")
      return [] unless response.success?
      return [] unless response.body.to_s.b[/^;; (?:Package-)?Version:[ \t]*([\d.]+)\s*$/i, 1] == number

      date = Time.httpdate(response.headers['last-modified'].to_s)
      [{ number: number, published_at: date, metadata: { 'archive_type' => 'single' } }]
    rescue ArgumentError
      []
    end

    def single_file_index
      Rails.cache.fetch(['elpa-single-files', @registry_url], expires_in: 1.hour, skip_nil: true) do
        contents = get_raw_no_exception("#{@registry_url}/archive-contents")
        next unless contents&.start_with?('(1')

        # Read only the archive record header, without evaluating Lisp.
        contents.split(/^[ \t]+\((?=[\w+.-]+\s+\.\s+\[)/).filter_map do |entry|
          match = entry.match(/\A([\w+.-]+)\s+\.\s+\[\((\d+(?: \d+)*)\)[^"]*"(?:[^"\\]|\\.)*"\s+single\s/)
          [match[1], match[2].tr(' ', '.')] if match
        end.to_h
      end || {}
    end

    def maintainers_metadata(name)
      pkg = fetch_package_metadata(name)
      fields = extract_fields(pkg[:page])
      Array(fields['Maintainer']).flat_map { |text| parse_maintainers(text) }
    rescue StandardError
      []
    end

    def parse_maintainers(text)
      # A comma before the address can be part of a display name.
      text.split(',').slice_after { |part| part.include?('@') }.filter_map do |parts|
        contact = parts.last.strip
        contact = parts.join(',').strip if contact.match?(/\A[^<>]+</)
        display, address = contact.match(/\A([^<>]*)<([^<>]+)>\z/)&.captures
        email = address ? address.strip : contact
        next unless email.match?(URI::MailTo::EMAIL_REGEXP)

        {
          uuid: email,
          name: display&.strip.presence || email,
          email: email
        }
      end
    end
  end
end

# frozen_string_literal: true

module Ecosystem
  class Elpa < Base
    def sync_maintainers_inline?
      true
    end

    def self.purl_type
      'melpa'
    end

    def registry_url(package, version = nil)
      "#{@registry_url}/#{package.name}.html"
    end

    def download_url(package, version)
      return nil unless version.present?
      "#{@registry_url}/#{package.name}-#{version}.tar"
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
        [term.text, values.map(&:text).join(', ')]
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
      filename, date = fields['Latest'].split(', ', 3)
      version = filename.delete_prefix("#{pkg_metadata[:name]}-").partition('.tar').first
      [{ number: version, published_at: date }]
    end

    def maintainers_metadata(name)
      pkg = fetch_package_metadata(name)
      fields = extract_fields(pkg[:page])
      fields['Maintainer'].split(',').filter_map do |entry|
        contact = entry.strip
        display, address = contact.match(/\A([^<>]*)<([^<>]+)>\z/)&.captures
        email = address ? address.strip : contact
        next unless email.match?(URI::MailTo::EMAIL_REGEXP)

        {
          uuid: email,
          name: display&.strip.presence || email,
          email: email
        }
      end
    rescue StandardError
      []
    end
  end
end

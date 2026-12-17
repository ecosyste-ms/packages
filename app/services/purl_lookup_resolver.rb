# frozen_string_literal: true

class PurlLookupResolver
  def initialize(purl)
    @purl = purl
  end

  def ecosystem
    case @purl.type
    when "apk"
      @purl.namespace if %w[alpine postmarketos adelie].include?(@purl.namespace)
    when "deb"
      @purl.namespace if %w[debian ubuntu].include?(@purl.namespace)
    else
      Ecosystem::Base.purl_type_to_ecosystem(@purl.type)
    end
  end

  def package_name(namespace: @purl.namespace)
    return @purl.name if %w[apk deb].include?(@purl.type)

    separator = Ecosystem::Base.purl_type_to_namespace_separator(@purl.type)
    return if separator.nil?

    [namespace, @purl.name].compact.join(separator)
  end

  def registry_ids
    registry_id_groups.first
  end

  # Registries to search in order. Without a repository_url the distribution's own registries come first and
  # vendor repositories for the same release (PGDG, nginx.org) second, since scanners never record which apt
  # repository a deb package came from. A repository_url names the registry directly.
  def registry_id_groups
    return [[]] if ecosystem.blank?

    qualifiers = @purl.qualifiers || {}
    repository_url = qualifiers["repository_url"]
    distro = qualifiers["distro"]
    # Every OCI registry shares the oci type, so only repository_url identifies one
    return [[]] if @purl.type == "oci" && repository_url.blank?

    target_url = normalize_url(repository_url)
    registries = Registry.where(ecosystem: ecosystem).order(:id).select do |registry|
      next false if repository_url.present? && !matches_repository_url?(registry, target_url)
      next false if distro.present? && !matches_distro?(registry, distro)

      true
    end
    return [registries.map(&:id)] if repository_url.present?

    distribution, vendor = registries.partition { |registry| !registry.vendor? }
    [distribution.map(&:id), vendor.map(&:id)].reject.with_index { |ids, index| index.positive? && ids.empty? }
  end

  private

  def matches_repository_url?(registry, target_url)
    ecosystem = registry.ecosystem_instance
    return ecosystem.purl_repository_url?(target_url, package_name) if ecosystem.respond_to?(:purl_repository_url?)

    normalize_url(registry.url) == target_url
  end

  def matches_distro?(registry, distro)
    return false if registry.version.blank?

    ecosystem = registry.ecosystem_instance
    return false unless ecosystem.respond_to?(:distro_qualifier)

    qualifier = ecosystem.distro_qualifier
    return false if qualifier.blank?

    distro == qualifier || distro.start_with?("#{qualifier}.")
  rescue NotImplementedError
    false
  end

  def normalize_url(url)
    url.to_s.downcase.sub(%r{/+$}, "")
  end
end

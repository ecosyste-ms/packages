# frozen_string_literal: true

class PurlLookupResolver
  def initialize(purl)
    @purl = purl
  end

  def ecosystem
    case @purl.type
    when "alpm"
      "arch" if @purl.namespace == "arch"
    when "apk"
      @purl.namespace if %w[alpine postmarketos adelie].include?(@purl.namespace)
    when "deb"
      return if @purl.namespace.blank?
      %w[debian ubuntu].include?(@purl.namespace) ? @purl.namespace : 'deb'
    else
      Ecosystem::Base.purl_type_to_ecosystem(@purl.type)
    end
  end

  def package_name(namespace: @purl.namespace)
    namespace ||= "library" if @purl.type == "docker"
    return @purl.name if %w[alpm apk deb rpm].include?(@purl.type)

    separator = Ecosystem::Base.purl_type_to_namespace_separator(@purl.type)
    return if separator.nil?

    [namespace, @purl.name].compact.join(separator)
  end

  def registry_ids
    return [] if ecosystem.blank?

    registries = Registry.where(ecosystem: ecosystem)
    if ecosystem == 'deb'
      registries = registries.where("metadata->>'distro' = ?", @purl.namespace)
    elsif @purl.type == "rpm" && @purl.namespace.present?
      namespace = %w[rhel redhat].include?(@purl.namespace) ? "ubi" : @purl.namespace
      registries = registries.where("metadata->>'distro' = ?", namespace)
    end
    qualifiers = @purl.qualifiers || {}
    repository_url = qualifiers["repository_url"]
    if @purl.type == "docker" && repository_url.blank?
      return registries.where(default: true).or(registries.where(name: "hub.docker.com")).pluck(:id)
    end
    if @purl.type == "brew" && repository_url.blank?
      registries = Registry.for_ecosystem_lookup(ecosystem)
    end
    distro = qualifiers["distro"]
    # Every OCI registry shares the oci type, so only repository_url identifies one
    return [] if @purl.type == "oci" && repository_url.blank?
    return registries.pluck(:id) if repository_url.blank? && distro.blank?

    target_url = normalize_url(repository_url)
    registries.filter_map do |registry|
      next if repository_url.present? && !matches_repository_url?(registry, target_url)
      next if distro.present? && !matches_distro?(registry, distro)

      registry.id
    end
  end

  private

  def matches_repository_url?(registry, target_url)
    ecosystem = registry.ecosystem_instance
    return ecosystem.purl_repository_url?(target_url, package_name) if ecosystem.respond_to?(:purl_repository_url?)

    normalize_url(registry.url) == target_url
  end

  def matches_distro?(registry, distro)
    return %w[arch archlinux].include?(distro.partition('-').first) if @purl.type == "alpm"
    return false if registry.version.blank?

    ecosystem = registry.ecosystem_instance
    return false unless ecosystem.respond_to?(:distro_qualifier)

    if @purl.type == "rpm"
      distro = distro.sub(/\A(?:rhel|redhat)-/, "ubi-").sub(/\Acentos-(?=\d)/, "centos-stream-")
    end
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

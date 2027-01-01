class ForgeUrlParser < UrlParser
  Host = Data.define(:hostname, :port, :path_prefix, :gitlab) do
    def authority
      port ? "#{hostname}:#{port}" : hostname
    end

    def base_url
      path = path_prefix.any? ? "/#{path_prefix.join('/')}" : ''
      "https://#{authority}#{path}"
    end
  end

  DEFAULT_HOSTS = %w[https://codeberg.org https://gitea.com].freeze
  DEFAULT_GITLAB_HOSTS = %w[
    https://gitlab.cern.ch
    https://gitlab.freedesktop.org
    https://gitlab.gnome.org
    https://gitlab.inria.fr
  ].freeze
  GITLAB_SITE_ROUTES = %w[groups explore api users help dashboard snippets -].freeze
  GITLAB_PROJECT_ROUTES = %w[tree blob raw commits commit issues merge_requests wikis tags releases uploads pipelines archive].freeze
  COMMON_SUBDOMAINS = %w[www ssh raw git wiki].freeze
  COMMON_SUBDOMAIN_PATTERN = "(?:(?:#{COMMON_SUBDOMAINS.join('|')})\\.)?".freeze

  def self.hosts
    forges = ENV.fetch('FORGE_HOSTS', '')
    gitlabs = ENV.fetch('GITLAB_HOSTS', '')
    return @hosts if @configuration == [forges, gitlabs]

    gitlab_hosts = (self::DEFAULT_GITLAB_HOSTS + configured_hosts(gitlabs)).filter_map { |url| build_host(url, gitlab: true) }
    other_hosts = (DEFAULT_HOSTS + configured_hosts(forges)).filter_map { |url| build_host(url) }
    @hosts = (gitlab_hosts + other_hosts).uniq(&:base_url)
    @configuration = [forges, gitlabs]
    @hosts
  end

  def self.configured_hosts(hosts)
    hosts.split(',').map(&:strip)
  end

  def self.build_host(url, gitlab: false)
    uri = URI.parse(url)
    return unless uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?

    Host.new(
      hostname: uri.host.downcase,
      port: uri.port == uri.default_port ? nil : uri.port,
      path_prefix: uri.path.split('/').reject(&:blank?),
      gitlab: gitlab
    )
  rescue URI::InvalidURIError
    nil
  end

  def gitlab?
    host_config&.gitlab || false
  end

  private

  def full_domain
    host_config.base_url
  end

  def parseable?
    host_config.present?
  end

  def includes_domain?
    host_config.present?
  end

  def extractable_early?
    false
  end

  def remove_subdomain
    # Preserve configured forge hostnames exactly.
    nil
  end

  def remove_domain
    port = host_config.port ? ":#{host_config.port}" : '(?::443)?'
    url.gsub!(/#{optional_subdomain_pattern(host_config)}#{Regexp.escape(host_config.hostname)}#{port}(?::|\/)?/i, '')
  end

  def remove_extra_segments
    segments = url.dup.split('/').reject(&:blank?)
    path_prefix = host_config.path_prefix
    return self.url = [] unless segments.first(path_prefix.length) == path_prefix

    segments = segments.drop(path_prefix.length)
    return self.url = segments.first(2) unless host_config.gitlab

    return self.url = [] if GITLAB_SITE_ROUTES.include?(segments.first)
    return self.url = GitlabUrlParser.repository_segments(segments) if segments.include?('-')

    # A final segment like "issues" can itself be a project name.
    route = (2...(segments.length - 1)).find { |i| GITLAB_PROJECT_ROUTES.include?(segments[i]) }
    self.url = route ? segments.take(route) : segments
  end

  def format_url
    url.join('/') if url.is_a?(Array) && url.length >= 2
  end

  def host_config
    @host_config ||= self.class.hosts.find do |host|
      url.gsub(/\s/, '').match?(authority_pattern(host))
    end
  end

  def authority_pattern(host)
    host_name = Regexp.escape(host.hostname)

    if host.port
      /(?:\A|\/\/|@|(?:git|ssh|https?|hg|svn|scm):)#{optional_subdomain_pattern(host)}#{host_name}:#{host.port}(?=\/|\z)/i
    else
      /(?:(?:\A|@|(?:git|ssh|https?|hg|svn|scm):)#{optional_subdomain_pattern(host)}#{host_name}(?=[:\/]|\z)|\/\/#{optional_subdomain_pattern(host)}#{host_name}(?::443)?(?=\/|\z))/i
    end
  end

  def optional_subdomain_pattern(host)
    return '' if COMMON_SUBDOMAINS.include?(host.hostname.split('.').first)

    COMMON_SUBDOMAIN_PATTERN
  end
end

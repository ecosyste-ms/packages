class GitlabUrlParser < UrlParser
  def self.repository_segments(segments)
    suffix = segments.each_index.find { |i| i >= 2 && segments[i] == '-' }
    suffix ||= segments.each_index.find { |i| i >= 2 && segments[i] == 'tags' }
    suffix ? segments.take(suffix) : segments
  end

  private

  def full_domain
    'https://gitlab.com'
  end

  def tlds
    %w(com)
  end

  def domain
    'gitlab'
  end

  def remove_domain
    url.sub!(/gitlab\.com(:|\/)?/i, '')
  end

  def remove_extra_segments
    self.url = self.class.repository_segments(url.split('/').reject(&:blank?))
  end

  def format_url
    return nil unless url.is_a?(Array) && url.length >= 2

    url.join('/')
  end
end

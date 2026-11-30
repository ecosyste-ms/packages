require 'json'
require 'net/http'

class DistroReleaseIssue
  ISSUE_MARKER = '<!-- check-distro-releases -->'

  def github(method, path, data = nil)
    uri = URI("https://api.github.com/repos/#{ENV.fetch('GITHUB_REPOSITORY')}/issues#{path}")
    headers = { 'Authorization' => "Bearer #{ENV.fetch('GH_TOKEN')}", 'Content-Type' => 'application/json' }
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20) do |http|
      http.send_request(method, uri.request_uri, data&.to_json, headers)
    end
    response.value
    JSON.parse(response.body)
  end

  def open_issue
    page = 1
    loop do
      issues = github('GET', "?state=open&creator=github-actions%5Bbot%5D&per_page=100&page=#{page}")
      issue = issues.find { |entry| !entry.key?('pull_request') && entry['body'].to_s.include?(ISSUE_MARKER) }
      return issue if issue
      return if issues.size < 100

      page += 1
    end
  end

  def update(missing)
    return if missing.empty?

    items = missing.flat_map do |ecosystem, versions|
      url = DistroReleaseChecker.feed_url(ecosystem)
      versions.map { |version| "- [ ] #{ecosystem} `#{version}` ([release feed](#{url}))" }
    end
    issue = open_issue
    if issue
      body = issue.fetch('body')
      recorded = body.lines(chomp: true).map { |line| line.sub(/\A- \[[xX]\] /, '- [ ] ') }
      additions = items - recorded
      if additions.any?
        body = [body.rstrip, additions.join("\n")].join("\n\n")
        issue = github('PATCH', "/#{issue.fetch('number')}", body: body)
      end
    else
      intro = "Check the package indexes for these releases and add them to `config/distro_releases.yml`."
      body = [ISSUE_MARKER, intro, items.join("\n")].join("\n\n")
      issue = github('POST', '', title: 'Add missing distro releases to the registry seeds', body: body)
    end
    issue.fetch('html_url')
  end
end

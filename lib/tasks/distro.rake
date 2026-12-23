namespace :distro do
  desc 'Refresh distribution support dates and read-only registry status'
  task sync_lifecycles: :environment do
    with_rake_lock('distro:sync_lifecycles', renew: true) do
      errors = DistroLifecycleSync.new.call
      errors.each { |ecosystem, message| warn "Could not sync #{ecosystem} lifecycle: #{message}" }
      exit 2 if errors.any?
    end
  end

  desc 'Report missing distro releases as a Markdown checklist'
  task check_releases: :environment do
    result = DistroReleaseChecker.new.call
    result.errors.each { |ecosystem, message| warn "Could not check #{ecosystem}: #{message}" }
    if result.missing.any?
      puts 'Check the package indexes for these releases and add them to `config/distro_releases.yml`.', ''
      result.missing.each do |ecosystem, versions|
        versions.each { |version| puts "- [ ] #{ecosystem} `#{version}` ([release feed](#{DistroReleaseChecker.feed_url(ecosystem)}))" }
      end
    end

    exit 2 if result.errors.any?
    exit 1 if result.missing.any?
    puts 'All tracked distro releases are seeded.'
  end
end

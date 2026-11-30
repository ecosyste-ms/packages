namespace :distro do
  desc 'Check for missing distro releases. Pass [issue] to update the GitHub checklist.'
  task :check_releases, [:mode] => :environment do |_, args|
    mode = args[:mode]
    abort 'Expected distro:check_releases or distro:check_releases[issue]' unless mode.nil? || mode == 'issue'

    result = DistroReleaseChecker.new.call
    result.errors.each { |ecosystem, message| warn "Could not check #{ecosystem}: #{message}" }
    result.missing.each do |ecosystem, versions|
      puts "#{ecosystem} missing from seeds: #{versions.join(', ')} (#{DistroReleaseChecker.feed_url(ecosystem)})"
    end
    if mode == 'issue' && result.missing.any?
      puts DistroReleaseIssue.new.update(result.missing)
    end

    exit 2 if result.errors.any?
    exit 1 if result.missing.any?
    puts 'All tracked distro releases are seeded.'
  end
end

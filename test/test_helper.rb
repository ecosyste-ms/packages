ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"

require 'webmock/minitest'
require 'mocha/minitest'

require 'sidekiq_unique_jobs/testing'
Sidekiq.testing!(:fake)

class ActiveSupport::TestCase
  # Requests made in another test's teardown are recorded after WebMock's own reset.
  setup { WebMock.reset_executed_requests! }

  Shoulda::Matchers.configure do |config|
    config.integrate do |with|
      with.test_framework :minitest
      with.library :rails
    end
  end
end

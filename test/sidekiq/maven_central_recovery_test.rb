require "test_helper"
require "sidekiq/api"
require "sidekiq/job_retry"

class MavenCentralRecoveryTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "repo1.maven.org", ecosystem: "maven", url: "https://repo1.maven.org/maven2")
    @base = "#{@registry.url}/org/example/demo"
    @name = "org.example:demo"
  end

  test "Sidekiq reports a Maven failure to AppSignal only after the last retry" do
    stub_request(:get, "#{@base}/maven-metadata.xml").to_return(status: 503)
    # Sidekiq's default handlers array is shared across Config instances.
    config = Sidekiq::Config.new(death_handlers: [])
    Sidekiq.stubs(:configure_server).yields(config)
    load Rails.root.join("config/initializers/packagist_error_reporting.rb")
    retryer = Sidekiq::JobRetry.new(config)
    worker = SyncPackageWorker.new
    job = { "class" => worker.class.name, "args" => [@registry.id, @name], "jid" => SecureRandom.hex(12),
            "retry" => 1, "queue" => "critical" }
    Appsignal.expects(:send_error).never
    assert_raises(Sidekiq::JobRetry::Handled) do
      retryer.local(worker, job.to_json, "critical") { worker.perform(*job["args"]) }
    end
    pending = Sidekiq::RetrySet.new.find_job(job["jid"])
    assert_equal "Ecosystem::Maven::RetryableError", pending["error_class"]
    Appsignal.unstub(:send_error)
    transaction = mock
    transaction.expects(:set_action).with("SyncPackageWorker#perform")
    transaction.expects(:set_namespace).with("background")
    transaction.expects(:add_tags).with(job_id: job["jid"], retry_count: 1)
    transaction.expects(:add_function_parameters)
    Appsignal.expects(:send_error).once.with do |error|
      error.is_a?(PackagistErrorReporting::RetriesExhausted) && error.message.include?("503")
    end.yields(transaction)
    assert_raises(Sidekiq::JobRetry::Handled) do
      retryer.local(worker, pending.item.to_json, "critical") { worker.perform(*job["args"]) }
    end
    assert Sidekiq::DeadSet.new.find_job(job["jid"])
  ensure
    Sidekiq::RetrySet.new.find_job(job["jid"])&.delete if job
    Sidekiq::DeadSet.new.find_job(job["jid"])&.delete if job
  end
end

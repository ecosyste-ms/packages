require "test_helper"
require "sidekiq/api"
require "sidekiq/job_retry"

class MavenCentralRecoveryTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "repo1.maven.org", ecosystem: "maven", url: "https://repo1.maven.org/maven2")
    @base = "#{@registry.url}/org/example/demo"
    @name = "org.example:demo"
  end

  test "retrying after a version commit recovers dependencies without another release" do
    stub_two_releases
    stub_request(:get, "#{@base}/1.0/demo-1.0.pom").to_return(body: pom("1.0"))
    stub_request(:get, "#{@base}/2.0/demo-2.0.pom").to_return(body: "<project><version>2.0</version></project>")

    # Interrupt the first sync after the version upsert, before any dependency work.
    @registry.ecosystem_instance.expects(:sync_central_dependencies).raises(ActiveRecord::ConnectionNotEstablished)
    assert_raises(ActiveRecord::ConnectionNotEstablished) { @registry.sync_package(@name) }
    package = @registry.packages.find_by!(name: @name)
    first, second = package.versions.order(:number).to_a
    assert_nil package.last_synced_at
    assert first.metadata["maven_dependency_retry"]
    assert second.metadata["maven_dependency_retry"]
    assert_empty first.dependencies

    SyncPackageWorker.new.perform(@registry.id, @name)
    assert_equal ["org.example:required"], first.dependencies.reload.pluck(:package_name)
    assert_empty second.dependencies.reload
    [first, second].each do |version|
      expected = version.metadata.except("maven_dependency_retry")
      assert_equal expected, version.reload.metadata
    end
    assert_not_nil package.reload.last_synced_at
  end

  test "a version metadata refresh preserves pending work without marking completed versions" do
    package = @registry.packages.create!(name: @name, ecosystem: "maven")
    pending = package.versions.create!(number: "1.0", registry: @registry, metadata: { "maven_dependency_retry" => true })
    complete = package.versions.create!(number: "2.0", registry: @registry)
    adapter = package.registry.ecosystem_instance
    adapter.stubs(:package_metadata).returns({ name: @name, versions: %w[1.0 2.0] })
    adapter.stubs(:versions_metadata).returns(%w[1.0 2.0].map { |n| { number: n, metadata: { packaging: "jar" } } })

    package.update_versions
    assert_equal({ "packaging" => "jar", "maven_dependency_retry" => true }, pending.reload.metadata)
    assert_equal({ "packaging" => "jar" }, complete.reload.metadata)
  end

  test "a failed historical POM retries without a new version and leaves successful dependencies alone" do
    package = @registry.packages.create!(name: @name, ecosystem: "maven", namespace: "org.example")
    old = package.versions.create!(number: "1.0", registry: @registry, metadata: { "keep" => true })
    stub_two_releases
    historical = stub_request(:get, "#{@base}/1.0/demo-1.0.pom").to_return(
      { status: 503 }, { status: 200, body: pom("1.0") })
    stub_request(:get, "#{@base}/2.0/demo-2.0.pom").to_return(body: pom("2.0"))

    assert_raises(Ecosystem::Maven::RetryableError) { SyncPackageWorker.new.perform(@registry.id, @name) }
    latest = package.versions.find_by!(number: "2.0")
    assert_equal ["org.example:required"], latest.dependencies.pluck(:package_name)
    assert_empty old.dependencies.reload
    assert_nil package.reload.last_synced_at

    SyncPackageWorker.new.perform(@registry.id, @name)
    assert_equal ["org.example:required"], old.dependencies.reload.pluck(:package_name)
    assert_equal({ "keep" => true }, old.reload.metadata)
    assert_not_nil package.reload.last_synced_at
    SyncPackageWorker.new.perform(@registry.id, @name, true)
    assert_equal 1, latest.dependencies.reload.count
    assert_equal 1, old.dependencies.reload.count
    assert_requested historical, times: 2
  end

  test "retrying a dependency-free version clears its marker and skips unrelated versions" do
    package = @registry.packages.create!(name: @name, ecosystem: "maven")
    old = package.versions.create!(number: "1.0", registry: @registry)
    package.versions.create!(number: "2.0", registry: @registry)
    adapter = @registry.ecosystem_instance
    adapter.expects(:dependencies_metadata).with(@name, "1.0", {}).twice
      .raises(Ecosystem::Maven::RetryableError).then.returns([])
    adapter.expects(:dependencies_metadata).with(@name, "2.0", {}).once.returns([])

    assert_raises(Ecosystem::Maven::RetryableError) do
      adapter.sync_central_dependencies(package, {}, new_versions: true)
    end
    assert old.reload.metadata["maven_dependency_retry"]
    2.times { adapter.sync_central_dependencies(package, {}, new_versions: false) }
    assert_empty old.reload.metadata
    assert_empty old.dependencies
  end

  test "dependency writes recheck for rows filled concurrently while the POM was loading" do
    package = @registry.packages.create!(name: @name, ecosystem: "maven")
    version = package.versions.create!(number: "1.0", registry: @registry)
    dep = { package_name: "org.example:required", requirements: "1.0", ecosystem: "maven" }
    @registry.ecosystem_instance.expects(:dependencies_metadata).with do |*_args|
      version.dependencies.create!(dep)
      true
    end.returns([dep])
    @registry.ecosystem_instance.sync_central_dependencies(package, {}, new_versions: true)
    assert_equal 1, version.dependencies.reload.count
  end

  test "other registries keep their existing dependency failure handling" do
    [["maven", "https://example.org/maven"], ["cargo", "https://crates.io"]].each do |ecosystem, url|
      registry = Registry.create!(name: url, url: url, ecosystem: ecosystem)
      adapter = registry.ecosystem_instance
      adapter.stubs(:package_metadata).returns({ name: "example", versions: ["1.0"] })
      adapter.stubs(:versions_metadata).returns([{ number: "1.0" }])
      adapter.expects(:dependencies_metadata).once.raises(StandardError)
      Package.any_instance.stubs(:check_status)
      Package.any_instance.stubs(:sync_maintainers_async)
      Package.any_instance.stubs(:update_repo_metadata_async)
      2.times { assert registry.sync_package("example", force: true) }
      assert_empty registry.versions.first.metadata
    end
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

  private

  def stub_two_releases
    stub_request(:get, "#{@base}/maven-metadata.xml").to_return(body:
      "<metadata><versioning><versions><version>1.0</version><version>2.0</version></versions></versioning></metadata>")
    stub_request(:head, "#{@base}/maven-metadata.xml").to_return(status: 200)
    stub_request(:get, /\.jar\.sha1$/).to_return(status: 404)
    stub_request(:get, "#{@registry.url}/org/example/").to_return(body: "<html></html>")
  end

  def pom(version)
    <<~XML
      <project>
        <modelVersion>4.0.0</modelVersion>
        <groupId>org.example</groupId><artifactId>demo</artifactId><version>#{version}</version>
        <dependencies><dependency>
          <groupId>org.example</groupId><artifactId>required</artifactId><version>1.0</version>
        </dependency></dependencies>
      </project>
    XML
  end
end

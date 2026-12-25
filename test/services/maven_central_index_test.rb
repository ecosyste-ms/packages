require "test_helper"

class MavenCentralIndexTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "repo1.maven.org", ecosystem: "maven",
      url: "https://maven-central.storage-download.googleapis.com/maven2")
    SyncPackageWorker.clear
  end

  teardown { SyncPackageWorker.clear }

  test "the scheduled scan discovers ordinary Central artifacts only once and only in this registry" do
    @registry.packages.create!(name: "org.example:known", ecosystem: "maven")
    other = Registry.create!(name: "other", ecosystem: "maven", url: "https://example.org/releases")
    other.packages.create!(name: "org.example:ordinary", ecosystem: "maven")
    nexus([add("ordinary"), add("known", "2"), add("ordinary", "2"),
      add("gone").merge(type: "remove"), checkpoint(1)])

    assert_equal 1, @registry.sync_missing_packages_async
    assert_equal [[@registry.id, "org.example:ordinary"]], SyncPackageWorker.jobs.pluck("args")
    assert_equal cursor(1), saved_cursor
  end

  test "a worker retry imports a package after a 503 without another index entry" do
    name = "net.jcip:jcip-annotations"
    base = "#{@registry.url}/net/jcip/jcip-annotations"
    metadata = "#{base}/maven-metadata.xml"
    stub_request(:get, metadata).to_return(
      { status: 503, body: "Service unavailable" },
      { status: 200, body: "<metadata><versioning><versions><version>1.0</version></versions></versioning></metadata>" }
    )
    listing = stub_request(:get, "#{base}/index.html").to_return(status: 404)
    stub_request(:get, "#{base}/1.0/jcip-annotations-1.0.pom").to_return(
      body: file_fixture("maven/jcip-annotations-1.0.pom"),
      headers: { "x-goog-meta-last-modified" => "Thu, 14 Aug 2008 02:49:00 GMT" }
    )
    stub_request(:get, "#{base}/1.0/jcip-annotations-1.0.jar.sha1").to_return(status: 404)
    stub_request(:head, metadata).to_return(status: 200)
    stub_request(:get, "#{@registry.url}/net/jcip/index.html").to_return(body: "<html></html>")

    nexus([add("jcip-annotations").merge(group_id: "net.jcip"), checkpoint(1)])
    assert_equal 1, @registry.sync_missing_packages_async
    job = SyncPackageWorker.jobs.shift
    assert_equal cursor(1), saved_cursor
    error = assert_raises(Ecosystem::Maven::RetryableError) { SyncPackageWorker.new.perform(*job.fetch("args")) }
    assert_includes YAML.load_file(Rails.root.join("config/appsignal.yml")).dig("production", "ignore_errors"), error.class.name
    assert_empty @registry.packages.reload
    assert_not_requested listing
    assert_equal 5, job.fetch("retry")

    nexus([], from: cursor(1), mode: "current")
    assert_equal 0, @registry.sync_missing_packages_async
    assert_empty SyncPackageWorker.jobs
    SyncPackageWorker.new.perform(*job.fetch("args"))
    assert_equal ["1.0"], @registry.packages.find_by!(name: name).versions.pluck(:number)
    assert_equal cursor(1), saved_cursor
    assert_requested :get, metadata, times: 2
  end

  test "opted-in non-Central registries still scan their archetype catalog" do
    @registry.update!(url: "https://example.org/releases", metadata: { "archetype_catalog" => true })
    stub_request(:get, "#{@registry.url}/archetype-catalog.xml").to_return(body: file_fixture("maven/archetype-catalog.xml"))
    Open3.expects(:popen2).never
    @registry.sync_missing_packages_async
    assert_equal [[@registry.id, "am.ik.archetype:elm-spring-boot-blank-archetype"]], SyncPackageWorker.jobs.pluck("args")
    assert_nil saved_cursor
  end

  test "batches beyond the default cap respect the rate limit without dropping names" do
    @registry.update!(rate_limit: 1)
    count = Registry::MISSING_PACKAGE_NAMES_LIMIT + 1
    nexus(Array.new(count) { |i| add("item-#{i}") } + [add("item-0"), checkpoint(1)])
    freeze_time do
      assert_equal count, @registry.sync_missing_packages_async
      jobs = SyncPackageWorker.jobs
      assert_equal count, jobs.map { |job| job["args"] }.uniq.size
      assert_equal Time.current.to_f + count, jobs.last.fetch("at")
    end
    assert_equal cursor(1), saved_cursor
  end

  test "incremental chunks resume with the complete cursor, deduplicate names and preserve unrelated metadata" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(1) })
    index = MavenCentralIndex.new(@registry)
    Registry.find(@registry.id).update!(metadata: @registry.metadata.merge("other" => true))
    nexus([add("first"), checkpoint(2), add("first", "2"), add("second"), checkpoint(3)], from: cursor(1))

    assert_equal 2, index.sync
    assert_equal %w[org.example:first org.example:second], SyncPackageWorker.jobs.map { |job| job["args"].last }
    assert_equal cursor(3), saved_cursor
    assert @registry.metadata["other"]
    nexus([], from: cursor(3), mode: "current")
    assert_equal 0, @registry.sync_missing_packages_async
  end

  test "a truncated second chunk keeps the verified checkpoint and retries only the uncommitted chunk" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(1) })
    nexus([add("first"), checkpoint(2), add("partial")], from: cursor(1), success: false)
    assert_raises(RuntimeError) { MavenCentralIndex.new(@registry).sync }
    assert_equal cursor(2), saved_cursor
    assert_equal [[@registry.id, "org.example:first"]], SyncPackageWorker.jobs.pluck("args")

    nexus([add("partial"), checkpoint(3)], from: cursor(2))
    assert_equal 1, @registry.sync_missing_packages_async
    assert_equal cursor(3), saved_cursor
  end

  test "the scheduled scan reports a failed subprocess once and resumes from the saved cursor" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(1) })
    nexus([], from: cursor(1), mode: "current", success: false)
    Appsignal.expects(:send_error).once.with do |error|
      error.is_a?(RuntimeError) && error.message.include?("nexus sync failed")
    end
    assert_equal 0, @registry.sync_missing_packages_async
    assert_equal cursor(1), saved_cursor

    nexus([add("next"), checkpoint(2)], from: cursor(1))
    assert_equal 1, @registry.sync_missing_packages_async
    assert_equal cursor(2), saved_cursor
  end

  test "a failure in a later batch cannot commit a partial chunk" do
    events = Array.new(MavenCentralIndex::BATCH_SIZE + 1) { |i| add("item-#{i}") }
    nexus(events + [checkpoint(1)])
    SyncPackageWorker.expects(:perform_bulk).twice.returns(Array.new(MavenCentralIndex::BATCH_SIZE, "jid")).then.raises(Redis::CannotConnectError)
    assert_raises(Redis::CannotConnectError) { MavenCentralIndex.new(@registry).sync }
    assert_nil saved_cursor
  end

  test "an incomplete bulk enqueue or Redis failure leaves the previous cursor in place" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(1) })
    SidekiqUniqueJobs::Lock.expects(:new).returns(stub(locked_jids: []))
    [nil, ["jid"], ["jid", nil]].each do |response|
      nexus([add("one"), add("two"), checkpoint(2)], from: cursor(1))
      SyncPackageWorker.expects(:perform_bulk).returns(response)
      assert_raises(RuntimeError) { MavenCentralIndex.new(@registry).sync }
      assert_equal cursor(1), saved_cursor
    end
    nexus([add("one"), checkpoint(2)], from: cursor(1))
    SyncPackageWorker.expects(:perform_bulk).raises(Redis::CannotConnectError)
    assert_equal 0, @registry.sync_missing_packages_async
    assert_equal cursor(1), saved_cursor
  end

  test "an orphaned lock after a failed push cannot confirm delivery on replay" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(1) })
    events = [add("first"), checkpoint(2)]
    nexus(events, from: cursor(1))
    SyncPackageWorker.expects(:perform_bulk).raises(Redis::CannotConnectError)
    assert_equal 0, @registry.sync_missing_packages_async

    nexus(events, from: cursor(1))
    SyncPackageWorker.expects(:perform_bulk).returns([nil])
    SidekiqUniqueJobs::Lock.expects(:new).returns(stub(locked_jids: ["orphan"]))
    other = Sidekiq::JobRecord.new("class" => "SyncPackageWorker", "jid" => "orphan",
      "args" => [@registry.id + 1, "org.example:first"])
    stub_live_jobs(scheduled: [job("wrong-jid", "first"), job("orphan", "other"), other])
    assert_raises(RuntimeError) { MavenCentralIndex.new(@registry).sync }
    assert_equal cursor(1), saved_cursor

    nexus(events, from: cursor(1))
    SyncPackageWorker.expects(:perform_bulk).returns(["new-job"])
    assert_equal 1, @registry.sync_missing_packages_async
    assert_equal cursor(2), saved_cursor
  end

  test "a chunk checks live duplicates once across batches, including active jobs and retries" do
    names = Array.new(MavenCentralIndex::BATCH_SIZE + 1) { |i| add("item-#{i}") }
    nexus(names + [checkpoint(1)])
    ids = Array.new(MavenCentralIndex::BATCH_SIZE, "jid")
    ids[0, 3] = [nil, nil, nil]
    SyncPackageWorker.expects(:perform_bulk).twice.returns(ids).then.returns([nil])
    SidekiqUniqueJobs::Lock.expects(:new).times(4).returns(*%w[s r q w].map { |jid| stub(locked_jids: [jid]) })
    stub_live_jobs(scheduled: [job("s", "item-0")], retrying: [job("r", "item-1")],
      queued: [job("q", "item-2")], working: [job("w", "item-#{MavenCentralIndex::BATCH_SIZE}")])

    assert_equal names.length - 4, @registry.sync_missing_packages_async
    assert_equal cursor(1), saved_cursor
  end

  test "a normal enqueue does not scan Sidekiq" do
    Sidekiq::ScheduledSet.expects(:new).never
    Sidekiq::RetrySet.expects(:new).never
    Sidekiq::Queue.expects(:new).never
    Sidekiq::WorkSet.expects(:new).never
    nexus([add("first"), checkpoint(1)])
    assert_equal 1, @registry.sync_missing_packages_async
    assert_equal cursor(1), saved_cursor
  end

  test "a stale mirror cannot roll back the cursor even if nexus falls back to a full index" do
    @registry.update!(metadata: { "sync_missing_packages_cursor" => cursor(3) })
    nexus([add("old"), checkpoint(2)], from: cursor(3), mode: "full")
    assert_equal 0, @registry.sync_missing_packages_async
    assert_equal cursor(3), saved_cursor
    assert_empty SyncPackageWorker.jobs
  end

  test "does not enqueue unverified names or commit malformed data" do
    [[add("new")], [add("new"), checkpoint(1).merge(cursor: {})], [{ type: "unknown" }, checkpoint(1)]].each do |events|
      nexus(events)
      assert_equal 0, @registry.sync_missing_packages_async
      assert_nil saved_cursor
      assert_empty SyncPackageWorker.jobs
    end
  end

  test "a stale process cannot overwrite a newer checkpoint" do
    index = MavenCentralIndex.new(@registry)
    Registry.find(@registry.id).update!(metadata: { "sync_missing_packages_cursor" => cursor(3) })
    nexus([checkpoint(1)])
    assert_raises(RuntimeError) { index.sync }
    assert_equal cursor(3), saved_cursor
  end

  private

  def job(jid, name)
    Sidekiq::JobRecord.new("class" => "SyncPackageWorker", "jid" => jid, "args" => [@registry.id, "org.example:#{name}"])
  end

  def stub_live_jobs(scheduled: [], retrying: [], queued: [], working: [])
    Sidekiq::ScheduledSet.expects(:new).once.returns(scheduled)
    Sidekiq::RetrySet.expects(:new).once.returns(retrying)
    Sidekiq::Queue.expects(:new).with("critical").once.returns(queued)
    Sidekiq::WorkSet.expects(:new).once.returns(working.map { |entry| ["process", "thread", stub(job: entry)] })
  end

  def add(name, version = "1")
    { type: "add", group_id: "org.example", artifact_id: name, version: version }
  end

  def cursor(n)
    { "index_id" => "central", "chain_id" => "chain", "timestamp" => "2026-01-0#{n}T00:00:00Z", "last_incremental" => n }
  end

  def checkpoint(n)
    { type: "checkpoint", cursor: cursor(n) }
  end

  def saved_cursor
    @registry.reload.metadata["sync_missing_packages_cursor"]
  end

  def nexus(events, from: nil, mode: from ? "incremental" : "full", success: true)
    header = { type: "sync", mode: mode, index_id: "central" }
    stream = StringIO.new([header, *events].map { |record| JSON.generate(record) }.join("\n") + "\n")
    process = stub(value: stub(success?: success))
    Open3.expects(:popen2).with do |*args|
      if from
        args[0..2] == %w[nexus sync --cursor] && JSON.parse(File.read(args.fetch(3))) == from && args[4] == @registry.url
      else
        args == ["nexus", "sync", @registry.url]
      end
    end.yields(StringIO.new, stream, process)
  end
end

require "test_helper"
require_relative "../../lib/dependents/backfill"

class DependentsBackfillTest < ActiveSupport::TestCase
  setup do
    @source = ActiveRecord::Base.connection.raw_connection
    @destination = Faraday.new(url: "http://clickhouse.test")
    @directory = Dir.mktmpdir
    @checkpoint = File.join(@directory, "progress.json")
    @loader = Dependents::Backfill.new(@source, @destination, slot: "test", checkpoint: @checkpoint, batch_size: 2)
  end

  teardown do
    FileUtils.remove_entry(@directory)
  end

  test "no checkpoint or inserts without an active replication slot" do
    error = assert_raises(RuntimeError) { @loader.run }
    assert_equal "replication slot unavailable", error.message
    refute File.exist?(@checkpoint)
  end

  def record_batches(fail_at: nil)
    @loader.stubs(:verify).returns("test mirror")
    columns = Dependents::Backfill::TABLES.to_h do |table|
      [table, ActiveRecord::Base.connection.columns(table).map(&:name)]
    end

    batches = []
    stub_request(:post, %r{http://clickhouse.test/}).to_return do |request|
      if request.body.include?("system.columns")
        table = request.body.match(/table = '(\w+)'/)[1]
        next { body: { data: columns.fetch(table).map { |name| { name: name } } }.to_json }
      end
      table = request.uri.query_values.fetch("query").split.fetch(2)
      names = columns.fetch(table) + %w[_peerdb_version _peerdb_is_deleted]
      batches << Zlib.gunzip(request.body).lines.map do |line|
        names.zip(JSON.parse(line)).to_h.values_at("id", "package_name", "package_id", "_peerdb_version", "_peerdb_is_deleted")
      end
      { status: batches.size == fail_at ? 503 : 200 }
    end
    batches
  end

  test "splits an oversized COPY and resumes after the last acknowledged ID" do
    @source.exec("INSERT INTO dependencies (id, package_name) SELECT id, repeat('a', 600) FROM generate_series(1,3) id")
    batches = record_batches
    stub_const(Dependents::Backfill, :MAX_BATCH_BYTES, 1000) do
      capture_io do
        @loader.run(max_batches: 1)
        assert_equal 1, JSON.parse(File.read(@checkpoint)).dig("tables", "dependencies", "after")
        @loader.run
      end
    end
    assert_equal [[1], [2], [3]], batches.map { |batch| batch.map(&:first) }
  end

  test "one oversized row stops without skipping its ID" do
    @source.exec("INSERT INTO dependencies (id, package_name) VALUES (1, repeat('a', 1100))")
    batches = record_batches
    stub_const(Dependents::Backfill, :MAX_BATCH_BYTES, 1000) do
      error = assert_raises(RuntimeError) { @loader.run }
      assert_match "dependencies id 1", error.message
    end
    assert_empty batches
    assert_equal 0, JSON.parse(File.read(@checkpoint)).dig("tables", "dependencies", "after")
  end

  test "package size limit does not shrink dependency batches" do
    @loader = Dependents::Backfill.new(@source, @destination, slot: "test", checkpoint: @checkpoint)
    @source.exec("INSERT INTO packages (id, name, created_at, updated_at) VALUES (1, 'pkg', now(), now()), (1001, 'other', now(), now())")
    @source.exec("INSERT INTO dependencies (id) VALUES (1), (1001)")
    batches = record_batches
    capture_io do
      @loader.run(through: "packages")
      @loader.run(through: "packages")
      assert_equal [[1], [1001]], batches.map { |batch| batch.map(&:first) }
      @loader.run
    end
    assert_equal [[1], [1001], [1, 1001]], batches.map { |batch| batch.map(&:first) }
  end

  test "failed inserts retry the same range and keep the original upper bound" do
    @source.exec("INSERT INTO dependencies (id, package_name) VALUES (1, 'pkg'), (4, 'second')")
    batches = record_batches(fail_at: 2)

    capture_io do
      @loader.run(max_batches: 1)
      @source.exec("INSERT INTO dependencies (id, package_name) VALUES (5, 'late')")
      assert_raises(RuntimeError) { @loader.run }
      assert_equal 2, JSON.parse(File.read(@checkpoint)).dig("tables", "dependencies", "after")
      @loader.run
      @loader.run
    end
    assert_equal [[[1, "pkg", nil, 0, 0]], [[4, "second", nil, 0, 0]], [[4, "second", nil, 0, 0]]], batches
  end

  test "independent workers keep the original bounds and a sequential restart resumes each table" do
    @source.exec("INSERT INTO versions (id, created_at, updated_at) VALUES (1, now(), now()), (3, now(), now())")
    @source.exec("INSERT INTO dependencies (id) VALUES (2), (4)")
    batches = record_batches
    @loader.run(through: "packages")
    original = File.read(@checkpoint)
    @source.exec("INSERT INTO dependencies (id) VALUES (5)")

    capture_io do
      File.open("#{@checkpoint}.lock", "w") do |lock|
        lock.flock(File::LOCK_EX)
        @loader.run(only: "versions", max_batches: 1)
        @loader.run(only: "dependencies", max_batches: 1)
        @loader.run(only: "versions")
      end
      assert_equal original, File.read(@checkpoint)
      assert_equal [[1], [2], [3]], batches.map { |batch| batch.map(&:first) }
      @loader.run
      @loader.run(only: "dependencies")
    end
    assert_equal [[1], [2], [3], [4]], batches.map { |batch| batch.map(&:first) }
  end

  test "a table lock excludes duplicate and sequential workers" do
    batches = record_batches
    @loader.run(through: "packages")
    File.open("#{@checkpoint}.versions.json.lock", "w") do |lock|
      lock.flock(File::LOCK_EX)
      assert_raises(RuntimeError) { @loader.run(only: "versions") }
      assert_raises(RuntimeError) { @loader.run }
      @loader.run(only: "dependencies")
    end
    assert_empty batches
  end

  test "a standalone worker cannot create a new baseline or select an unknown table" do
    record_batches
    assert_raises(Errno::ENOENT) { @loader.run(only: "dependencies") }
    assert_raises(ArgumentError) { @loader.run(only: "other") }
    refute File.exist?(@checkpoint)
  end
end

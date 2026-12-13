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

  test "failed inserts retry the same range and keep the original upper bound" do
    @loader.stubs(:verify).returns("test mirror")
    @source.exec("INSERT INTO dependencies (id, package_name) VALUES (1, 'pkg'), (4, 'second')")
    columns = Dependents::Backfill::TABLES.to_h do |table|
      [table, ActiveRecord::Base.connection.columns(table).map(&:name)]
    end

    batches = []
    stub_request(:post, %r{http://clickhouse.test/}).to_return do |request|
      if request.body.include?("system.columns")
        table = request.body.match(/table = '(\w+)'/)[1]
        next { body: { data: columns.fetch(table).map { |name| { name: name } } }.to_json }
      end
      names = columns.fetch("dependencies") + %w[_peerdb_version _peerdb_is_deleted]
      batches << Zlib.gunzip(request.body).lines.map do |line|
        names.zip(JSON.parse(line)).to_h.values_at("id", "package_name", "package_id", "_peerdb_version", "_peerdb_is_deleted")
      end
      { status: batches.size == 2 ? 503 : 200 }
    end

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
end

require "test_helper"

class RegistryRankingLeaseTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    name = "ranking-#{SecureRandom.hex(6)}.example"
    @registry = Registry.create!(name: name, ecosystem: "cargo", url: "https://#{name}")
    @package = @registry.packages.create!(name: name, ecosystem: "cargo", status: "active")
    @registry.update_column(:packages_count, 1)
    @publisher = RegistryRankingPublisher.new(@registry)
    @publisher.stubs(:sleep)
    @lease = "registry_ranking_leases WHERE registry_id = #{@registry.id}"
  end

  teardown do
    @package.destroy!
    @registry.destroy!
  end

  test "a concurrent shared advisory lock allows renewal and the lease row stays locked during writes" do
    revision = Package.where(id: @package.id).pick(Arel.sql("xmin::text"))
    id = @package.id
    @publisher.define_singleton_method(:calculate) do |_, output|
      output.write([id, revision, '{"average":1}', 1, 0, 0].join("\t") + "\n")
    end
    @publisher.stubs(:check_replication!)
    checked = false
    probe = lambda do |*, event|
      next unless event[:name] == "Registry rankings"
      other = Package.connection_pool.checkout
      begin
        assert_raises(ActiveRecord::LockWaitTimeout) { other.execute("SELECT * FROM #{@lease} FOR UPDATE NOWAIT") }
        checked = true
      ensure
        Package.connection_pool.checkin(other)
      end
    end
    contender = Package.connection_pool.checkout
    contender.transaction do
      contender.execute("SELECT pg_advisory_xact_lock_shared(hashtext('registry_rankings'), #{@registry.id})")
      ActiveSupport::Notifications.subscribed(probe, "sql.active_record") do
        assert_equal 1, @publisher.run(apply: true)[:written]
      end
    end
    assert checked
  ensure
    Package.connection_pool.checkin(contender) if contender
  end

  test "a successor on another session can take an expired lease and abort a stale export" do
    @publisher.define_singleton_method(:export) do |file|
      @connection.execute("UPDATE registry_ranking_leases SET expires_at = clock_timestamp() WHERE registry_id = #{@registry.id}")
      Thread.new do
        successor = RegistryRankingPublisher.new(@registry)
        successor.define_singleton_method(:prepare) { |_, _| }
        Package.connection_pool.with_connection { successor.run(apply: true) }
      end.value
      @renew_at = 0
      super(file)
    end
    assert_equal "ranking import lock lost", assert_raises(RuntimeError) { @publisher.run(apply: true) }.message
    assert_nil Package.connection.select_value("SELECT token FROM #{@lease}")
  end

  test "COPY renews on another connection and returns it to the pool" do
    @publisher.define_singleton_method(:export) do |file|
      @connection.execute("UPDATE registry_ranking_leases SET expires_at = clock_timestamp() + interval '10 seconds' WHERE registry_id = #{@registry.id}")
      @renew_at = 0
      super(file)
    end
    @publisher.expects(:calculate).with do |*|
      assert Package.connection.select_value("SELECT expires_at > clock_timestamp() + interval '14 minutes' FROM #{@lease}")
      true
    end.raises("stop after export")
    Package.connection_pool.with_connection do
      busy = Package.connection_pool.stat[:busy]
      assert_equal "stop after export", assert_raises(RuntimeError) { @publisher.run(apply: true) }.message
      assert_equal busy, Package.connection_pool.stat[:busy]
    end
  end
end

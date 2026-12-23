require "test_helper"

class AlireTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(default: true, name: "alire.ada.dev", url: "https://alire.ada.dev", ecosystem: "alire")
    @ecosystem = @registry.ecosystem_instance
    @dir = Pathname(Dir.mktmpdir)
    Ecosystem::Alire.any_instance.stubs(:index_dir).returns(@dir.join("cache"))
    FileUtils.cp_r(file_fixture("alire/index"), @dir)
    system("git", "init", "-q", @dir.to_s, exception: true)
    commit_index
  end

  teardown do
    FileUtils.remove_entry(@dir) if @dir
  end

  def commit_index
    system("git", "-C", @dir.to_s, "add", "index", exception: true)
    system("git", "-C", @dir.to_s, "-c", "user.name=Test", "-c", "user.email=test@example.org",
           "commit", "-qm", "Update index", exception: true)
  end

  test "imports releases without treating conditional dependencies as unconditional" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      assert_equal ["ada_caser", "curl"], @ecosystem.all_package_names
      package = @registry.sync_package("ada_caser")
      assert_equal "https://github.com/simonjwright/ada_caser", package.repository_url
      version = package.versions.sole
      assert_equal "0.1.0", version.number
      assert_nil version.registry_published_at
      assert_equal "Apache-2.0", version.licenses
      assert_equal "ca30fd1328e91e9c07bbfa85265174c9ca9936ed", version.metadata.dig("origin", "commit")
      assert_equal "^1.2.0", version.metadata.dig("depends-on", 0, "case(os)", "macos", "exsytrawo")
      assert_equal %w[gnatcoll langkit_support libadalang vss], version.dependencies.pluck(:package_name).sort
    end
  end

  test "external definitions do not become releases" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("curl")
      assert_empty package.versions
      assert_equal "system", package.metadata.dig("external", 0, "kind")
    end
  end

  test "workers with a cached index pick up corrections to an existing release" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      @registry.sync_recently_updated_packages_async
      worker = Registry.find(@registry.id)
      worker.ecosystem_instance.stubs(:index_dir).returns(@dir.join("worker"))
      version = worker.sync_package("ada_caser").versions.sole
      path = @dir.join("index/ad/ada_caser/ada_caser-0.1.0.toml")
      path.write(path.read.sub('gnatcoll = "^25.0.0"', 'gnatcoll = "^26.0.0"'))
      commit_index

      @registry.sync_recently_updated_packages_async
      worker = Registry.find(@registry.id)
      worker.ecosystem_instance.stubs(:index_dir).returns(@dir.join("worker"))
      worker.sync_package("ada_caser", force: true)
      assert_equal "^26.0.0", version.dependencies.find_by!(package_name: "gnatcoll").requirements
    end
  end

  test "an unchanged index retries only jobs blocked by another sync" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      blocked = [@registry.id, "ada_caser", true]
      SyncPackageWorker.expects(:perform_bulk).with([blocked, [@registry.id, "curl", true]]).returns([nil, "accepted"])
      @registry.sync_recently_updated_packages_async

      SyncPackageWorker.expects(:perform_bulk).with([blocked]).twice.returns([nil], ["accepted"])
      3.times { @registry.reload.sync_recently_updated_packages_async }
    end
  end

  test "a rate below one sync per period still schedules every changed crate" do
    @registry.update!(rate_limit: 0.0005)
    SyncPackageWorker.clear
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      freeze_time do
        @registry.sync_recently_updated_packages_async
        jobs = SyncPackageWorker.jobs
        assert_equal [[@registry.id, "ada_caser", true], [@registry.id, "curl", true]], jobs.map { |job| job["args"] }
        assert_equal [0, 2000], jobs.map { |job| ((job["at"] || Time.now.to_f) - Time.now.to_f).round }
      end
    end
  end

  test "a stalled index fetch gives up" do
    server = TCPServer.new("127.0.0.1", 0)
    silent = Thread.new do
      client = server.accept
      sleep 10
      client.close
    end
    stub_const(Ecosystem::Alire, :INDEX_URL, "http://127.0.0.1:#{server.addr[1]}/") do
      stub_const(Ecosystem::Alire, :FETCH_STALL_SECONDS, 1) do
        error = assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
        assert_match "Operation too slow", error.message
      end
    end
  ensure
    silent&.kill
    server&.close
  end

  test "a deleted crate is included in the changes and marked removed" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      @registry.sync_recently_updated_packages_async
      FileUtils.rm_rf(@dir.join("index/ad/ada_caser"))
      commit_index

      assert_equal ["ada_caser"], @ecosystem.recently_updated_package_names
      @registry.sync_package("ada_caser", force: true)
      assert_equal "removed", package.reload.status
      assert_equal "removed", package.versions.sole.status
    end
  end

  test "a status check cannot remove a crate restored after it released the index lock" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      FileUtils.rm_rf(@dir.join("index/ad/ada_caser"))
      commit_index
      @registry.sync_recently_updated_packages_async

      stale = Registry.find(@registry.id)
      assert_nil stale.ecosystem_instance.fetch_package_metadata("ada_caser")
      restore = lambda do
        FileUtils.cp_r(file_fixture("alire/index"), @dir)
        commit_index
        @registry.sync_recently_updated_packages_async
        Registry.find(@registry.id).sync_package("ada_caser", force: true)
      end
      stale.define_singleton_method(:with_lock) do |*args, &block|
        callback, restore = restore, nil
        callback&.call
        super(*args, &block)
      end
      assert_raises(Registry::ConcurrentPackageSync) { stale.packages.find(package.id).check_status }

      assert_nil restore
      assert_nil package.reload.status
      assert_nil package.versions.sole.status
    end
  end

  test "a package sync cannot overwrite release data synced after it read the index" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      @registry.sync_recently_updated_packages_async
      stale = Registry.find(@registry.id)
      assert stale.ecosystem_instance.package_metadata("ada_caser")

      path = @dir.join("index/ad/ada_caser/ada_caser-0.1.0.toml")
      path.write(path.read.sub('gnatcoll = "^25.0.0"', 'gnatcoll = "^26.0.0"'))
      commit_index
      @registry.sync_recently_updated_packages_async
      Registry.find(@registry.id).sync_package("ada_caser", force: true)

      assert_raises(Registry::ConcurrentPackageSync) { stale.sync_package("ada_caser", force: true) }
      assert_equal "^26.0.0", package.versions.sole.dependencies.find_by!(package_name: "gnatcoll").requirements
    end
  end

  test "a poll cannot enqueue changes read before another poll advanced the index" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      @registry.sync_recently_updated_packages_async
      FileUtils.rm_rf(@dir.join("index/cu/curl"))
      commit_index
      stale = Registry.find(@registry.id).ecosystem_instance
      changed = stale.recently_updated_package_names
      @registry.sync_recently_updated_packages_async
      SyncPackageWorker.clear

      stale.stubs(:recently_updated_package_names).returns(changed)
      assert_raises(Registry::ConcurrentPackageSync) { stale.sync_recently_updated_packages_async }
      assert_empty SyncPackageWorker.jobs
    end
  end

  test "an explicitly empty maintainers list clears maintainers but a failed fetch keeps them" do
    path = @dir.join("index/ad/ada_caser/ada_caser-0.1.0.toml")
    path.write(path.read.sub("licenses =", "maintainers-logins = [\"ada-maintainer\"]\nlicenses ="))
    commit_index
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      assert_equal ["ada-maintainer"], package.maintainers.pluck(:login)

      path.write(path.read.sub('["ada-maintainer"]', "[]"))
      commit_index
      @registry.sync_recently_updated_packages_async
      FileUtils.rm_rf(@dir.join("cache"))
      stub_const(Ecosystem::Alire, :INDEX_URL, @dir.join("missing").to_s) do
        assert_raises(RuntimeError) { Registry.find(@registry.id).sync_package("ada_caser", force: true) }
      end
      assert_equal ["ada-maintainer"], package.maintainers.reload.pluck(:login)

      Registry.find(@registry.id).sync_package("ada_caser", force: true)
      assert_empty package.maintainers.reload
      assert_equal 0, package.reload.maintainers_count
    end
  end

  test "a status check writes the removal even when its row was loaded before a restore" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      package.update_columns(status: "removed")
      stale = Package.find(package.id)
      package.update_columns(status: "active")
      FileUtils.rm_rf(@dir.join("index/ad/ada_caser"))
      commit_index
      @registry.sync_recently_updated_packages_async
      stale.check_status
      assert_equal "removed", package.reload.status
    end
  end

  test "a release without maintainers-logins keeps the crate's maintainers" do
    stub_const(Ecosystem::Alire, :INDEX_URL, @dir.to_s) do
      package = @registry.sync_package("ada_caser")
      package.maintainerships.create!(maintainer: @registry.maintainers.create!(uuid: "ada-maintainer", login: "ada-maintainer"))
      Registry.find(@registry.id).sync_package("ada_caser", force: true)
      assert_equal ["ada-maintainer"], package.maintainers.reload.pluck(:login)
    end
  end
end

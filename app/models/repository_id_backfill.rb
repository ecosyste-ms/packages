class RepositoryIdBackfill
  def initialize(checkpoint)
    @checkpoint = checkpoint
  end

  def run(batch_size: 250, delay: 0.1, max_batches: nil)
    raise ArgumentError, "invalid batch limit" unless batch_size.positive? && (!max_batches || max_batches.positive?)
    raise ArgumentError, "invalid delay" unless delay.finite? && delay >= 0

    File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
      raise "backfill already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

      state = if File.exist?(@checkpoint)
        JSON.parse(File.read(@checkpoint))
      else
        { "after" => 0, "upper" => Package.maximum(:id).to_i }
      end
      upper = state.fetch("upper")
      batches = 0
      while state.fetch("after") < upper
        high = [state["after"] + batch_size, upper].min
        low = state["after"]
        count = self.class.with_lock_retries("packages #{low + 1}..#{high}") { link(low, high) }
        state["after"] = high
        File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
        File.rename("#{@checkpoint}.tmp", @checkpoint)
        puts "Through package #{high}/#{upper}, linked #{count} packages"
        batches += 1
        break if batches == max_batches
        sleep delay if delay.positive? && high < upper
      end
    end
  end

  def self.with_lock_retries(description)
    delays = [1, 2, 4, 8, 16]
    begin
      yield
    rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => error
      delay = delays.shift
      raise unless delay

      warn "#{error.class} on #{description}, retrying in #{delay}s"
      sleep delay
      retry
    end
  end

  def self.link_upstreams(batch)
    Package.transaction do
      Package.connection.execute("SET LOCAL lock_timeout = '1s'")
      batch.select(:id, :metadata).order(:name).lock("FOR NO KEY UPDATE").count do |package|
        id = package.upstream_id_from_metadata
        id && package.update_columns(clickhouse_upstream_repository_id: id)
      end
    end
  end

  def link(low, high)
    Package.transaction do
      Package.connection.execute("SET LOCAL lock_timeout = '1s'")
      # Lock in ID order so a concurrent metadata refresh cannot leave a stale link.
      rows = Package.where(id: (low + 1)..high, repository_id: nil).order(:id).lock("FOR NO KEY UPDATE")
        .pluck(:id, Arel.sql("repo_metadata -> 'id'"))
      links = rows.select { |_, repo_id| Repository.valid_id?(repo_id) }.to_h
      next 0 if links.empty?

      Package.connection.update(Package.sanitize_sql_array([<<~SQL, links.to_json]))
        UPDATE packages SET repository_id = link.value::bigint
        FROM jsonb_each_text(?::jsonb) link
        WHERE packages.id = link.key::bigint AND packages.repository_id IS NULL
      SQL
    end
  end
end

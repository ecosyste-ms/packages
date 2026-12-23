module DependentCountWrites
  include ReplicationCheck

  WRITE_SIZE = 400
  ROWS_PER_SECOND = 150

  def write_batches(changes, generation, report)
    changes.each_slice(WRITE_SIZE) do |batch|
      delays = [1, 2]
      begin
        raise "serving table changed" unless serving_uuid == generation
        check_replication!
        yield if block_given?
        written = Package.transaction(requires_new: true) do
          Package.connection.execute("SET LOCAL lock_timeout = '1s'")
          Package.connection.execute("SET LOCAL statement_timeout = '15s'")
          publish(batch)
        end
      rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
        delay = delays.shift
        raise unless delay

        sleep(delay)
        retry
      end
      report[:written] += written
      report[:conflicts] += batch.size - written
      sleep(batch.size.fdiv(ROWS_PER_SECOND))
    end
  end
end

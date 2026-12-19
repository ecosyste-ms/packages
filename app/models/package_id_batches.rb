class PackageIdBatches
  def initialize(checkpoint)
    @checkpoint = checkpoint
  end

  def run(batch_size: 250, delay: 0.1, max_batches: nil)
    raise ArgumentError, "invalid batch limit" unless batch_size.positive? && (!max_batches || max_batches.positive?)
    raise ArgumentError, "invalid delay" unless delay.finite? && delay >= 0

    File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
      raise "batch job already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

      state = if File.exist?(@checkpoint)
        JSON.parse(File.read(@checkpoint))
      else
        { "job" => self.class.name, "after" => 0, "upper" => Package.maximum(:id).to_i }
      end
      raise "wrong checkpoint" unless state.fetch("job", "RepositoryIdBackfill") == self.class.name

      upper = state.fetch("upper")
      batches = 0
      while state.fetch("after") < upper
        high = [state["after"] + batch_size, upper].min
        count = process_with_retries(state["after"], high)
        state["after"] = high
        File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
        File.rename("#{@checkpoint}.tmp", @checkpoint)
        puts "Through package #{high}/#{upper}, updated #{count} packages"
        batches += 1
        break if batches == max_batches
        sleep delay if delay.positive? && high < upper
      end
    end
  end

  def process_with_retries(low, high)
    delays = [1, 2, 4, 8, 16]
    begin
      process_range(low, high)
    rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => error
      delay = delays.shift
      raise unless delay

      warn "#{error.class} on packages #{low + 1}..#{high}, retrying in #{delay}s"
      sleep delay
      retry
    end
  end
end

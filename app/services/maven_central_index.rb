# frozen_string_literal: true

require "open3"
require "tmpdir"

class MavenCentralIndex
  CURSOR_KEY = "sync_missing_packages_cursor"
  BATCH_SIZE = 1_000

  def initialize(registry)
    @registry = registry
  end

  def sync
    @url = @registry.url
    @cursor = @registry.metadata.to_h[CURSOR_KEY]
    @last_row = 0
    @enqueued = 0
    @next_at = nil
    Dir.mktmpdir("maven-index") do |dir|
      # Keep only unique coordinates on disk. A full index is one large chunk.
      SQLite3::Database.new(File.join(dir, "names.sqlite3")) do |db|
        db.execute("CREATE TABLE names (name TEXT NOT NULL UNIQUE)")
        db.transaction do
          db.prepare("INSERT OR IGNORE INTO names (name) VALUES (?)") do |insert|
            run_nexus(dir) { |stream| read_index(stream, db, insert) }
          end
        end
      end
    end
    @enqueued
  end

  private

  def run_nexus(dir)
    command = ["nexus", "sync"]
    if @cursor
      path = File.join(dir, "cursor.json")
      File.write(path, JSON.generate(@cursor))
      command.push("--cursor", path)
    end
    Open3.popen2(*command, @url) do |stdin, stdout, process|
      stdin.close
      yield stdout
      raise "nexus sync failed: #{process.value}" unless process.value.success?
    end
  end

  def read_index(stream, db, insert)
    header = JSON.parse(stream.readline)
    unless header["type"] == "sync" && %w[full incremental current].include?(header["mode"])
      raise "Invalid nexus sync header"
    end

    previous = nil
    pending = header["mode"] != "current"
    stream.each_line do |line|
      event = JSON.parse(line)
      case event.fetch("type")
      when "add"
        group = event.fetch("group_id")
        artifact = event.fetch("artifact_id")
        raise "Invalid Maven coordinate" if group.blank? || artifact.blank?

        name = "#{group}:#{artifact}"
        insert.execute!(name) unless name == previous
        previous = name
        pending = true
      when "remove"
        # A removed version or classifier does not imply a removed package.
        pending = true
      when "checkpoint"
        checkpoint = event.fetch("cursor")
        validate_checkpoint(checkpoint, header)
        enqueue_missing(db)
        save_cursor(checkpoint)
        pending = false
      else
        raise "Unknown nexus event"
      end
    end
    raise "Incomplete Maven index chunk" if pending
  end

  def validate_checkpoint(checkpoint, header)
    timestamp = Time.iso8601(checkpoint.fetch("timestamp"))
    unless checkpoint.fetch("index_id").present? && checkpoint["index_id"] == header.fetch("index_id")
      raise "Invalid Maven index checkpoint"
    end
    return unless @cursor

    same_chain = checkpoint["chain_id"] == @cursor["chain_id"]
    older_chunk = same_chain && checkpoint["last_incremental"].to_i < @cursor["last_incremental"].to_i
    raise "Maven index checkpoint moved backwards" if older_chunk || timestamp < Time.iso8601(@cursor.fetch("timestamp"))
  end

  def enqueue_missing(db)
    # No deletions or updates: rowids above the previous checkpoint are new names.
    db.query("SELECT name FROM names WHERE rowid > ? ORDER BY rowid", [@last_row]) do |rows|
      rows.each_slice(BATCH_SIZE) do |batch|
        names = batch.map(&:first)
        existing = @registry.packages.where(name: names).pluck(:name)
        missing = names - existing
        enqueue(missing) if missing.any?
      end
    end
    @last_row = db.last_insert_row_id
  end

  def enqueue(names)
    jobs = names.map { |name| [@registry.id, name] }
    options = { "retry" => 5 }
    if (rate = @registry.rate_limit)
      @next_at = [@next_at.to_f, Time.current.to_f].max
      options[:at] = jobs.map { @next_at += 1.0 / rate }
    end
    ids = SyncPackageWorker.perform_bulk(jobs, **options)
    raise "Incomplete Maven index enqueue" unless ids.is_a?(Array) && ids.size == jobs.size

    # A replay can collide with jobs from a partially enqueued chunk. Only
    # accept a missing job ID when the unique lock confirms the duplicate.
    ids.each_with_index do |jid, index|
      raise "Unconfirmed Maven index job" unless jid || locked_job?(jobs[index])
    end
    @enqueued += ids.compact.size
  end

  def locked_job?(args)
    queue = SyncPackageWorker.get_sidekiq_options.fetch("queue").to_s
    job = SidekiqUniqueJobs::Job.add_digest("class" => SyncPackageWorker.name, "queue" => queue, "args" => args)
    SidekiqUniqueJobs::Lock.new(job.fetch("lock_digest")).locked_jids.any?
  end

  def save_cursor(checkpoint)
    # Do not hold a registry lock while downloading or queueing the index.
    @registry.with_lock do
      metadata = @registry.metadata.to_h
      raise "Maven index cursor changed during sync" unless @registry.url == @url && metadata[CURSOR_KEY] == @cursor

      @registry.update!(metadata: metadata.merge(CURSOR_KEY => checkpoint))
    end
    @cursor = checkpoint
  end
end

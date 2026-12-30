class Registry::ImportCoverage
  DISTRIBUTIONS = %w[adelie alpine arch deb debian fdroid flathub freebsd gentoo guix homebrew ips nixpkgs
                     openbsd pkgsrc postmarketos rpm spack ubuntu vcpkg].freeze

  def self.for(registry)
    ecosystem = registry.ecosystem.to_s.downcase
    return unless DISTRIBUTIONS.include?(ecosystem)
    return if ecosystem == 'arch' && registry.metadata&.dig('kind') != 'official'

    new(registry)
  end

  def initialize(registry)
    @registry = registry
    @rpm = registry.ecosystem_instance.is_a?(Ecosystem::Rpm)
    @interrupted = 0
    @matched = 0
    @inactive = 0
  end

  def existing_names(batch)
    columns = @rpm ? [:name, :status, :last_synced_at] : [:name, :status]
    rows = @registry.packages.where(name: batch).pluck(*columns, :id)
    @matched += rows.length
    @inactive += rows.count { |_, status| status != 'active' }
    # Relisted Debian and Ubuntu packages count as present but still need a sync.
    rows.reject! { |_, status| status == 'removed' } if @registry.ecosystem_instance.is_a?(Ecosystem::Deb)
    # An RPM import can save the package before it writes any versions.
    if @rpm
      interrupted, rows = rows.partition { |_, status, synced_at| status == 'active' && synced_at.nil? }
      @interrupted += interrupted.size
    end
    if block_given?
      active = rows.select { |row| row[1] == 'active' }
      yield active.to_h { |row| [row.last, row.first] }
    end
    rows.map(&:first).to_set
  end

  def finish(published, scanned)
    counts = { index_date: @registry.ecosystem_instance.index_date, published: published, scanned: scanned,
               matched: @matched, inactive: @inactive, missing: scanned - @matched }
    counts[:interrupted] = @interrupted if @rpm
    complete = scanned == published && !@registry.ecosystem_instance.incomplete_index
    record(complete ? 'complete' : 'partial', counts)
  end

  def record(state, counts = {})
    snapshot = counts.merge(state: state, checked_at: Time.current.utc.iso8601)
    # Concurrent imports can change the total between batches.
    snapshot[:unlisted] = @registry.packages.count - @matched if state == 'complete'
    @registry.with_lock do
      previous = @registry.metadata.to_h['import_coverage']
      if state != 'complete' && previous
        last = previous['state'] == 'complete' ? previous : previous['last_complete']
        snapshot[:last_complete] = last if last
      end
      @registry.update_columns(metadata: @registry.metadata.to_h.merge('import_coverage' => snapshot), updated_at: Time.current)
    end
  rescue => e
    Rails.logger.error("Error recording import coverage for registry #{@registry.id}: #{e.message}")
  end
end

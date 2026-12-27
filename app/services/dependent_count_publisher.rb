class DependentCountPublisher
  BATCH_SIZE = 5_000

  def run(first, last, apply: nil)
    raise ArgumentError, "invalid package range" unless first.positive? && first <= last

    generation = serving_uuid
    raise "unexpected serving UUID" if apply && apply != generation

    groups = Hash.new { |hash, key| hash[key] = Hash.new(0) }
    report = { mode: apply ? "apply" : "dry_run", serving_uuid: generation, groups: groups, written: 0, conflicts: 0 }
    Package.uncached do
      first.step(last, BATCH_SIZE) do |low|
        high = [low + BATCH_SIZE - 1, last].min
        changes = compare(low, high, groups)
        raise "serving table changed" unless serving_uuid == generation

        if apply && changes.any?
          written = publish(changes)
          report[:written] += written
          report[:conflicts] += changes.size - written
        end
        yield through: high, written: report[:written] if block_given? && high < last
      end
    end
    report
  end

  def serving_uuid
    rows = ClickhouseDependents.query("SELECT uuid FROM system.tables WHERE database = currentDatabase() AND name = 'serving'")
    rows.fetch(0).fetch("uuid").presence || raise("missing serving UUID")
  end

  def compare(low, high, groups)
    packages = Package.left_joins(:registry).where(id: low..high)
                      .pluck(:id, :registry_id, :dependent_packages_count, "registries.ecosystem")
    return [] if packages.empty?

    rows = ClickhouseDependents.query(<<~SQL, low: low, high: high)
      SELECT target AS id, registry_id, historical FROM serving
      WHERE section = 'counts' AND target BETWEEN {low:UInt64} AND {high:UInt64}
    SQL
    differences(packages, rows, groups)
  end

  def differences(packages, rows, groups)
    counts = rows.to_h do |row|
      count = Integer(row.fetch("historical"))
      raise "invalid dependent count" unless count.between?(0, 2_147_483_647)
      [Integer(row.fetch("id")), [row.fetch("registry_id")&.to_i, count]]
    end
    raise "duplicate package counts" unless counts.size == rows.size

    packages.filter_map do |id, registry_id, old, ecosystem|
      group = ecosystem.blank? ? "unknown" : "eligible"
      stats = groups[group]
      stats[:packages] += 1
      unless counts.key?(id)
        stats[:missing] += 1
        next
      end

      counted_registry, value = counts.fetch(id)
      unless counted_registry && counted_registry == registry_id
        stats[:registry_mismatch] += 1
        next
      end

      if old == value
        stats[:unchanged] += 1
        next
      end

      stats[value < old.to_i ? :decreases : :increases] += 1
      stats[:from_zero] += 1 if old.to_i.zero? && value.positive?
      stats[:resets] += 1 if old.to_i.positive? && value.zero?
      stats[:reached_500] += 1 if old.to_i < 500 && value >= 500
      [id, registry_id, old, value] if group == "eligible"
    end
  end

  def publish(changes)
    values = changes.map do |row|
      "(" + row.map { |value| value.nil? ? "NULL::integer" : Integer(value).to_s }.join(",") + ")"
    end
    Package.connection_pool.with_connection do |connection|
      connection.update(<<~SQL)
        UPDATE packages AS p SET dependent_packages_count = c.new_count
        FROM (VALUES #{values.join(",")}) AS c(id, registry_id, old_count, new_count)
        WHERE p.id = c.id AND p.registry_id = c.registry_id
          AND p.dependent_packages_count IS NOT DISTINCT FROM c.old_count
      SQL
    end
  end
end

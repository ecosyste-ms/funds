require 'tempfile'

class Fund::TransactionImport
  class Error < StandardError; end
  class Incomplete < Error; end

  def initialize(fund)
    @fund = fund
  end

  def run
    Fund.connection_pool.with_connection do |db|
      key = db.quote("funds.ledger.#{@fund.id}")
      lock = "hashtextextended(#{key}, 0)"
      acquired = db.exec_query("SELECT pg_try_advisory_lock(#{lock})").rows.first.first
      raise Error, "Ledger import already running for #{@fund.slug}" unless acquired
      attempts = 0
      begin
        attempts += 1
        import
      rescue Incomplete
        retry if attempts < 2
        raise
      ensure
        db.execute("SELECT pg_advisory_unlock(#{lock})")
      end
    end
  end

  def import
    Tempfile.create(anonymous: true) do |file|
      pages = 0
      versions = read_pages do |nodes|
        pages += 1
        rows = nodes.map { |node| @fund.transaction_attributes(node) }
        file.puts(JSON.generate(rows))
      end
      if pages > 1 && versions != read_pages(verify_only: true)
        raise Incomplete, "OC transaction list changed during import for #{@fund.slug}"
      end

      @fund.with_lock do
        @fund.transactions.in_batches do |batch|
          missing = batch.pluck(:uuid).reject { |uuid| versions.key?(uuid) }
          unless missing.empty?
            raise Error, "Reconcile #{@fund.slug}: local transaction missing from OC (#{missing.first(5).inspect})"
          end
        end
        file.rewind
        file.each_line { |line| write_page(JSON.parse(line)) }
        raise ActiveRecord::RecordInvalid.new(@fund) unless @fund.update_stats
      end
    end
  end

  def read_pages(verify_only: false)
    versions = {}
    expected = nil
    loop do
      offset = versions.size
      page = @fund.fetch_transactions_from_graphql(offset: offset, verify_only: verify_only).fetch('data').fetch('transactions')
      expected ||= page.fetch('totalCount')
      nodes = page.fetch('nodes')
      unless expected.is_a?(Integer) && expected >= 0 && nodes.is_a?(Array) &&
          page.fetch('offset') == offset && page.fetch('totalCount') == expected &&
          offset + nodes.size <= expected && (expected.zero? || nodes.any?)
        raise Incomplete, "Incomplete OC transaction import for #{@fund.slug} at offset #{offset} (expected #{expected} transactions)"
      end
      nodes.each do |node|
        uuid = node.fetch('uuid')
        if uuid.blank? || versions.key?(uuid)
          raise Incomplete, "Missing or repeated transaction UUID for #{@fund.slug} at offset #{offset}"
        end
        versions[uuid] = node.fetch('updatedAt')
      end
      yield nodes if block_given?
      return versions if versions.size == expected
    end
  rescue KeyError, TypeError, NoMethodError => error
    raise Error, "Invalid OC transaction data for #{@fund.slug} at offset #{versions.size} (#{error.class})"
  end

  def write_page(rows)
    return if rows.empty?

    inserted = Transaction.insert_all(rows, unique_by: :uuid, returning: %w[uuid]).rows.flatten.to_set
    existing = rows.reject { |row| inserted.include?(row.fetch('uuid')) }
    return if existing.empty?

    ids = existing.pluck('uuid')
    owned = @fund.transactions.where(uuid: ids).lock.pluck(:uuid)
    conflicts = ids - owned
    unless conflicts.empty?
      raise Error, "Reconcile #{@fund.slug}: transaction belongs to another fund (#{conflicts.first(5).join(', ')})"
    end
    Transaction.upsert_all(existing, unique_by: :uuid, returning: false)
  end
end

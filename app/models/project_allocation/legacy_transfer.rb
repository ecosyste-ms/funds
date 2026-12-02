class ProjectAllocation::LegacyTransfer
  # Direct payouts started recording their OC order IDs on this date.
  AUDIT_START = Time.utc(2025, 12, 5)

  def self.find(payment, debits)
    paid_at = payment.paid_at
    return unless paid_at && paid_at < AUDIT_START && payment.is_osc_collective?

    day = paid_at.utc.beginning_of_day...paid_at.utc.tomorrow.beginning_of_day
    recipient = payment.collective_slug.to_s.downcase
    return if recipient.blank?

    payments = ProjectAllocation.joins(:funding_source)
      .where(fund_id: payment.fund_id, amount_cents: payment.amount_cents, paid_at: day,
        funding_sources: { platform: 'opencollective.com' })
      .where("LOWER(split_part(trim(funding_sources.url), '/', 4)) = ?", recipient)
      .order(:paid_at, :id).pluck(:id, :paid_at)
    return if ProjectAllocationEvent.for_type('payout_osc_collective').where(project_allocation_id: payments.map(&:first)).exists?

    transfers = debits.where(created_at: day).where('lower(account) = ?', recipient).order(:created_at, :id).to_a
    return unless payments.size == transfers.size
    order_ids = transfers.map { |tx| tx.order&.dig('id') }
    return if order_ids.any?(&:blank?) || order_ids.uniq.size != transfers.size

    # Each OC debit must precede its local completion, before the next debit.
    previous = nil
    result = nil
    payments.zip(transfers).each do |(id, completed), tx|
      return if tx.created_at > completed || (previous && tx.created_at <= previous)
      result = tx if id == payment.id
      previous = completed
    end
    result
  end
end

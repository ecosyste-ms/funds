class AllocationMailer < ApplicationMailer
  def github_sponsors_csv(recipient, export = nil)
    date = export&.payout_date || Date.current
    attachments["github_sponsors-#{date.iso8601}.json"] = export.manifest.to_json if export
    @url = "https://funds.ecosyste.ms/admin/allocations/github_sponsors/#{date.iso8601}.csv"
    mail(to: recipient, subject: 'Ecosyste.ms Funds GitHub Sponsors Bulk CSV Export')
  end
end
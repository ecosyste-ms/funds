class Fund < ApplicationRecord
  include EcosystemsApiClient
  validates :name, presence: true
  validates :slug, presence: true, uniqueness: true

  has_many :allocations
  has_many :project_allocations, through: :allocations
  has_many :projects, through: :project_allocations
  has_many :transactions

  scope :project_legacy_id, ->(id) { where("opencollective_project->>'legacyId' = ?", id) }

  scope :with_project, -> { where.not(opencollective_project_id: nil) }

  scope :featured, -> { where(featured: true) }
  scope :not_featured, -> { where(featured: false) }
  scope :short_names, -> { where("LENGTH(name) < ?", 20) }
  scope :with_donations, -> { where(id: Transaction.where(transaction_type: 'CREDIT').select(:fund_id)) }

  def self.search(query)
    where("name ILIKE :query OR description ILIKE :query", query: "%#{sanitize_sql_like(query.to_s)}%")
      .left_joins(:allocations)
      .group("funds.id")
      .order(Arel.sql("CASE WHEN LOWER(name) = LOWER(?) THEN 0 ELSE 1 END, COUNT(allocations.id) DESC", query.to_s))
  end

  def self.sync_least_recently_synced    
    Fund.featured.where(last_synced_at: nil).or(Fund.where("last_synced_at < ?", 1.day.ago)).order('last_synced_at asc nulls first').limit(10).each do |fund|
      fund.sync_async
    end
  end

  before_update :set_possible_projects_count

  def set_possible_projects_count
    self.possible_projects_count = possible_projects.count
  end

  def to_param
    slug
  end

  def to_s
    name
  end

  def default_minimum_for_allocation_cents
    1000_00
  end

  def minimum_for_allocation_cents
    super || default_minimum_for_allocation_cents
  end

  def self.import_suggested_topics
    url = "https://awesome.ecosyste.ms/api/v1/topics/suggestions"
    resp = ecosystems_api_request(url, per_page: 1000)
    return unless resp.status == 200

    data = JSON.parse(resp.body)
    data.each do |topic|
      fund = Fund.find_or_create_by(name: topic['name'], slug: topic['slug'])
      fund.primary_topic = topic['slug']
      fund.secondary_topics = topic['aliases']
      fund.description = topic['short_description']
      fund.wikipedia_url = topic['wikipedia_url']
      fund.github_url = topic['github_url']
      fund.topic_logo_url = topic['logo_url']
      fund.save!
    end
  end

  def self.import_from_topic(topic)
    topic_url = "https://awesome.ecosyste.ms/api/v1/topics/#{topic}"
    resp = ecosystems_api_request(topic_url)
    return unless resp.status == 200
      
    topic = JSON.parse(resp.body)

    fund = Fund.find_or_create_by(name: topic['name'], slug: topic['slug'])
    
    fund.primary_topic = topic['slug']
    fund.secondary_topics = topic['aliases']
    fund.description = topic['short_description']
    fund.wikipedia_url = topic['wikipedia_url']
    fund.github_url = topic['github_url']
    fund.topic_logo_url = topic['logo_url']

    fund.save!
    return fund
  end

  def sync
    sync_opencollective_project
    if registry_name.present?
      import_projects_from_critical_packages
    else
      import_projects
    end
  end

  def sync_async
    SyncFundWorker.perform_async(id)
  end

  def logo_url
    if topic_logo_url.present?
      topic_logo_url
    elsif github_owner_url.present?
      github_owner_url + '.png'
    else
      "https://explore-feed.github.com/topics/#{slug}/#{slug}.png"
    end
  end

  def github_owner_url
    return nil if github_url.blank?
    github_url.split('/')[0..3].join('/')
  end

  def all_keywords
    [primary_topic, *secondary_topics].compact
  end

  def import_projects
    all_keywords.each do |keyword|
      import_projects_from_packages(keyword)
    end
    all_keywords.each do |topic|
      import_projects_from_repos(topic)
    end
  end

  def import_projects_from_repos(topic)
    url = "https://repos.ecosyste.ms/api/v1/topics/#{ERB::Util.url_encode(topic)}"
    response = ecosystems_api_request(url, per_page: 100, sort: 'stargazers_count', fork: false, archived: false)
    return unless response.status == 200

    JSON.parse(response.body).fetch('repositories').each do |repo|
      next if repo['html_url'].blank?

      project = Project.select(:id).find_or_create_by!(url: repo['html_url']) do |record|
        record.keywords = repo['topics']
      end
      project.sync_async if project.previously_new_record?
    end
  end

  def import_projects_from_packages(keyword)
    page = 1
    loop do
      break if page > 10
      puts "Fetching page #{page} of projects for #{name}"
      resp = ecosystems_api_request("https://packages.ecosyste.ms/api/v1/keywords/#{keyword}", per_page: 100, page: page)
      break unless resp.status == 200
  
      data = JSON.parse(resp.body)
      packages = data['packages']
      break if packages.empty?
  
      packages = packages.reject { |p| p['status'].present? || p['repository_url'].blank? }
      packages.each do |package|
        project = Project.find_or_create_by(url: package['repository_url'])
        project.repository = Project.stored_repository(package['repo_metadata']) if project.repository.blank?
        project.add_package(package)
        if package['registry']
          registry_name = package['registry']['name'] 
          project.registry_names += [registry_name] unless project.registry_names.include?(registry_name)
        end
        all_keywords = []
        all_keywords += Array(package['repo_metadata']["topics"]) if package['repo_metadata'].present?
        all_keywords += Array(package["keywords_array"])
        project.keywords = all_keywords.reject(&:blank?).uniq { |keyword| keyword.downcase }.dup
        project.save
        project.sync_async unless project.last_synced_at.present?
      end
  
      page += 1
    end
  end

  def import_projects_from_critical_packages
    return unless registry_name.present?
    page = 1
    loop do
      puts "Fetching page #{page} of projects for #{name}"
      resp = ecosystems_api_request("https://packages.ecosyste.ms/api/v1/registries/#{registry_name}/packages", critical: true, per_page: 100, page: page)
      break unless resp.status == 200

      data = JSON.parse(resp.body)
      packages = data
      break if packages.empty?

      packages = packages.reject { |p| p['repository_url'].blank? }
      packages.each do |package|
        project = Project.find_or_create_by(url: package['repository_url'])
        project.repository = Project.stored_repository(package['repo_metadata']) if project.repository.blank?
        project.add_package(package)
        project.registry_names += [registry_name] unless project.registry_names.include?(registry_name)
        project.save
        project.sync_async unless project.last_synced_at.present?
      end

      page += 1
    end
  end

  def current_balance_cents
    current_balance * 100
  end

  class AllocationError < StandardError; end

  # Money promised to open expenses or to payouts with an unknown outcome is still in the
  # ledger balance until Open Collective pays it, so it is held back from new allocations.
  # Any status other than a final one counts, including a missing status.
  def committed_cents
    Fund.transaction(isolation: :repeatable_read) do
      covered = Set.new
      expense_amounts = {}
      Invitation.joins(:project_allocation).where(project_allocations: { fund_id: id })
        .not_deleted.where.not(member_invitation_id: [nil, '']).preload(:project_allocation).find_each do |invitation|
        next if Invitation::FINAL_EXPENSE_STATUSES.include?(invitation.status)
        next if expense_amounts.key?(invitation.member_invitation_id)

        owner = invitation.project_allocation
        member_ids = Array(invitation.data&.dig('aggregated_allocation_ids')).presence || [owner.id]
        members = project_allocations.where(allocation_id: owner.allocation_id, id: member_ids | [owner.id]).to_a
        amount = invitation.data&.dig('amount')
        expense_amounts[invitation.member_invitation_id] = amount.is_a?(Integer) ? amount : members.sum { |pa| pa.amount_cents.to_i }
        covered.merge(members.map(&:id))
      end
      total = expense_amounts.values.sum

      ProjectAllocationEvent.where(fund_id: id, event_type: ProjectAllocationEvent::ATTEMPT_EVENTS, status: 'pending').find_each do |attempt|
        ids = Array(attempt.metadata&.dig('allocation_ids')).map(&:to_i)
        next if ids.empty? || ids.all? { |pa_id| covered.include?(pa_id) }

        amount = attempt.metadata&.dig('amount_cents')
        total += amount.is_a?(Integer) ? amount : project_allocations.where(id: ids).sum(:amount_cents)
        covered.merge(ids)
      end

      # An allocation held open past month-end close pays its unpaid projects on the next run, but only
      # those with a payout route; the rest return to the balance like any unclaimed allocation.
      total + project_allocations.unpaid.joins(:allocation, :project).where(allocations: { completed_at: nil })
        .where(projects: { funding_rejected: [false, nil] }).where.not(id: covered.to_a)
        .preload(:project, :funding_source).select(&:payout_route?).sum(&:amount_cents)
    end
  end

  def allocation_due?
    possible_projects&.any? && !allocations.exists?(year: Time.zone.now.year, month: Time.zone.now.month)
  end

  # Pass a committed amount read before the ledger import, so an expense paid in between is
  # subtracted twice rather than released before its debit is imported.
  def allocate_to_projects(committed: nil)
    return unless allocation_due?

    balance = (current_balance * 100).round
    committed ||= committed_cents
    available = balance - committed
    if available < minimum_for_allocation_cents
      Rails.logger.info "Fund #{slug}: balance #{balance} less committed #{committed} below minimum #{minimum_for_allocation_cents}, recording skipped allocation"
      record_skipped_allocation(balance_cents: balance, committed_cents: committed) if allocations.completed.exists?
      return
    end

    allocate(available, balance_cents: balance, committed_cents: committed)
  end

  def record_skipped_allocation(balance_cents: nil, committed_cents: nil)
    allocations.create!(
      year: Time.zone.now.year,
      month: Time.zone.now.month,
      total_cents: 0,
      funded_projects_count: 0,
      balance_cents: balance_cents,
      committed_cents: committed_cents,
      completed_at: Time.zone.now
    )
  end

  def allocate(total_cents, balance_cents: nil, committed_cents: nil)
    return unless possible_projects.any?
    return if total_cents < minimum_for_allocation_cents

    allocations = Allocation.where(fund_id: id, year: Time.zone.now.year, month: Time.zone.now.month)
    return if allocations.any?

    allocations = Allocation.create!(fund_id: id, year: Time.zone.now.year, month: Time.zone.now.month, total_cents: total_cents,
      balance_cents: balance_cents, committed_cents: committed_cents)
    allocations.calculate_funded_projects
  end

  def possible_projects
    if primary_topic.present?
      Project.canonical.keyword(all_keywords).exclude_keywords(excluded_topics).not_rejected_funding.with_data
    elsif registry_name.present?
      Project.canonical.registry_name(registry_name).not_rejected_funding.with_data
    end
  end

  def open_collective_project_url
    return nil if opencollective_project_id.blank?
    "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/#{ENV['OPENCOLLECTIVE_PARENT_SLUG']}/projects/#{oc_project_slug}"
  end

  def open_collective_project_embed_url(redirect_url: nil)
    return nil if opencollective_project_id.blank?
    url = "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/embed/#{ENV['OPENCOLLECTIVE_PARENT_SLUG']}/projects/#{oc_project_slug}/donate?hideSteps=false&hideFAQ=true&hideHeader=false"
    url += "&redirect=#{redirect_url}" if redirect_url.present?
    url
  end

  def open_collective_project_donate_url(redirect_url: nil)
    return nil if opencollective_project_id.blank?
    url = "#{open_collective_project_url}/donate"
    url += "?redirect=#{redirect_url}" if redirect_url.present?
    url
  end

  def invoice_mailto_url
    "mailto:hello@oscollective.org?subject=#{name} Fund Invoice&body=Please send an invoice for the #{name} Fund to the following address:"
  end

  def oc_project_slug
    "oc-#{slug}-fund"
  end

  def sync_opencollective_project_async
    SyncFundProjectWorker.perform_async(id)
  end

  def sync_opencollective_project
    return unless opencollective_project_id.present? || featured?
    if opencollective_project_id.present?
      fetch_opencollective_project
    else
      setup_opencollective_project
    end
    RegisterFundWebhookWorker.perform_async(id) if opencollective_project_id.present? && oc_webhook_id.blank?
    sync_transactions
    update_column(:last_synced_at, Time.zone.now)
  end

  def fetch_opencollective_project
    query = <<~GRAPHQL
      query($slug: String!) {
        project(slug: $slug) {
          id
          legacyId
          name
          description
          slug
          tags
          createdAt
          updatedAt
        }
      }
    GRAPHQL

    variables = { slug: oc_project_slug }

    payload = { query: query, variables: variables }.to_json

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPEN_COLLECTIVE_API_KEY']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    begin
      response_data = JSON.parse(response.body)
  
      if response_data['data'] && response_data['data']['project']
        project_data = response_data['data']['project']
        update!(opencollective_project: project_data, opencollective_project_id: project_data['id']) 
      else
        puts "No project data found. Response: #{response.body}"
      end
    rescue JSON::ParserError => e
      puts "Failed to parse response: #{e.message}"
    end

  end

  def update_social_links
    query = <<~GRAPHQL
      mutation UpdateSocialLinks($account: AccountReferenceInput!, $socialLinks: [SocialLinkInput!]!) {
        updateSocialLinks(account: $account, socialLinks: $socialLinks) {
          type
          url
          createdAt
          updatedAt
        }
      }
    GRAPHQL

    variables = {
      account: { slug: oc_project_slug },
      socialLinks: [
        { type: "WEBSITE", url: "https://funds.ecosyste.ms/funds/#{slug}" }
      ]
    }

    payload = { query: query, variables: variables }.to_json

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    puts "Response status: #{response.status}"
    puts "Response body: #{response.body}"

    response_data = JSON.parse(response.body)

    if response_data['errors']
      puts "GraphQL Errors: #{response_data['errors']}"
    else
      return response_data['data']['updateSocialLinks']
    end
  end

  def setup_opencollective_project
    return if opencollective_project_id.present?
  
    file = download_image(logo_url)
    return unless file
  
    query = <<~GRAPHQL
      mutation CreateProject($parent: AccountReferenceInput!, $project: ProjectCreateInput!) {
        createProject(parent: $parent, project: $project) {
          id
          legacyId
          name
          description
          slug
          tags
          imageUrl
          createdAt
          updatedAt
        }
      }
    GRAPHQL
  
    operations = {
      query: query,
      variables: {
        parent: { slug: ENV['OPENCOLLECTIVE_PARENT_SLUG'] },
        project: {
          name: "#{name} Fund",
          slug: oc_project_slug,
          description: "Supporting maintainers and communities in the #{name} ecosystem.",
          tags: ["open-source", "community", "fund", slug],
          image: nil # Placeholder for the file reference
        }
      }
    }.to_json
  
    map = {
      "1" => ["variables.project.image"]
    }.to_json
  
    payload = {
      operations: Faraday::Multipart::ParamPart.new(operations, 'application/json'),
      map: Faraday::Multipart::ParamPart.new(map, 'application/json'),
      "1" => Faraday::Multipart::FilePart.new(file.path, 'image/png', 'logo.png')
    }
  
    connection = Faraday.new(url: "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}") do |faraday|
      faraday.request :multipart
      faraday.adapter Faraday.default_adapter
    end
  
    response = connection.post do |req|
      req.url "/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}"
      req.headers['Authorization'] = "Bearer #{ENV['OPENCOLLECTIVE_TOKEN']}" # Authorization header
      req.headers['Personal-Token'] = ENV['OPENCOLLECTIVE_TOKEN'] # Personal-Token header
      req.body = payload
    end
  
    puts "Response status: #{response.status}"
    puts "Response body: #{response.body}"
  
    response_data = JSON.parse(response.body)
  
    if response_data['errors']
      puts "GraphQL Errors: #{response_data['errors']}"
    else
      project_data = response_data.dig('data', 'createProject')
      if project_data
        puts "Project created! ID: #{project_data['id']}, Name: #{project_data['name']}, Description: #{project_data['description']}"
        self.opencollective_project_id = project_data['id']
        self.opencollective_project = project_data
        save
        update_social_links
        return project_data
      else
        raise "Project creation failed"
      end
    end
  ensure
    file.close if file
    file.unlink if file
  end

  LOGO_HOSTS = %w[explore-feed.github.com github.com avatars.githubusercontent.com raw.githubusercontent.com].freeze
  MAX_LOGO_BYTES = 5.megabytes

  def download_image(url)
    return if url.blank?

    file = Tempfile.new(['logo', '.png'], binmode: true)
    fetch_logo(URI.parse(url), file, redirects_left: 3)
    file.rewind
    file
  rescue URI::Error, IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
    file&.close!
    nil
  end

  def fetch_logo(uri, file, redirects_left:)
    unless uri.is_a?(URI::HTTPS) && LOGO_HOSTS.include?(uri.host&.downcase) && uri.port == 443 && !uri.userinfo
      raise IOError, 'Unsupported logo URL'
    end

    Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
      http.max_retries = 0
      http.request_get(uri.request_uri) do |response|
        case response
        when Net::HTTPRedirection
          location = response['location']
          raise IOError, 'Invalid logo redirect' if redirects_left.zero? || location.blank?
          return fetch_logo(uri.merge(location), file, redirects_left: redirects_left - 1)
        when Net::HTTPSuccess
          response.read_body do |chunk|
            raise IOError, 'Logo too large' if file.pos + chunk.bytesize > MAX_LOGO_BYTES
            file.write(chunk)
          end
        else
          raise IOError, 'Logo download failed'
        end
      end
    end
  end

  def webhook_url
    Rails.application.routes.url_helpers.webhooks_url(
      host: 'funds.ecosyste.ms', protocol: 'https', token: signed_id(purpose: :opencollective_webhook)
    )
  end

  def setup_webhook(update_existing: false)
    return if opencollective_project_id.blank?
    return if oc_webhook_id.present? && !update_existing

    if oc_webhook_id.present?
      operation = 'updateWebhook'
      input = 'WebhookUpdateInput'
      webhook = { id: oc_webhook_id }
    else
      operation = 'createWebhook'
      input = 'WebhookCreateInput'
      webhook = { account: { id: opencollective_project_id, slug: oc_project_slug } }
    end

    query = <<~GRAPHQL
      mutation ($webhook: #{input}!) {
        registration: #{operation}(webhook: $webhook) { id }
      }
    GRAPHQL
    variables = { webhook: webhook.merge(activityType: "ACTIVITY_ALL", webhookUrl: webhook_url) }
    payload = { query: query, variables: variables }.to_json

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    raise WebhookRateLimited.new(id, response.headers['Retry-After']) if response.status == 429

    body = JSON.parse(response.body) if response.success?
    errors = Array(body&.dig('errors'))
    if errors.any? { |error| error['message'].to_s.include?('Too many webhook URL validations') }
      raise WebhookRateLimited.new(id, response.headers['Retry-After'])
    end

    registration = body&.dig('data', 'registration')
    unless errors.empty? && registration && registration['id'].present?
      raise "Open Collective webhook registration failed for fund #{id} (HTTP #{response.status})"
    end

    update!(oc_webhook_id: registration['id']) if registration['id'] != oc_webhook_id
    registration
  end

  def total_donations
    transactions.donations.sum(:net_amount) + transactions.host_fees.sum(:net_amount)
  end

  def total_expenses
    transactions.expenses.sum(:net_amount).round(2)
  end

  def current_balance
    transactions.sum(:net_amount).round(2)
  end

  def total_donors
    total_donors_count
  end

  def total_distributed_cents
    (transactions.where(transaction_kind: 'EXPENSE').sum(:amount).abs * 100).to_i
  end

  def total_funded_projects
    allocations.sum{|a| a.funded_projects_count || 0 }
  end

  def sync_transactions
    TransactionImport.new(self).run
  end

  def transaction_attributes(node)
    unless node.dig('amount', 'value').is_a?(Numeric) && node.dig('netAmount', 'value').is_a?(Numeric)
      raise TransactionImport::Error, "Missing OC transaction amount for #{slug} (#{node['uuid']})"
    end
    {
      fund_id: id,
      legacy_id: node['legacyId'],
      uuid: node['uuid'],
      amount: node.fetch('amount').fetch('value'),
      net_amount: node.fetch('netAmount').fetch('value'),
      transaction_type: node['type'],
      transaction_kind: node['kind'],
      transaction_expense_type: node['expense'] ? node['expense']['type'] : nil,
      currency: node['amount']['currency'],
      account: node['type'] == 'DEBIT' ? node['toAccount']['slug'] : node['fromAccount']['slug'],
      account_name: node['type'] == 'DEBIT' ? node['toAccount']['name'] : node['fromAccount']['name'],
      account_image_url: node['type'] == 'DEBIT' ? node['toAccount']['imageUrl'] : node['fromAccount']['imageUrl'],
      order: node['order'],
      created_at: node['createdAt'],
      description: node['description']
    }
  end

  def fetch_transactions_from_graphql(offset: 0, verify_only: false)
    graphql_url = "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}"

    details = <<~GRAPHQL unless verify_only
      legacyId
      amount {
        value
        currency
      }
      description
      netAmount {
        value
        currency
      }
      createdAt
      type
      kind
      order {
        id
        legacyId
        description
        quantity
        status
        frequency
        nextChargeDate
        createdAt
        updatedAt
        hostFeePercent
        platformTipEligible
        tags
        data
        customData
        memo
        processedAt
        needsConfirmation
      }
      expense {
        type
      }
      toAccount {
        slug
        name
        imageUrl
      }
      fromAccount {
        slug
        name
        imageUrl
      }
    GRAPHQL

    query = <<~GRAPHQL
      query Transactions(
        $account: [AccountReferenceInput!]
        $limit: Int
        $offset: Int
      ) {
        transactions(
          account: $account
          orderBy: { field: CREATED_AT, direction: ASC }
          limit: $limit
          offset: $offset
        ) {
          offset
          limit
          totalCount
          nodes {
            uuid
            updatedAt
            #{details}
          }
        }
      }
    GRAPHQL

    conn = Faraday.new(url: graphql_url) do |faraday|
      faraday.options.open_timeout = 5
      faraday.options.timeout = 20
      faraday.response :follow_redirects
      faraday.adapter Faraday.default_adapter
    end

    resp = conn.post do |req|
      req.headers['Content-Type'] = 'application/json'
      req.body = { query: query, variables: { account: { slug: oc_project_slug }, limit: 1000, offset: offset } }.to_json
    end

    raise TransactionImport::Error, "OC transaction request for #{slug} at offset #{offset} returned HTTP #{resp.status}" unless resp.success?
    data = JSON.parse(resp.body)
    if data['errors'].present?
      raise TransactionImport::Error, "OC transaction request for #{slug} at offset #{offset} failed: #{data['errors'].pluck('message').join(', ')}"
    end
    data
  rescue Faraday::Error, JSON::ParserError => error
    raise TransactionImport::Error, "OC transaction request for #{slug} at offset #{offset} failed (#{error.class})"
  end

  def funder_names
    transactions.donations.distinct.pluck(:account_name)
  end

  def largest_donation_amount
    transactions.donations.maximum(:amount)
  end

  def average_donation_amount
    transactions.donations.average(:amount)
  end

  def total_donation_amount
    total_donation_amount_cents / 100.0
  end

  def funders
    @funders ||= transactions.donations.map{|t| {name: t.account_name, slug: t.account, image_url: t.account_image_url, amount: t.amount}}
      .group_by { |t| t[:slug] }
      .map { |slug, txns| { slug: slug, name: txns.first[:name], image_url: txns.first[:image_url], donations_count: txns.length, amount: txns.sum { |t| t[:amount] } } }
      .sort_by { |f| -f[:amount] }
  end

  def repeat_funders
    funders.select{|f| f[:donations_count] > 1}
  end

  def single_funders
    funders.select{|f| f[:donations_count] == 1}
  end

  def attempted_project_count
    project_allocations.pluck(:project_id).uniq.length
  end

  def funded_project_ids
    project_allocations.funded.distinct.pluck(:project_id)
  end

  def funded_projects
    Project.where(id: funded_project_ids)
  end

  def funded_projects_count
    funded_project_ids.length
  end

  def top_funded_projects
    project_allocations_table = ProjectAllocation.arel_table
    total_amount = project_allocations_table[:amount_cents].sum
    ranked_projects = ProjectAllocation.funded
      .where(project_id: project_allocations.where(funded: true).select(:project_id))
      .select(project_allocations_table[:project_id], total_amount.as('total_amount_cents'))
      .group(project_allocations_table[:project_id])
      .order(total_amount.desc)
      .limit(5)

    projects_table = Project.arel_table
    funded_project_totals = Arel::Table.new(:funded_project_totals)
    funded_project_totals_join = projects_table
      .join(funded_project_totals)
      .on(funded_project_totals[:project_id].eq(projects_table[:id]))
      .join_sources

    Project
      .with(funded_project_totals: ranked_projects)
      .joins(funded_project_totals_join)
      .select(projects_table[Arel.star], funded_project_totals[:total_amount_cents])
      .order(funded_project_totals[:total_amount_cents].desc)
  end

  def funded_project_downloads
    funded_projects.sum(:total_downloads)
  end

  def funded_project_dependent_repos
    funded_projects.sum(:total_dependent_repos)
  end

  def funded_project_dependent_packages
    funded_projects.sum(:total_dependent_packages)
  end

  def possible_project_downloads
    possible_project_totals[0]
  end

  def possible_project_dependent_repos
    possible_project_totals[1]
  end

  def possible_project_dependent_packages
    possible_project_totals[2]
  end

  def possible_project_totals
    projects_table = Project.arel_table
    total_for = lambda do |column|
      Arel::Nodes::NamedFunction.new(
        'COALESCE',
        [projects_table[column].sum, Arel::Nodes.build_quoted(0)]
      )
    end

    @possible_project_totals ||= possible_projects.pick(
      total_for.call(:total_downloads),
      total_for.call(:total_dependent_repos),
      total_for.call(:total_dependent_packages)
    )
  end

  def latest_allocation
    return @latest_allocation if defined?(@latest_allocation)

    @latest_allocation = allocations.order(created_at: :desc).first
  end

  def allocations_with_totals
    allocations_table = Allocation.arel_table
    project_allocations_table = ProjectAllocation.arel_table
    total_allocated = Arel::Nodes::NamedFunction.new(
      'COALESCE',
      [project_allocations_table[:amount_cents].sum, Arel::Nodes.build_quoted(0)]
    ).as('total_allocated_cents')

    allocations
      .left_joins(:project_allocations)
      .select(
        allocations_table[Arel.star],
        total_allocated,
        project_allocations_table[:id].count.as('projects_count')
      )
      .group(allocations_table[:id])
      .order(created_at: :desc)
  end

  def completed_allocations_total
    completed_allocations_total_cents / 100.0
  end

  def funded_projects_with_totals
    projects = Project.arel_table
    allocations = ProjectAllocation.arel_table
    total = allocations[:amount_cents].sum

    Project
      .joins(:project_allocations)
      .where(project_allocations: { fund_id: id })
      .merge(ProjectAllocation.funded)
      .select(projects[Arel.star], total.as("total_amount_cents"))
      .group(projects[:id])
      .order(total.desc, projects[:id].asc)
  end

  def refresh_transfer_funding!(amounts: nil)
    audited = ProjectAllocationEvent.where(fund_id: id, event_type: 'payout_osc_collective').select(:project_allocation_id)
    oc_sources = FundingSource.where(platform: 'opencollective.com').select(:id)
    legacy = project_allocations.where(funding_source_id: oc_sources, paid_at: ...ProjectAllocation::LegacyTransfer::AUDIT_START)
    candidates = project_allocations.where(id: audited).or(legacy)
    candidates = candidates.where(amount_cents: amounts) if amounts
    candidates.find_each(&:refresh_funded!)
  end

  def update_stats
    refresh_transfer_funding!
    update(
      balance: current_balance,
      total_donation_amount_cents: (transactions.donations.sum(:amount) * 100).to_i,
      total_donors_count: transactions.donations.distinct.count(:account),
      completed_allocations_total_cents: allocations.completed.sum(&:complete_payout_total_cents)
    )
  end

  def in_progress_allocations_total
    allocations.not_completed.sum(:total_cents) / 100.0
  end

  def next_allocation_date
    now = Time.zone.now
    next_month = now.day > 3 ? now.next_month : now
    Time.zone.local(next_month.year, next_month.month, 3)
  end
end

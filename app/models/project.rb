class Project < ApplicationRecord
  include EcosystemsApiClient

  validates :url, presence: true, uniqueness: { case_sensitive: false }
  validates :confirmed_contact_email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :confirmed_contact_email, presence: true, if: -> { confirmed_contact_recipient.present? }
  validates :confirmed_contact_recipient, presence: true, if: -> { confirmed_contact_email.present? }

  has_many :project_allocations
  has_many :allocations, through: :project_allocations
  has_many :funds, through: :allocations
  belongs_to :funding_source, optional: true
  belongs_to :canonical_project, class_name: 'Project', optional: true

  STORED_PACKAGE_KEYS = %w[
    id name ecosystem description homepage keywords_array status licenses documentation_url
    registry_url repository_url dependent_packages_url
    latest_release_number latest_release_published_at last_synced_at versions_count
    dependent_packages_count dependent_repos_count downloads downloads_period docker_downloads_count
    rankings maintainers advisories
  ].freeze
  UNUSED_REPOSITORY_KEYS = %w[scorecard tags].freeze

  def self.stored_package(package)
    stored = package.slice(*STORED_PACKAGE_KEYS, 'registry', 'metadata')
    stored['registry'] = stored['registry'].slice('name') if stored['registry'].is_a?(Hash)
    stored['metadata'] = stored['metadata'].slice('funding') if stored['metadata'].is_a?(Hash)
    stored
  end

  def self.stored_repository(repository)
    return repository unless repository.is_a?(Hash)

    stored = repository.except(*UNUSED_REPOSITORY_KEYS)
    stored['host'] = repository['host'].slice('name') if repository['host'].is_a?(Hash)
    stored
  end

  # Loads one project at a time: a single packages value can be hundreds of megabytes.
  def self.trim_stored_json
    in_batches(of: 1000) do |batch|
      batch.pluck(:id).each do |id|
        project = select(:id, :packages, :repository).find_by(id: id)
        next unless project

        changes = {}
        packages = project.packages.map { |package| stored_package(package) } if project.packages.is_a?(Array)
        changes[:packages] = packages if packages && packages != project.packages
        repository = stored_repository(project.repository)
        changes[:repository] = repository if repository != project.repository
        project.update_columns(changes) if changes.any?
      end
    end
  end

  scope :canonical, -> { where(canonical_project_id: nil) }
  scope :active, -> { where("(repository ->> 'archived') = ?", 'false') }
  scope :archived, -> { where("(repository ->> 'archived') = ?", 'true') }

  scope :language, ->(language) { where("(repository ->> 'language') = ?", language) }
  scope :owner, ->(owner) { where("(repository ->> 'owner') = ?", owner) }
  scope :keyword, ->(keywords) { where("keywords && ARRAY[?]::varchar[]", keywords) }
  scope :exclude_keywords, ->(keywords) { where("NOT (keywords && ARRAY[?]::varchar[])", keywords) }

  scope :with_readme, -> { where.not(readme: nil) }
  scope :with_repository, -> { where.not(repository: {}) }
  scope :with_commits, -> { where.not(commits: nil) }
  scope :with_keywords, -> { where.not(keywords: []) }
  scope :without_keywords, -> { where(keywords: []) }
  scope :with_packages, -> { where.not(packages: [nil, []]) }

  scope :registry_name, ->(registry_name) { where("registry_names @> ARRAY[?]::varchar[]", registry_name) }

  scope :with_license, -> { where.not(licenses: []) }
  scope :without_license, -> { where(licenses: []) }

  scope :synced, -> { where.not(last_synced_at: nil) }

  scope :not_rejected_funding, -> { where(funding_rejected: false) }

  scope :with_data, -> { where("total_downloads > 0 OR total_dependent_repos > 0 OR total_dependent_packages > 0") }

  before_save :set_name

  def set_name
    self.name = to_s
  end

  def self.sync_projects_with_allocations
    Project.where(id: ProjectAllocation.select(:project_id)).select(:id, :url).find_each do |project|
      puts project.url
      project.sync_async
    end
  end

  def self.sync_least_recently_synced
    Project.canonical
      .where('COALESCE(last_sync_attempted_at, last_synced_at) IS NULL OR COALESCE(last_sync_attempted_at, last_synced_at) < ?', 1.day.ago)
      .order(Arel.sql('COALESCE(last_sync_attempted_at, last_synced_at) ASC NULLS FIRST, id')).limit(100).each do |project|
      project.sync_async
    end
  end

  def self.sync_all
    Project.all.each do |project|
      project.sync_async
    end
  end

  def to_s
    name.presence || repo_name.presence || url
  end

  def repo_name
    return nil unless repository_url.present?
    repository_url.split('/').last
  end

  def repository_url
    repo_url = github_pages_to_repo_url(url)
    return repo_url if repo_url.present?
    url
  end

  def github_pages_to_repo_url(github_pages_url)
    return if github_pages_url.blank?
    match = github_pages_url.chomp('/').match(/https?:\/\/(.+)\.github\.io\/(.+)/)
    return nil unless match
  
    username = match[1]
    repo_name = match[2]
  
    "https://github.com/#{username}/#{repo_name}"
  end

  def first_created
    return unless repository.present?
    Time.parse(repository['created_at'])
  end

  def sync(visited_ids = [])
    return if visited_ids.include?(id)

    update_columns(last_sync_attempted_at: Time.current)
    return sync_canonical_project(visited_ids) if canonical_project_id.present?

    status = check_url
    return if status.blank?
    return sync_canonical_project(visited_ids) if canonical_project_id.present?

    fetch_repository
    fetch_owner
    # fetch_dependencies
    fetch_packages
    combine_keywords
    fetch_commits
    # fetch_events
    # fetch_issue_stats
    fetch_readme
    set_funding_links
    find_or_create_funding_source
    search_for_collective
    set_licenses
    set_totals
    update!(last_synced_at: Time.current)
    ping
    true
  end

  def sync_canonical_project(visited_ids)
    return unless canonical_project.sync(visited_ids + [id])

    update!(canonical_project.attributes.slice(
      'repository', 'owner', 'packages', 'keywords', 'commits', 'readme', 'funding_links',
      'funding_source_id', 'licenses', 'total_downloads', 'total_dependent_repos',
      'total_dependent_packages', 'last_synced_at'
    ))
  end

  def set_totals
    self.total_downloads = downloads
    self.total_dependent_repos = dependent_repos_count
    self.total_dependent_packages = dependent_packages_count
    self.save
  end

  def sync_async
    SyncProjectWorker.perform_async(id)
  end

  def check_url
    conn = Faraday.new(url: url) do |faraday|
      faraday.response :follow_redirects
      faraday.adapter Faraday.default_adapter
    end

    response = conn.get
    return unless response.success?
    destination = Project.where.not(id: id).find_by(url: response.env.url.to_s)
    if destination
      update!(canonical_project: destination)
    else
      update!(url: response.env.url.to_s)
    end
  rescue ActiveRecord::RecordInvalid => e
    puts "Duplicate url #{url}"
    puts e.class
    return nil
  rescue
    puts "Error checking url for #{url}"
    return nil
  end

  def combine_keywords
    all_keywords = []
    all_keywords += repository["topics"] if repository.present?
    all_keywords += packages.flat_map{|p| Array(p["keywords_array"]) } if packages.present?
    self.keywords = all_keywords.reject(&:blank?).uniq { |keyword| keyword.downcase }.dup
    self.save
  rescue FrozenError
    puts "Error combining keywords for #{repository_url}"
  end

  def ping
    ping_urls.each do |url|
      ecosystems_api_request(url) rescue nil
    end
  end

  def ping_urls
    ([repos_ping_url] + [issues_ping_url] + [commits_ping_url] + packages_ping_urls + [owner_ping_url]).compact.uniq
  end

  def repos_ping_url
    return unless repository.present? && repository['host'].present?
    "https://repos.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/repositories/#{repository['full_name']}/ping"
  end

  def issues_ping_url
    return unless repository.present? && repository['host'].present?
    "https://issues.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/repositories/#{repository['full_name']}/ping"
  end

  def commits_ping_url
    return unless repository.present? && repository['host'].present?
    "https://commits.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/repositories/#{repository['full_name']}/ping"
  end

  def packages_ping_urls
    return [] unless packages.present?
    packages.map do |package|
      next unless package['registry'].present? && package['registry']['name'].present?
      "https://packages.ecosyste.ms/api/v1/registries/#{package['registry']['name']}/packages/#{package['name']}/ping"
    end.compact
  end

  def owner_ping_url
    return unless repository.present? && repository['host'].present?
    "https://repos.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/owners/#{repository['owner']}/ping"
  end

  def description
    return read_attribute(:description) if read_attribute(:description).present?
    return repository["description"] if repository.present? && repository["description"].present?
    return package_description if packages.present?
  end

  def package_description
    return unless packages.present?
    # select first non-empty description
    packages.map{|p| p["description"] }.reject(&:blank?).first
  end

  def published_at
    return unless repository.present?
    return unless repository["created_at"].present?
    Time.parse(repository["created_at"])
  end

  def repos_api_url
    if repository.present?
      "https://repos.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/repositories/#{repository['full_name']}"  
    else
      "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=#{repository_url}"
    end
  end

  def repos_url
    return unless repository.present?
    "https://repos.ecosyste.ms/hosts/#{repository['host']['name']}/repositories/#{repository['full_name']}"
  end

  def fetch_repository
    response = ecosystems_api_request(repos_api_url)
    return unless response.success?
    self.repository = self.class.stored_repository(JSON.parse(response.body))
    self.save
  rescue
    puts "Error fetching repository for #{repository_url}"
  end

  def owner_api_url
    return unless repository.present?
    return unless repository["owner"].present?
    return unless repository["host"].present?
    return unless repository["host"]["name"].present?
    "https://repos.ecosyste.ms/api/v1/hosts/#{repository['host']['name']}/owners/#{repository['owner']}"
  end

  def owner_url
    return unless repository.present?
    return unless repository["owner"].present?
    return unless repository["host"].present?
    return unless repository["host"]["name"].present?
    "https://repos.ecosyste.ms/hosts/#{repository['host']['name']}/owners/#{repository['owner']}"
  end

  def fetch_owner
    return unless owner_api_url.present?
    response = ecosystems_api_request(owner_api_url)
    return unless response.success?
    self.owner = JSON.parse(response.body)
    self.save
  rescue
    puts "Error fetching owner for #{repository_url}"
  end

  def timeline_url
    return unless repository.present?
    return unless repository["host"]["name"] == "GitHub"

    "https://timeline.ecosyste.ms/api/v1/events/#{repository['full_name']}/summary"
  end

  def fetch_events
    return unless timeline_url.present?
    response = ecosystems_api_request(timeline_url)
    return unless response.success?
    summary = JSON.parse(response.body)

    response = ecosystems_api_request(timeline_url, after: 1.year.ago.to_fs(:iso8601))
    return unless response.success?
    last_year = JSON.parse(response.body)

    self.events = {
      "total" => summary,
      "last_year" => last_year
    }
    self.save
  rescue
    puts "Error fetching events for #{repository_url}"
  end

  # TODO fetch repo dependencies
  # TODO fetch repo tags

  def packages_url
    "https://packages.ecosyste.ms/api/v1/packages/lookup?order=asc&repository_url=#{repository_url}&sort=created_at"
  end

  def add_package(package)
    return if packages.any? { |existing| existing['registry_url'] == package['registry_url'] }

    self.packages += [self.class.stored_package(package)]
  end

  def has_next_page?(response)
    response['Link'].to_s.match?(/;\s*rel\s*=\s*"?next(?:\s|[,;"]|$)/i)
  end

  def fetch_packages
    page = 1
    packages = {}

    loop do
      response = ecosystems_api_request(packages_url, {page: page})
      return unless response.success?

      items = JSON.parse(response.body)
      items.each do |item|
        id = item["id"]
        raise "Missing package id in item: #{item.inspect}" if id.blank?
        packages[id] ||= self.class.stored_package(item)
      end

      break unless has_next_page?(response)
      page += 1
    end

    self.packages = packages.values
    self.save!
  rescue StandardError => e
    puts "Error fetching packages for #{repository_url}: #{e.message}"
  end

  def commits_api_url
    "https://commits.ecosyste.ms/api/v1/repositories/lookup?url=#{repository_url}"
  end

  def commits_url
    "https://commits.ecosyste.ms/repositories/lookup?url=#{repository_url}"
  end

  def fetch_commits
    response = ecosystems_api_request(commits_api_url)
    return unless response.success?
    self.commits = JSON.parse(response.body)
    self.save
  rescue
    puts "Error fetching commits for #{repository_url}"
  end

  def committers_names
    return [] unless commits.present?
    return [] unless commits["committers"].present?
    commits["committers"].map{|c| c["name"].downcase }.uniq
  end

  def committers
    return [] unless commits.present?
    return [] unless commits["committers"].present?
    commits["committers"].map{|c| [c["name"].downcase, c["count"]]}.each_with_object(Hash.new {|h,k| h[k] = 0}) { |(x,d),h| h[x] += d }
  end

  def raw_committers
    return [] unless commits.present?
    return [] unless commits["committers"].present?
    commits["committers"]
  end

  def fetch_dependencies
    return unless repository.present?
    conn = Faraday.new(url: repository['manifests_url']) do |faraday|
      faraday.response :follow_redirects
      faraday.adapter Faraday.default_adapter
    end
    response = conn.get
    return unless response.success?
    self.dependencies = JSON.parse(response.body)
    self.save
  rescue
    puts "Error fetching dependencies for #{repository_url}"
  end

  def issues_api_url
    "https://issues.ecosyste.ms/api/v1/repositories/lookup?url=#{repository_url}"
  end

  def issue_stats_url
    "https://issues.ecosyste.ms/repositories/lookup?url=#{repository_url}"
  end

  def fetch_issue_stats
    response = ecosystems_api_request(issues_api_url)
    return unless response.success?
    self.issue_stats = JSON.parse(response.body)
    self.save
  rescue => e
    puts "Error fetching issues for #{repository_url}"
    puts e
  end

  def language
    return unless repository.present?
    repository['language']
  end

  def language_with_default
    language.presence || 'Unknown'
  end

  def issue_stats
    i = read_attribute(:issue_stats) || {}
    JSON.parse(i.to_json, object_class: OpenStruct)
  end

  def language
    return unless repository.present?
    repository['language']
  end

  def owner_name
    return unless repository.present?
    repository['owner']
  end

  def avatar_url
    return unless repository.present?
    repository['icon_url']
  end

  def stars
    return 0 unless repository.present?
    repository['stargazers_count'] || 0
  end
  
  def packages_count
    return 0 unless packages.present?
    packages.length
  end

  def monthly_downloads
    return 0 unless packages.present?
    packages.select{|p| p['downloads_period'] == 'last-month' }.map{|p| p["downloads"] || 0 }.sum
  end

  def packages_from_registry(registry_name)
    return [] unless packages.present?
    packages.select{|p| p['registry'].present? && p['registry']['name'] == registry_name }
  end

  def downloads(registry_name = nil)
    return 0 unless packages.present?
    if registry_name.present?
      packages_from_registry(registry_name).map{|p| p["downloads"] || 0 }.sum
    else
      packages.map{|p| p["downloads"] || 0 }.sum
    end
  end

  def dependent_repos_count(registry_name = nil)
    return 0 unless packages.present?
    if registry_name.present?
      packages_from_registry(registry_name).map{|p| p["dependent_repos_count"] || 0 }.sum
    else
      packages.map{|p| p["dependent_repos_count"] || 0 }.sum
    end
  end

  def dependent_packages_count(registry_name = nil)
    return 0 unless packages.present?
    if registry_name.present?
      packages_from_registry(registry_name).map{|p| p["dependent_packages_count"] || 0 }.sum
    else
      packages.map{|p| p["dependent_packages_count"] || 0 }.sum
    end
  end

  def issue_associations
    return [] unless issue_stats.present?
    (issue_stats['issue_author_associations_count'].keys + issue_stats['pull_request_author_associations_count'].keys).uniq
  end

  def repository_license
    return nil unless repository.present?
    repository['license'] || repository.dig('metadata', 'files', 'license')
  end

  def packages_licenses
    return [] unless packages.present?
    packages.map{|p| p['licenses'] }.compact
  end

  def readme_license
    return nil unless readme.present?
    readme_image_urls.select{|u| u.downcase.include?('license') }.any?
  end

  def open_source_license?
    (packages_licenses + [repository_license] + [readme_license]).compact.uniq.any?
  end

  def licenses
    ([repository_license] + packages_licenses).compact.uniq
  end

  def set_licenses
    self.licenses = licenses
    self.save
  end

  def past_year_total_commits
    return 0 unless commits.present?
    commits['past_year_total_commits'] || 0
  end

  def past_year_total_commits_exclude_bots
    return 0 unless commits.present?
    past_year_total_commits - past_year_total_bot_commits
  end

  def past_year_total_bot_commits
    return 0 unless commits.present?
    commits['past_year_total_bot_commits'].presence || 0
  end

  def commits_this_year?
    return false unless repository.present?
    if commits.present?
      past_year_total_commits_exclude_bots > 0
    else
      return false unless repository['pushed_at'].present?
      repository['pushed_at'] > 1.year.ago 
    end
  end

  def issues_this_year?
    return false unless issue_stats.present?
    return false unless issue_stats['past_year_issues_count'].present?
    (issue_stats['past_year_issues_count'] - issue_stats['past_year_bot_issues_count']) > 0
  end

  def pull_requests_this_year?
    return false unless issue_stats.present?
    return false unless issue_stats['past_year_pull_requests_count'].present?
    (issue_stats['past_year_pull_requests_count'] - issue_stats['past_year_bot_pull_requests_count']) > 0
  end

  def archived?
    return false unless repository.present?
    repository['archived']
  end

  def active?
    return false if archived?
    commits_this_year? || issues_this_year? || pull_requests_this_year?
  end

  def fork?
    return false unless repository.present?
    repository['fork']
  end

  def download_url
    return unless repository.present?
    repository['download_url']
  end

  def archive_url(path)
    return unless download_url.present?
    "https://archives.ecosyste.ms/api/v1/archives/contents?url=#{download_url}&path=#{path}"
  end


  def readme_file_name
    return unless repository.present?
    return unless repository['metadata'].present?
    return unless repository['metadata']['files'].present?
    repository['metadata']['files']['readme']
  end

  def readme_is_markdown?
    return unless readme_file_name.present?
    readme_file_name.downcase.ends_with?('.md') || readme_file_name.downcase.ends_with?('.markdown')
  end

  def fetch_readme
    if readme_file_name.blank? || download_url.blank?
      fetch_readme_fallback
    else
      return unless download_url.present?
      response = ecosystems_api_request(archive_url(readme_file_name))
      return unless response.success?
      json = JSON.parse(response.body)

      self.readme = json['contents'].encode('UTF-8', invalid: :replace, undef: :replace, replace: '').gsub("\u0000", '')
      self.save
    end
  rescue
    puts "Error fetching readme for #{repository_url}"
    fetch_readme_fallback
  end

  def fetch_readme_fallback
    file_name = readme_file_name.presence || 'README.md'
    conn = Faraday.new(url: raw_url(file_name)) do |faraday|
      faraday.response :follow_redirects
      faraday.adapter Faraday.default_adapter
    end

    response = conn.get
    return unless response.success?
    self.readme = response.body.encode('UTF-8', invalid: :replace, undef: :replace, replace: '').gsub("\u0000", '')
    self.save
  rescue
    puts "Error fetching readme for #{repository_url}"
  end

  def readme_url
    return unless repository.present?
    "#{repository['html_url']}/blob/#{repository['default_branch']}/#{readme_file_name}"
  end

  def blob_url(path)
    return unless repository.present?
    "#{repository['html_url']}/blob/#{repository['default_branch']}/#{path}"
  end 

  def raw_url(path)
    return unless repository.present?
    "#{repository['html_url']}/raw/#{repository['default_branch']}/#{path}"
  end 

  def sync_issues
    response = ecosystems_api_request(issues_api_url)
    return unless response.success?
    issues_list_url = JSON.parse(response.body)['issues_url'] + '?per_page=1000&pull_request=false'
    # issues_list_url = issues_list_url + '&updated_after=' + last_synced_at.to_fs(:iso8601) if last_synced_at.present?

    response = ecosystems_api_request(issues_list_url)
    return unless response.success?
    
    issues_json = JSON.parse(response.body)

    # TODO pagination
    # TODO upsert (plus unique index)

    issues_json.each do |issue|
      i = issues.find_or_create_by(number: issue['number']) 
      i.assign_attributes(issue)
      i.save(touch: false)
    end
  end

  def all_funding_links
    repo_funding_links + package_funding_links + owner_funding_links + repo_owner_funding_links + readme_funding_links
  end

  def set_funding_links
    update(funding_links: clean_funding_links(all_funding_links).uniq)
  end

  def clean_funding_links(links)
    links.grep(String).filter_map do |link|
      uri = funding_uri(link)
      next unless uri
      if funding_host(uri) == 'github.com'
        login = github_sponsor_login(uri)
        next unless login && FundingSource.github_sponsors_logins.include?(login)
      end

      uri.to_s
    end
  end

  def funding_uri(link)
    value = link.to_s.strip
    value = "https://#{value}" unless value.match?(/\A[a-z][a-z0-9+.-]*:/i)
    uri = URI.parse(value)
    uri if uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo
  rescue URI::InvalidURIError
    nil
  end

  def funding_host(uri)
    uri.host.downcase.delete_prefix('www.')
  end

  def github_sponsor_login(uri)
    return unless uri && funding_host(uri) == 'github.com' && uri.port == uri.default_port
    uri.path[%r{\A/sponsors/([a-z0-9_-]+)/?\z}i, 1]&.downcase
  end

  def package_funding_links
    return [] unless packages.present?
    clean_funding_links packages.map{|pkg| pkg.dig('metadata', 'funding') }.compact.flatten.map{|f| f.is_a?(Hash) ? f['url'] : f }.flatten.compact.uniq
  end

  def repo_owner_funding_links
    return [] if repository.blank? || repository['owner_record'].blank? ||  repository['owner_record']["metadata"].blank?
    return [] unless repository['owner_record']["metadata"]['has_sponsors_listing']
    ["https://github.com/sponsors/#{repository['owner_record']['login']}"]
  end

  def owner_funding_links
    return [] if owner.blank? || owner["metadata"].blank?
    return [] unless owner["metadata"]['has_sponsors_listing']
    ["https://github.com/sponsors/#{owner['login']}"]
  end

  def repo_funding_links
    return [] if repository.blank? || repository['metadata'].blank? ||  repository['metadata']["funding"].blank?
    return [] if repository['metadata']["funding"].is_a?(String)
    repository['metadata']["funding"].map do |key,v|
      next if v.blank?
      case key
      when "github"
        Array(v).map{|username| "https://github.com/sponsors/#{username}" }
      when "tidelift"
        "https://tidelift.com/funding/github/#{v}"
      when "community_bridge"
        "https://funding.communitybridge.org/projects/#{v}"
      when "issuehunt"
        "https://issuehunt.io/r/#{v}"
      when "open_collective"
        "https://opencollective.com/#{v}"
      when "ko_fi"
        "https://ko-fi.com/#{v}"
      when "liberapay"
        "https://liberapay.com/#{v}"
      when "custom"
        Array(v)
      when "otechie"
        "https://otechie.com/#{v}"
      when "patreon"
        "https://patreon.com/#{v}"
      when "polar"
        "https://polar.sh/#{v}"
      when 'buy_me_a_coffee'
        "https://buymeacoffee.com/#{v}"
      when 'thanks_dev'
        "https://thanks.dev/#{v}"
      else
        Array(v).grep(%r{\Ahttps?://}i)
      end
    end.flatten.compact
  end

  def readme_urls
    return [] unless readme.present?
    urls = URI.extract(readme.gsub(/[\[\]]/, ' '), ['http', 'https']).uniq
    # remove trailing garbage
    urls.map{|u| u.gsub(/\:$/, '').gsub(/\*$/, '').gsub(/\.$/, '').gsub(/\,$/, '').gsub(/\*$/, '').gsub(/\)$/, '').gsub(/\)$/, '').gsub('&nbsp;','') }
  end

  def readme_domains
    readme_urls.map{|u| URI.parse(u).host rescue nil }.compact.uniq
  end

  def funding_domains
    ['opencollective.com', 'ko-fi.com', 'liberapay.com', 'patreon.com', 'otechie.com', 'issuehunt.io', 'thanks.dev',
    'communitybridge.org', 'tidelift.com', 'buymeacoffee.com', 'paypal.com', 'paypal.me','givebutter.com', 'polar.sh']
  end

  def extract_funding_domain(url)
    uri = funding_uri(url)
    return unless uri
    host = funding_host(uri)
    return "#{host}:#{uri.port}" if uri.port != uri.default_port
    return if host == 'github.com' && !github_sponsor_login(uri)
    host == 'paypal.me' ? 'paypal.com' : host
  end

  def unique_funding_domains
    funding_links.map{|u| extract_funding_domain(u) }.compact.uniq
  end

  def preferred_funding_platform
    # pick the first funding platform from unique_funding_domains, preferring opencollective.com, otherwise prefer github.com if it's there
    domains = unique_funding_domains
    %w[opencollective.com github.com].find { |domain| domains.include?(domain) } ||
      domains.find { |domain| FundingSource::APPROVED_PLATFORMS.include?(domain) } || domains.first || 'Unknown'
  end

  def link_for_preferred_platform
    platform = preferred_funding_platform
    funding_links.find { |link| extract_funding_domain(link) == platform }
  end

  def preferred_funding_link
    link = link_for_preferred_platform
    login = github_sponsor_login(funding_uri(link))
    collective = FundingSource.open_collective_github_sponsors_mapping[login] if login
    collective.present? ? "https://opencollective.com/#{collective}" : link
  end

  # preferred_funding_link can fetch the Open Collective mapping
  def stored_preferred_funding_link
    funding_source&.url || link_for_preferred_platform
  end

  def stored_preferred_funding_platform
    funding_source&.platform || preferred_funding_platform
  end

  def open_collective_match
    funding_source.url if funding_source&.platform == 'opencollective.com'
  end

  def open_collective_alternative
    return unless open_collective_match.present?
    return unless funding_links.any? { |link| github_sponsor_login(funding_uri(link)) }
    return if funding_links.include?(open_collective_match)

    open_collective_match
  end

  def readme_funding_links
    urls = readme_urls.select do |url|
      uri = funding_uri(url)
      next unless uri && !%w[.svg .png].include?(File.extname(uri.path))
      host = funding_host(uri)
      funding_domains.any? { |domain| host == domain || host.end_with?(".#{domain}") } || github_sponsor_login(uri)
    end
    # remove anchors
    urls = urls.map{|u| u.gsub(/#.*$/, '') }.uniq
    # remove sponsor/9/website from Open Source Collective urls
    urls = urls.map{|u| u.gsub(/\/sponsor\/\d+\/website$/, '') }.uniq
    # remove backer/9/website from Open Source Collective urls
    urls = urls.map{|u| u.gsub(/\/backer\/\d+\/website$/, '') }.uniq
  end

  def funding_source_id
    return nil unless preferred_funding_link.present?
    # find or create funding source 
    @find_or_create_funding_source ||= find_or_create_funding_source.try(:id)
  end

  def find_or_create_funding_source
    if preferred_funding_link.present?
      set_funding_source(preferred_funding_link)
    else
      self.update(funding_source_id: nil)
    end
  end

  def set_funding_source(url)
    source = FundingSource.find_or_initialize_by(url: url.strip.chomp).tap do |fs|
      fs.platform = extract_funding_domain(url)
      fs.save
    end
    self.update(funding_source_id: source.id) if source.persisted?
    source
  end

  def owner_html_url
    return unless owner.present?
    owner['html_url']
  end

  def search_for_collective
    return if funding_source.present?
    oc_url = "https://opencollective.ecosyste.ms/api/v1/projects/lookup"
    response = ecosystems_api_request(oc_url, url: url)
    return unless response.success?

    json = JSON.parse(response.body)

    if json.present?
      collective_url = json['collective']['html_url']
      set_funding_source(collective_url)
    end
  end

  def owner_email
    return nil unless owner.present?
    owner['email']
  end

  def maintainer_emails
    return [] unless packages.present?
    packages.map{|p| p['maintainers'] }.flatten.map{|m| m['email'] }.compact.uniq
  end

  def committers_without_bots
    return [] unless commits.present?
    return [] unless commits['committers'].present?
    commits['committers'].reject{|c| c['name'].downcase.include?('bot') || c['name'] == "github-actions" }
  end

  def top_committers
    return [] unless commits.present?
    c = committers_without_bots.sort_by{|c| c['count'] }.reverse
    # reject invalid emails or github no-reply emails or email with no @
    c = c.reject{|c| c['email'].blank? || c['email'].include?('noreply') || !c['email'].include?('@') || c['email'].include?('@localhost') }
    c.first(3)
  end

  def committer_emails
    top_committers.map{|c| c['email'] }.compact.uniq
  end

  def contact_candidates
    host = URI.parse(repository_url).host&.downcase
    candidates = []
    candidates << { email: owner_email, source: 'owner', login: owner['login'], identity_host: host } if owner.present?
    Array(packages).each do |package|
      Array(package['maintainers']).each do |maintainer|
        candidates << { email: maintainer['email'], source: 'package_maintainer', login: maintainer['login'],
                        identity_host: package.dig('registry', 'name'), package: package['name'] }
      end
    end
    Array(commits&.dig('committers')).each do |committer|
      next if committer['name'].to_s.match?(/\[bot\]/i) || committer['login'].to_s.match?(/\[bot\]\z/i)
      next if [committer['name'], committer['login']].include?('github-actions')

      candidates << { email: committer['email'], source: 'committer', login: committer['login'], identity_host: host }
    end
    candidates.filter_map do |candidate|
      email = candidate[:email].to_s.strip
      next unless email.match?(URI::MailTo::EMAIL_REGEXP)
      next if email.match?(/noreply|no-reply|@localhost\z/i)

      candidate.merge(email: email)
    end.uniq
  end

  # A link on an unapproved platform can't be paid, so the invite goes to the repository's contact.
  def contact_recipient_url
    (funding_source.url.presence if funding_source&.approved?) || repository_url
  end

  def github_contact_login(recipient_url)
    uri = URI.parse(recipient_url.to_s)
    return unless uri.is_a?(URI::HTTP) && uri.host&.casecmp?('github.com')

    parts = uri.path.split('/').reject(&:empty?)
    return parts.first.downcase if parts.length == 1
    parts.last.downcase if parts.length == 2 && parts.first.casecmp?('sponsors')
  rescue URI::InvalidURIError
    nil
  end

  def contact_recipient_key(recipient_url)
    login = github_contact_login(recipient_url)
    return "github.com/#{login}" if login

    uri = URI.parse(recipient_url.to_s).normalize
    uri.path = uri.path.sub(%r{/+\z}, '')
    uri.path = uri.path.downcase if uri.host&.casecmp?('github.com')
    uri.to_s
  end

  def contact_email(recipient_url: contact_recipient_url)
    recipient_key = contact_recipient_key(recipient_url)
    if confirmed_contact_email.present? && contact_recipient_key(confirmed_contact_recipient) == recipient_key
      return confirmed_contact_email
    end

    candidates = contact_candidates
    login = github_contact_login(recipient_url)
    if login
      candidates = candidates.select { |candidate| candidate[:identity_host] == 'github.com' && candidate[:source] != 'package_maintainer' && candidate[:login].to_s.casecmp?(login) }
    elsif recipient_key == contact_recipient_key(repository_url)
      owners = candidates.select { |candidate| candidate[:source] == 'owner' }
      candidates = owners if owners.any?
    else
      return nil
    end

    emails = candidates.map { |candidate| candidate[:email] }.uniq(&:downcase)
    emails.first if emails.one?
  rescue URI::InvalidURIError
    nil
  end

  def confirm_contact_email!(email, recipient_url: contact_recipient_url)
    update!(confirmed_contact_email: email.to_s.strip, confirmed_contact_recipient: contact_recipient_key(recipient_url))
  end

  def funding_data
    return nil unless repository.present? && repository['metadata'].present?
    funding = repository['metadata']['funding']
    return nil unless funding.present?
    
    funding.is_a?(Hash) ? funding : nil
  end

  def total_funded
    return self[:total_amount_cents] if has_attribute?(:total_amount_cents)

    project_allocations.funded.sum(:amount_cents)
  end
end

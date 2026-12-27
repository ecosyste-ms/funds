namespace :projects do
  task sync_least_recent: :environment do
    Project.sync_least_recently_synced
  end

  task sync_projects_with_allocations: :environment do
    Project.sync_projects_with_allocations
  end

  desc 'remove unused fields from stored packages and repository data'
  task trim_stored_json: :environment do
    Project.trim_stored_json
  end

  task set_funding_links: :environment do
    Project.find_each(&:set_funding_links)
  end
end
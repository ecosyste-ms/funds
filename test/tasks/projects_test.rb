require 'test_helper'
require 'rake'

class ProjectsTaskTest < ActiveSupport::TestCase
  test 'nightly sync enqueues each allocated project once' do
    project = create(:project)
    create_list(:project_allocation, 2, project: project)
    other = create(:project_allocation).project
    create(:project)

    Rails.application.load_tasks unless Rake::Task.task_defined?('projects:sync_projects_with_allocations')
    task = Rake::Task['projects:sync_projects_with_allocations']
    task.reenable
    assert_no_queries_match(/"projects"\.(?:\*|"packages")/) do
      SidekiqUniqueJobs.use_config(enabled: false) { task.invoke }
    end

    assert_equal [project.id, other.id].sort, SyncProjectWorker.jobs.map { |job| job['args'].first }.sort
  ensure
    SyncProjectWorker.clear
  end
end

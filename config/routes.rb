require 'sidekiq_unique_jobs/web'
require 'sidekiq/web'

Sidekiq::Web.use Rack::Auth::Basic do |username, password|
  ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(username), ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_USERNAME"])) &
    ActiveSupport::SecurityUtils.secure_compare(::Digest::SHA256.hexdigest(password), ::Digest::SHA256.hexdigest(ENV["SIDEKIQ_PASSWORD"]))
end if Rails.env.production?

Rails.application.routes.draw do
  mount Rswag::Ui::Engine => '/docs'
  mount Rswag::Api::Engine => '/docs'
  mount Sidekiq::Web => "/sidekiq"
  mount PgHero::Engine, at: "pghero"

  namespace :api, :defaults => {:format => :json} do
    namespace :v1 do
      resources :funds, only: [:show], param: :slug do
        collection do
          get :search
        end
        resources :projects, only: [:index]
        resources :funders, only: [:index]
        get "allocations(/:month_year)", to: "allocations#index", as: :allocations
      end
      get 'projects/lookup', to: 'projects#lookup'
    end
  end

  namespace :admin do
    resources :invitations, only: [:index]
    resources :allocations, only: [:index] do
      collection do
        get :github_sponsors
        get :github_sponsors_history
        get 'github_sponsors/:date', action: :github_sponsors, as: :github_sponsors_dated, constraints: { date: /\d{4}-\d{2}-\d{2}/ }
      end
    end
    resources :events, only: [:index]
  end

  resources :funds, only: [:index, :show] do
    collection do
      get :search
      get :all
    end
    member do
      get :transactions
      get :donate
      get :funders
      post :setup
    end
    resources :allocations, only: [:show, :index] do |allocations|
      member do
        get :export
        get :export_github_sponsors
      end
    end
    resources :projects, only: [:index]
  end

  resource :invitation do
    member do
      post :accept
      post :reject
    end
  end

  resources :funding_sources, only: [:index, :show]

  resources :projects, only: [:show]

  get '/about', to: 'pages#about'
  get '/faq', to: 'pages#faq'
  get '/privacy', to: 'pages#privacy'
  get '/overview', to: 'pages#overview'
  get '/terms', to: 'pages#terms'

  post '/webhooks', to: 'webhooks#receive', as: :webhooks

  get '/404', to: 'errors#not_found'
  get '/422', to: 'errors#unprocessable'
  get '/500', to: 'errors#internal'
  get '/403', to: 'errors#forbidden'
  get '/401', to: 'errors#unauthorized'
  get '/400', to: 'errors#bad_request'
  get '/409', to: 'errors#conflict'
  get '/503', to: 'errors#service_unavailable'
  get '/429', to: 'errors#too_many_requests'

  root "funds#index"
end

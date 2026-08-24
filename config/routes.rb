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
      get "search", to: "search#index"
      resources :dependencies, only: [:index]

      resources :versions, only: [] do
        collection do
          get :lookup
        end
      end

      resources :purls, only: [] do
        collection do
          get :lookup
          post :bulk_lookup
        end
      end

      resources :artifacts, only: [:show] do
        collection do
          get :lookup
        end
      end

      resources :keywords, only: [:index, :show], constraints: { id: /.*/ }, defaults: { format: :json }

      resources :critical, only: [:index] do
        collection do
          get :sole_maintainers, to: 'critical#sole_maintainers'
          get :maintainers, to: 'critical#maintainers'
        end
      end

      resources :packages do
        collection do
          get :critical, to: 'packages#critical'
          get :lookup, to: 'packages#lookup'
          get :ping, to: 'packages#ping_all'
          post :bulk_ping, to: 'packages#bulk_ping'
          post :bulk_lookup, to: 'packages#bulk_lookup'
          get 'critical/sole-maintainers', to: 'packages#critical_sole_maintainers'
        end
      end

      resources :registries, constraints: { id: /[^\/]+/  }, only: [:index, :show] do
        resources :maintainers, only: [:index, :show], constraints: { id: /.*/ } do
          member do
            get :packages
          end
        end

        resources :namespaces, only: [:index, :show], constraints: { id: /.*/ } do
          member do
            get :packages
          end
        end

        get "package_tags/:package_id", to: "tags#index", as: :package_tags, constraints: { package_id: /.*/ }

        resources :packages, constraints: { id: /.*/ }, only: [:index, :show] do
          resources :versions, only: [:index, :show], constraints: { id: /.*/ } do
            resources :artifacts, only: [:index]
            member do
              get :codemeta, to: 'versions#codemeta'
            end
          end
          member do
            get :dependent_packages, to: 'packages#dependent_packages'
            get :dependent_package_kinds, to: 'packages#dependent_package_kinds'
            get :related_packages, to: 'packages#related_packages'
            get :ping, to: 'packages#ping'
            get :version_numbers, to: 'versions#version_numbers'
            get :codemeta, to: 'packages#codemeta'
            get :latest_version, to: 'packages#latest_version'
          end
        end

        member do
          get :versions, to: 'versions#recent'
          get :package_names, to: 'packages#names', as: :package_names
          get :lookup, to: 'packages#lookup'
        end
      end
    end
  end

  get :top, to: 'top#index'
  get 'top/:ecosystem', to: 'top#ecosystem', as: :top_ecosystem

  resources :ecosystems, only: [:index, :show], constraints: { id: /.*/ }

  resources :registries, constraints: { id: /[^\/]+/  }, only: [:index, :show], :defaults => {:format => :html} do
    resources :maintainers, only: [:index, :show], constraints: { id: /.*/ } do
      member do
        get :namespaces, to: 'maintainers#namespaces'
      end
    end
    resources :namespaces, only: [:index, :show], constraints: { id: /.*/ } do
      member do
        get :maintainers, to: 'namespaces#maintainers'
      end
    end

    resources :packages, constraints: { id: /.*/ }, only: [:index, :show] do 
      resources :versions, only: [:index, :show], constraints: { id: /.*/ }
      collection do
        get :recent_versions_data, to: 'packages#recent_versions_data'
      end
      member do
        get :dependent_packages, to: 'packages#dependent_packages'
        get :maintainers, to: 'packages#maintainers'
        get :related_packages, to: 'packages#related_packages'
        get :advisories, to: 'packages#advisories'
      end
    end

    member do
      get :versions, to: 'versions#recent'
      get :keywords, to: 'registries#keywords', as: :keywords
      get 'keywords/:keyword', to: 'registries#keyword', as: :keyword, constraints: { keyword: /.*/ }, defaults: { format: :html }
    end

    collection do
      get :status, to: 'registries#status'
    end
  end

  get 'search', to: 'search#index'
  get 'packages/lookup', to: 'packages#lookup'

  resources :keywords, only: [:index, :show], constraints: { id: /.*/ }, defaults: { format: :html }

  get :critical, to: 'critical#index'
  get 'critical/scatter', to: 'critical#scatter', as: :critical_registry_scatter
  get 'critical/sole-maintainers', to: 'critical#sole_maintainers', as: :critical_sole_maintainers
  get 'critical/maintainers', to: 'critical#maintainers', as: :critical_maintainers
  

  get :funding, to: 'funding#index'
  get 'funding/platforms', to: 'funding#platforms'
  get 'funding/:id', to: 'funding#show', as: :funding_registry, constraints: { id: /[^\/]+/  }

  get :growth, to: 'growth#index'
  get 'growth/export', to: 'growth#export', as: :growth_export, defaults: { format: :csv }
  get 'growth/:id', to: 'growth#show', as: :growth_registry, constraints: { id: /[^\/]+/  }
  get 'growth/:id/export', to: 'growth#export', as: :growth_registry_export, defaults: { format: :csv }, constraints: { id: /[^\/]+/  }

  get :underproduction, to: 'underproduction#index'
  get 'underproduction/:id', to: 'underproduction#show', as: :underproduction_registry, constraints: { id: /[^\/]+/  }

  get :infrastructure, to: 'infrastructure#index'
  
  get :unseen, to: 'unseen#index'
  get 'unseen/:ecosystem', to: 'unseen#ecosystem', as: :unseen_ecosystem

  get :recent_versions_data, to: 'home#recent_versions_data'

  resources :exports, only: [:index], path: 'open-data'

  get '/404', to: 'errors#not_found'
  get '/422', to: 'errors#unprocessable'
  get '/500', to: 'errors#internal'

  root "home#index"
end

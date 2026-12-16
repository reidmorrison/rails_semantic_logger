source "https://rubygems.org"

gemspec

gem "appraisal"
gem "puma"

gem "active_model_serializers"
gem "amazing_print"
gem "delayed_job"
# Required by the Delayed Job tests only: it defines its job model, an Active Record model, as it loads,
# which would load Active Record before the application has initialized.
gem "delayed_job_active_record", require: false
gem "minitest"
gem "minitest-rails"
# The MongoDB Ruby driver, whose command log and metrics are tested without a MongoDB server.
gem "mongo"
gem "rake"
gem "simplecov", require: false
gem "solargraph", require: false, platform: :ruby

gem "rails", "~> 8.1.0"
gem "sidekiq"
gem "solid_queue", "~> 1.4"
gem "sqlite3"

gem "rubocop"
gem "rubocop-minitest"
gem "rubocop-rake"

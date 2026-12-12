# Setup bundler to avoid having to run bundle exec all the time.
require "rubygems"
require "bundler/setup"

require "rake/testtask"
require_relative "lib/rails_semantic_logger/version"

desc "Build the gem"
task :gem do
  sh "gem build rails_semantic_logger.gemspec"
end

# The gem packs the files in the working tree, so refuse to build it from uncommitted changes.
desc "Check that the files the gem packs have no uncommitted changes"
task :clean_tree do
  changes = `git status --porcelain -- lib LICENSE.txt Rakefile README.md rails_semantic_logger.gemspec`
  abort "Commit or remove these changes first, as the gem would include them:\n#{changes}" unless changes.empty?
end

# Each step stops the release when it fails, so that a gem that did not build or was not pushed is
# never tagged, and only the new tag is pushed. When the tag fails after the gem was pushed, tag and
# push it by hand rather than run this task again.
desc "Build and publish the gem, and tag the release"
task publish: %i[clean_tree gem] do
  sh "gem push rails_semantic_logger-#{RailsSemanticLogger::VERSION}.gem"
  sh "git tag -a v#{RailsSemanticLogger::VERSION} -m 'Tagging #{RailsSemanticLogger::VERSION}'"
  sh "git push origin v#{RailsSemanticLogger::VERSION}"
  rm "rails_semantic_logger-#{RailsSemanticLogger::VERSION}.gem"
end

Rake::TestTask.new(:test) do |t|
  t.pattern = "test/**/*_test.rb"
  t.verbose = true
  t.warning = false
end

require "rubocop/rake_task"
RuboCop::RakeTask.new

# By default lint once, then run tests against every released Rails version. Rails edge is
# left out because it tracks rails/rails main; run it with `appraisal rails_edge rake test`.
if ENV["APPRAISAL_INITIALIZED"]
  task default: :test
else
  require "appraisal"

  desc "Run the tests against every released Rails version (all appraisals except rails_edge)"
  task :released do
    Appraisal::AppraisalFile.each do |appraisal|
      next if appraisal.name == "rails_edge"

      sh "bundle exec appraisal #{appraisal.name} rake test"
    end
  end

  task default: %i[rubocop released]
end

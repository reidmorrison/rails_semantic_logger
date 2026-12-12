$LOAD_PATH.push File.expand_path("lib", __dir__)

# Maintain your gem's version:
require "rails_semantic_logger/version"

# Describe your gem and declare its dependencies:
Gem::Specification.new do |s|
  s.name                  = "rails_semantic_logger"
  s.version               = RailsSemanticLogger::VERSION
  s.platform              = Gem::Platform::RUBY
  s.authors               = ["Reid Morrison"]
  s.homepage              = "https://logger.reidmorrison.com"
  s.summary               = "High-performance, asynchronous structured logging and metrics for Rails."
  s.description           = <<~TEXT.tr("\n", " ").strip
    Replaces the Rails logger, and the log subscribers of Rails' components, with Semantic Logger,
    so that Rails, the application and many common gems log a message with a structured payload
    instead of text, ready for JSON, OTLP or any other Semantic Logger appender. It also records
    Rails' metrics, named after OpenTelemetry's semantic conventions, for Semantic Logger's metric
    appenders.
  TEXT
  s.files                 = Dir["lib/**/*", "LICENSE.txt", "Rakefile", "README.md"]
  s.license               = "Apache-2.0"
  s.required_ruby_version = ">= 3.2"
  s.add_dependency "rack"
  s.add_dependency "railties", ">= 7.2"
  # Any v6, its prereleases included, which "~> 6.0" leaves out. "~> 6.0.0.beta1" would leave out 6.1.
  # Change it to "~> 6.0" for the release of 6.0.0.
  s.add_dependency "semantic_logger", "~> 6.0.beta1"
  s.metadata = {
    "bug_tracker_uri"       => "https://github.com/reidmorrison/rails_semantic_logger/issues",
    "documentation_uri"     => "https://logger.reidmorrison.com/rails",
    "source_code_uri"       => "https://github.com/reidmorrison/rails_semantic_logger/tree/v#{RailsSemanticLogger::VERSION}",
    "changelog_uri"         => "https://github.com/reidmorrison/rails_semantic_logger/blob/main/CHANGELOG.md",
    "rubygems_mfa_required" => "true"
  }
end

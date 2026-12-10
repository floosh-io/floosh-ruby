# frozen_string_literal: true

require_relative "lib/floosh/version"

Gem::Specification.new do |s|
  s.name = "floosh"
  s.version = Floosh::VERSION
  s.summary = "Floosh API client: Meta and TikTok ads through one key, every write through Floosh's write guard."
  s.authors = ["Floosh"]
  s.homepage = "https://floosh.io/docs/sdks"
  s.license = "MIT"
  s.required_ruby_version = ">= 3.0"
  s.files = Dir["lib/**/*.rb"] + ["README.md"]
  s.require_paths = ["lib"]
  s.metadata = { "homepage_uri" => "https://floosh.io/docs/sdks", "source_code_uri" => "https://github.com/floosh-io/floosh-ruby" }
end

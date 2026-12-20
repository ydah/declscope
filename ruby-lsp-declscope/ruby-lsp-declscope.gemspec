# frozen_string_literal: true

require_relative "lib/ruby_lsp/declscope/version"

Gem::Specification.new do |spec|
  spec.name = "ruby-lsp-declscope"
  spec.version = RubyLsp::Declscope::VERSION
  spec.authors = ["Yudai Takada"]
  spec.email = ["t.yudai92@gmail.com"]
  spec.summary = "Ruby LSP add-on that shows declscope scopes and uses on hover"
  spec.homepage = "https://github.com/ydah/declscope/tree/master/ruby-lsp-declscope"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata["source_code_uri"] = "https://github.com/ydah/declscope"
  spec.metadata["rubygems_mfa_required"] = "true"
  spec.files = Dir["lib/**/*.rb", "README.md", "LICENSE.txt", "CHANGELOG.md"]
  spec.require_paths = ["lib"]
  spec.add_dependency "declscope", "~> 0.1.0"
  spec.add_dependency "ruby-lsp", "~> 0.26.11"
end

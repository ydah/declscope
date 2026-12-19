# frozen_string_literal: true

require_relative "lib/declscope/version"

Gem::Specification.new do |spec|
  spec.name = "declscope"
  spec.version = Declscope::VERSION
  spec.authors = ["Yudai Takada"]
  spec.email = ["t.yudai92@gmail.com"]
  spec.summary = "Check namespace boundaries between Ruby files with Prism"
  spec.homepage = "https://github.com/ydah/declscope"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["lib/**/*.rb", "exe/declscope", "skills/**/*.*", "README.md", "LICENSE.txt", "CHANGELOG.md"]
  spec.bindir = "exe"
  spec.executables = ["declscope"]
  spec.add_dependency "prism", ">= 1.7", "< 3"
  spec.add_dependency "skill_embed", "~> 0.1.0"
end

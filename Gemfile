source "https://rubygems.org"

gemspec
gem "minitest", "~> 6.1"
gem "rake", ">= 13.0"
gem "mcp", "~> 1.14"
case (version = ENV.fetch("PRISM_VERSION", nil))
when "main" then gem "prism", git: "https://github.com/ruby/prism.git", branch: "main"
when String then gem "prism", version
end

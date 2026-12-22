source "https://rubygems.org"

gemspec
gem "minitest", "~> 5.25"
gem "rake", ">= 13.0"
gem "mcp", "~> 1.14"
case (version = ENV.fetch("PRISM_VERSION", nil))
when "main" then gem "prism", git: "https://github.com/ruby/prism.git", branch: "main"
when String then gem "prism", version
end
# Not on rubygems.org yet.
gem "skill_embed", git: "https://github.com/ydah/skill_embed.git", ref: "de54c9db88681925dcecd99ec8545fd031546c0e"

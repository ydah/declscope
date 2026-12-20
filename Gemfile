source "https://rubygems.org"

gemspec
gem "minitest", "~> 5.25"
gem "rake", ">= 13.0"
gem "mcp", "~> 1.14"
gem "prism", ENV["PRISM_VERSION"] if ENV["PRISM_VERSION"]
gem "skill_embed", git: "https://github.com/ydah/skill_embed.git", ref: ENV["CI_SKILL_EMBED_REF"] if ENV["CI_SKILL_EMBED_REF"]

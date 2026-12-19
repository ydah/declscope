# skill_embed

Ship agent skills with a Ruby command. Include each `skills/<name>/SKILL.md` and its resources in the gemspec. Call the installer before parsing the command's other arguments.

```ruby
require "skill_embed"

skills = SkillEmbed::SkillSet.from_dir(File.expand_path("../skills", __dir__))
installer = SkillEmbed::Installer.new(skills, tool_name: "examplelint", version: "0.1.0")
status = installer.intercept(ARGV)
exit status if status
```

Use a stable, unique tool name. A full install removes unmodified skills that this tool previously installed and no longer ships. A named install limits changes to the selected skills. Edited or foreign skills require `--force`. Try `--dry-run` first.

```sh
examplelint skill list
examplelint skill install --agent codex,claude-code --dry-run
examplelint skill install --scope user --agent codex
examplelint skill uninstall --dir ./custom/skills example-skill
```

Project installs use the nearest `.agents` or `.claude` directory up to the repository root. With no markers they use the repository root, or the working directory outside a repository. Agent detection defaults to all agents if none are found. Use `skill help` to see the available agents.

The manifest and digest format follow [go-skill-embed](https://github.com/mpyw/go-skill-embed/tree/9b14cbff102e). Run `ruby test/test_skill_embed.rb` to check compatibility.

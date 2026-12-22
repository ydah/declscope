# declscope for Ruby

declscope checks which Ruby files depend on each other's private declarations.
It reads the project with Prism and never loads your application unless you ask it to.

```ruby
# app/models/base.rb
class Base
  private def persist
    true
  end
end

# app/models/user.rb
class User < Base
  def save
    persist
  end
end
```

Ruby allows the call. declscope reports it at the declaration and points to the caller.

```text
app/models/base.rb:2:15: method Base#persist is private to namespace "base", but is used from namespace "user" (needs shared(descendants))
app/models/user.rb:3:5: 	used here, in namespace "user"
```

If the crossing is intended, write it down above the declaration. Ruby's own
visibility stays as it is.

```ruby
class Base
  # declscope:shared(descendants) -- subclasses save through this
  private def persist
    true
  end
end
```

Otherwise, move the helper to the file that uses it.

## Installation

declscope needs Ruby 3.3 or newer. It is not on RubyGems yet, so take it and
[skill_embed](https://github.com/ydah/skill_embed) from GitHub.

```ruby
group :development do
  gem "declscope", git: "https://github.com/ydah/declscope.git", require: false
  gem "skill_embed", git: "https://github.com/ydah/skill_embed.git", require: false
end
```

## Quick start

```sh
bundle exec declscope survey       # Summarize the project
bundle exec declscope              # Report crossings
bundle exec declscope --fix --diff # Preview the directives that would allow them
bundle exec declscope --fix        # Write them
```

In an existing project, record today's findings and report only new ones.

```sh
bundle exec declscope baseline
```

Or skip the baseline and check only the lines a branch changes.

```sh
bundle exec declscope --since origin/main
```

## Scopes

Each file is a namespace, named after the file. A private declaration belongs
to its file unless a directive shares it.

| Directive | Who else may use the declaration |
| --- | --- |
| `# declscope:shared(descendants)` | Subclasses and classes that include the mixin |
| `# declscope:shared(ancestors)` | Superclasses and included mixins |
| `# declscope:shared(test)` | Test files |
| `# declscope:shared(billing)` | The file `billing.rb` in the same directory |
| `# declscope:shared` | Every file |

Principals combine, as in `shared(test, descendants)`. `--fix` inserts the
narrowest scope that admits every use. [Usage](docs/usage.md) has the exact rules.

## Documentation

- [Usage](docs/usage.md): commands, output formats, directives, baselines and the Ruby API
- [Configuration](docs/configuration.md): rules, filters, naming and knowledge packs for Rails, RSpec and others
- [Editors and agents](docs/editors-and-agents.md): language server, MCP server, hooks and the shared server
- [Runtime evidence](docs/runtime-evidence.md): what a loaded application and its tests add to the syntax
- [Stability](docs/stability.md): what stays compatible
- [Measurements](docs/measurements.md): accuracy and speed on public code bases

## Development

```sh
bundle install
bundle exec rake
bundle exec exe/declscope --config .declscope-strict.yaml lib
```

[Development](docs/development.md) covers checks against public code bases and releases.

## Acknowledgements

declscope for Ruby is a port of [declscope](https://github.com/mpyw/declscope),
a linter for Go by [mpyw](https://github.com/mpyw). The idea of file-level
private scopes, the directives, the rules and much of the command line come from
it. The [port ledger](docs/upstream.md) names the version this port follows and
what differs.

## License

MIT. See [LICENSE.txt](LICENSE.txt).

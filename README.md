# declscope for Ruby

declscope checks which Ruby files depend on each other's private declarations.
It uses Prism to read the project without loading your application.
The design follows [mpyw/declscope](https://github.com/mpyw/declscope/tree/f2e29c2ca729).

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
app/models/base.rb:2:15: method Base#persist is private to namespace "base", but is used from namespace "user"
app/models/user.rb:3:5:  used here, in namespace "user"
```

To share the method intentionally, put `# declscope:shared` immediately above
`private def persist`. This leaves Ruby visibility intact. To keep the helper
local, move it to the caller's file or move the caller into the same namespace.

## Run from a checkout

Use Ruby 3.3 or newer. Add `gem "declscope", require: false` to your
application's development dependencies. The gem depends on
[skill_embed](https://github.com/ydah/skill_embed). Before publication,
take both from GitHub.

```ruby
gem "declscope", git: "https://github.com/ydah/declscope.git", require: false
gem "skill_embed", git: "https://github.com/ydah/skill_embed.git", require: false
```

```sh
bundle install
bundle exec declscope survey
bundle exec declscope inspect app/models
bundle exec declscope --format json app/models
bundle exec declscope --fix --diff app/models
bundle exec declscope --fix app/models
```

The nearest enclosing directory with a Gemfile or gems.rb is the project root.
Without one, the working directory is the root. Paths limit the reports.
The index includes callers elsewhere in the project. A rename may edit those files too.
Review the preview and run the project's tests after applying changes.
The Go executable and Ruby executable share a name. Use Bundler to select this one.

| Command or option | Behavior |
| --- | --- |
| `--format FORMAT` | Print `text`, `json`, `github` annotations, `sarif` 2.1.0, `gitlab` Code Quality or `rdjson` for reviewdog |
| `--since REV` | Report only findings whose declaration or use is on a line changed since a git revision, including untracked files |
| `--no-test` | Skip test files during resolution |
| `--config PATH` | Use one YAML file in place of configuration discovery |
| `--fix` | Apply edits after rechecking the proposed changes in memory |
| `--fix --diff` | Print a unified diff without changing files |
| `survey [paths]` | Summarize packages, enabled rules, crossings and suppressions. Use `--allow-errors` to list and skip packages with syntax errors |
| `inspect DIR` | Show namespace edges and declarations in one directory. Both reports accept `--format json` or `--format markdown` |
| `shrink` | Suggest public methods to review for private visibility. Never edits code |
| `baseline [paths]` | Regenerate baseline files for the selected packages |
| `check FILES` | Report findings at the files or reached from them. Use after editing files |
| `explain PATH:LINE[:COL]` | Show how a use resolves and why it is admitted, or a declaration's scope and uses |
| `contract FILE` | Summarize a file's private declarations, who uses them and what it borrows |
| `map MODULE` | Print a Mermaid flowchart of private uses between the files around a module |
| `snapshot`, `doctor`, `trace merge` | Record and check runtime evidence. See below |
| `server` | Keep the project in memory. Later commands in the project run on it and reread only changed files. Set `DECLSCOPE_SERVER=0` to bypass it |
| `skill install --agent codex` | Install the Ruby authoring and adoption skills. Preview with `--dry-run` |

JSON output is `{"version": 1, "findings": [...]}`. A finding about a declaration also
carries `declaration`, `scope`, `needs` and `evidence`. [docs/output.schema.json](docs/output.schema.json)
describes version 1, which only gains optional properties.

Exit statuses are 0 for success, 1 for a read or parse failure, 2 for usage
or configuration errors, and 3 for findings remaining after any requested fixes.
Survey and inspect succeed regardless of finding counts.

## Namespaces and directives

A directory is a package. Each file gets a namespace from its snake_case stem.
A test such as `spec/models/user_spec.rb` looks for `models/user.rb` under
`app`, `lib`, then the root. Put `# declscope:namespace ../user` at the top of
`models/user/authentication.rb` to join `models/user.rb`. Use
`# declscope:core` for a package's unnamed namespace, exempt from naming checks.

Place a directive on the declaration line or in the preceding comment group.
A blank line between a header group and the first statement gives it file scope.
The nearest directive wins, from declaration through enclosing class or module
bodies to the file. Reopening a class starts a new body.

```ruby
# declscope:shared(test) -- used by fixtures
private def token = @token

# declscope:ignore boundary,qualify -- legacy mixin contract
private def normalize(value) = value.strip
```

`private` permits the same namespace, `shared(test)` also permits tests,
and `shared` permits any caller. A bare ignore covers every analyzer rule.
To suppress a shrink candidate, name `overpublic` explicitly.

A scope can also list the principals that may use a declaration. Separate them with commas.

| Principal | Admits uses from |
| --- | --- |
| `test` | Test files |
| `descendants` | Modules whose ancestors include the declaring module: subclasses and classes that include a mixin. Also a mixin that only such classes include, unless `ancestors` covers it |
| `ancestors` | The reverse: superclasses, included mixins. For a mixin, also what every class that includes it descends from |
| a namespace | That namespace. Write a namespace in another directory as a relative path, such as `../billing/invoice` |

```ruby
class ApplicationController
  private

  # declscope:shared(descendants) -- before_action in each controller
  def require_user!
    redirect_to login_path unless current_user
  end
end

module User::Authentication
  # declscope:shared(billing) -- also builds the billing address
  private def normalize(value) = value.to_s.strip
end
```

A boundary fix inserts the narrowest scope that admits every use. It prefers
`test`, then `descendants`, then `ancestors`, then namespace names. A scope
that would need more than `rules.scopes.max_names` names becomes `shared`.
Surplus reports a principal that no use needs.

## Configuration

Read .declscope.yaml or .declscope.yml from the project root down to each
file's directory. A closer setting wins. Vocabulary merges by namespace.
Every nonempty only list must match and an omit match anywhere excludes the file.
Filter patterns are relative to their configuration file.

```yaml
defaults:
  private_methods: private
  instance_variables: private
  private_constants: private
rules:
  boundary: on
  surplus: strict
  unused: strict
  scopes:
    max_names: 3
    fix_scope: narrowest
  naming:
    qualify: never
    public: false
    mixins: false
    fix: false
    vocabulary: {}
filter:
  only: []
  omit: []
tests:
  patterns: ["**/*_test.rb", "**/*_spec.rb", "**/test_*.rb"]
  roots:
    spec: [app, lib, "."]
    test: [app, lib, "."]
uses:
  callbacks: []
internal: []
compat: none
```

- **boundary** reports references outside the allowed scope. Its fix inserts
  a sharing directive only when the default determined the scope.
- **surplus** checks whether sharing is wider than observed use. Loose mode
  checks a whole directive. Strict mode also checks individual declarations.
- **unused** reports ineffective ignores and redundant scopes. Strict mode
  can remove redundant scopes under the current settings. Both surplus and
  unused accept `off`, `loose` and `strict`.
- **scopes** controls the scope a boundary fix inserts. Set `fix_scope: shared`
  to insert only `shared(test)` or `shared`.
- **compat** `declscope` rejects principal lists and inserts only the three
  scopes the Go version understands.
- **qualify** checks whether names carry their namespace. Choose `always`
  or `ondemand` (multiple namespaces). Rename fixes require `fix: true`.
- **directive** and **filter** report invalid directives and a nested only
  list cancelled by an outer one.

The index models inheritance, mixins, self calls and super. Knowledge packs
describe what frameworks add: hooks the runtime calls by name, blocks that
change self, macros whose symbols name methods and methods that macros generate.
declscope bundles the `ruby`, `activesupport`, `rails`, `rspec` and `minitest` packs.
Add custom positional symbol macros to uses.callbacks.

```yaml
packs:
  enable: [] # packs shipped by locked gems
  disable: [] # bundled packs
```

A gem in Gemfile.lock can ship packs under `lib/declscope/packs/`. They load only
when named under `packs.enable`. The pack API is experimental.

```ruby
Declscope::Pack.define("workflow", version: 1) do
  applies_to gem: "workflow", versions: ">= 2"
  hooks :on_transition
  block :configure, self_is: :includer_body
  macro :step, uses: { positional: true, keywords: %i[if unless] }
  macro :expose, defines: { names: :positional, private_if: :private }
end
```

declscope warns when the locked gem falls outside the pack's versions.
Runtime-generated methods, arbitrary receivers and code outside the project
can hide references. Possible references inhibit narrowing and renames.
When any gemspec is present, shrink checks only directories listed under
`internal` relative to the configuration file. Treat its suggestions as
review candidates, especially for framework entry points.

## Adopt incrementally

Run `bundle exec declscope baseline` to record current boundary, surplus, qualify
and overpublic findings. Pass `--no-shrink` to omit the last group.
An explicit `baseline` setting names a path relative to its config. Otherwise
declscope looks up .declscope-baseline.yaml from each directory.
Use `-o PATH` for one output file. Regeneration replaces the file.
Use `--merge` to preserve entries for packages outside the run. Entries track
package, rule, namespace and declaration, so moving code between lines is safe.
Ignores take precedence. A recorded name blocks automatic renaming.

## Runtime evidence

Syntax cannot show metaprogramming, mixins added at load time or `send` with a
computed name. Two opt-in layers add what the running program shows.

`bundle exec declscope snapshot` loads the application in a child process and
records each project module's ancestors and methods in
`tmp/declscope/snapshot.json`. It requires `config/environment.rb` in the test
environment unless `snapshot.require` lists files, and gives up after
`snapshot.timeout` seconds. The application's code runs, so run it explicitly,
for example in CI. Rails applications should do so: on Active Support and
Active Model, 97% of the chains read from syntax match the runtime ones. Analysis then uses the runtime ancestor chains and
visibility, and adds methods such as those `define_method` creates in a loop.
Renames become possible below gem ancestors when no ancestor defines the new name.

```yaml
snapshot:
  require: [] # default: config/environment.rb
  eager_load: true
  timeout: 300
```

To record private method calls that cross files during tests, add two lines to
the test helper before loading the application, run the tests, then merge the
per-process records into `tmp/declscope/trace.json`.

```ruby
require "declscope/trace"
Declscope::Trace.start(output: "tmp/declscope/trace")
```

```sh
bundle exec declscope trace merge
```

Observed calls add uses but never remove them. A use seen only at runtime is
reported with `observed` evidence and never drives a rename. Records about a
file that changed since, or about a module whose ancestor's file changed, are
ignored. `bundle exec declscope doctor` lists where the syntax and the snapshot
disagree. Add `--packs` to compare knowledge pack claims with runtime visibility.

## Editors and agents

`bundle exec declscope lsp` is a language server over stdio. It publishes
diagnostics for unsaved buffers, offers the narrowest scope and `shared` as
quick fixes, explains a use or declaration on hover and lists cross-file uses as
references. Point any LSP client at the command with the project as its root.
With Ruby LSP, the [ruby-lsp-declscope](https://github.com/ydah/declscope/tree/master/ruby-lsp-declscope) add-on shows the
same hover.

`bundle exec declscope mcp` serves five read-only MCP tools over stdio:
`scope_of`, `can_use`, `uses_of`, `check` and `contract`. `check` returns
proposed directive edits as a diff instead of writing files. Add
`gem "mcp", "~> 1.14"` to the Gemfile first. For example, register it with
Claude Code.

```sh
claude mcp add declscope -- bundle exec declscope mcp
```

To report crossings right after an agent edits a file, run `check` from a
post-edit hook. This Claude Code hook in `.claude/settings.json` returns the
findings to the agent through exit status 2.

```json
{
  "hooks": {
    "PostToolUse": [{
      "matcher": "Edit|Write",
      "hooks": [{
        "type": "command",
        "command": "f=$(jq -r '.tool_input.file_path'); case \"$f\" in *.rb) bundle exec declscope check \"$f\" >&2 || exit 2;; esac"
      }]
    }]
  }
}
```

Start `bundle exec declscope server` in the project to keep these checks fast.
Editors, MCP tools and commands then share it, and unsaved buffers stay with
their editor. Large projects are read with up to four processes. Set
`DECLSCOPE_WORKERS` to change that.
`declscope skill install` also installs a skill for resolving reports.

## Ruby API

`Declscope.analyze` reads the project on disk without applying fixes. It uses the
same project discovery as the CLI. Pass `root:` to analyze a specific directory.

```ruby
require "declscope"

result = Declscope.analyze(root: Dir.pwd)
result.findings.each do |path, findings|
  findings.each do |finding|
    puts "#{path}:#{finding.line}:#{finding.column}: [#{finding.rule}] #{finding.message}"
  end
end
```

Both `result.sources` (source text) and `result.findings` (diagnostics) use
absolute paths as keys. Lines and byte columns start at one. A finding's
`edit` is either nil or a verified directive insertion or deletion in that file.
Replace the zero-based byte range `edit.start...edit.finish` with `edit.text`
only if the file still matches the analyzed source. Renames stay in the CLI.
Use `result.checksum` to invalidate cached results when project inputs change.

## Development

```sh
bundle install
bundle exec rake
bundle exec exe/declscope --config .declscope-strict.yaml lib
gem build declscope.gemspec
```

To check a change against public code bases, fetch them and compare
`corpus/results` afterwards. `corpus/sample.rb` prints random findings to judge.

```sh
ruby corpus/fetch.rb tmp/corpora rubocop mastodon
bundle exec ruby corpus/run.rb tmp/corpora rubocop mastodon
```

The release workflow expects RubyGems Trusted Publishing for
`ydah/declscope`, workflow `release.yml`, environment `rubygems` and a tag
matching `vX.Y.Z`. Publish skill_embed first, then declscope, then the plugin.

See [what stays stable](docs/stability.md), the [port ledger](docs/upstream.md) and [measurements](docs/measurements.md).
MIT licensed. See [LICENSE.txt](LICENSE.txt).

# Usage

## Project and paths

The nearest enclosing directory with a Gemfile or gems.rb in the same git repository is the project root.
Without one, the working directory is the root. Paths limit the reports.
Directories and files without read permission and sources whose path is not in UTF-8 are left out,
with a message on standard error.
The index includes callers elsewhere in the project. A rename may edit those files too.
Review the preview and run the project's tests after applying changes.
The Go executable and Ruby executable share a name. Use Bundler to select this one.

## Commands and options

| Command or option | Behavior |
| --- | --- |
| `--format FORMAT` | Print `text`, `json`, `github` annotations, `sarif` 2.1.0, `gitlab` Code Quality or `rdjson` for reviewdog |
| `--since REV` | Report only findings whose declaration or use is on a line changed since a git revision, or since the current branch left it, and those that the changes brought about elsewhere. Untracked files count |
| `--no-test` | Skip test files during resolution |
| `--config PATH` | Use one YAML file in place of configuration discovery |
| `--fix` | Apply edits after rechecking the proposed changes in memory. With `dead`, delete unused methods and variables |
| `--fix --diff` | Print a unified diff that `git apply` accepts, without changing files |
| `--allow-errors` | Leave out files with syntax errors. `survey` leaves out their packages and lists them. `rename` and `baseline` need every file and refuse it |
| `survey [paths]` | Summarize packages, enabled rules, crossings, the scopes that these need, suppressions, and macros to list in [`uses.callbacks`](configuration.md#knowledge-packs) |
| `inspect DIR` | Show namespace edges and declarations in one directory. Both reports accept `--format json` or `--format markdown` |
| `shrink` | Suggest public methods to review for private visibility: those that only their own class or module is seen to call. Never edits code |
| `dead [paths]` | List private declarations that nothing refers to or reads. `--fix` deletes methods and variables among them. See [unused code](#unused-code) |
| `baseline [paths]` | Regenerate baseline files for the selected packages |
| `check FILES` | Report findings at the files or reached from them. Use after editing files |
| `explain PATH:LINE[:COL]` | Show how a use resolves and why it is admitted, or a declaration's scope and uses. Also takes a declaration as findings name it, such as `User#token` |
| `contract FILE` | Summarize a file's private declarations, who uses them and what it borrows |
| `map MODULE` | Print a Mermaid flowchart of private uses between the files around a module |
| `rename PATH:LINE[:COL] NAME` | Rename a private declaration and every use of it. Also takes a declaration by name. Refuses when a reference could be missed or the name would clash, and warns when an ancestor or a module in the installed gems and standard library has the name, or is not installed. With `--force`, rename in spite of references that syntax cannot resolve and list where they may be. Preview with `--diff` |
| `snapshot`, `doctor`, `trace merge` | Record and check runtime evidence. See [runtime evidence](runtime-evidence.md) |
| `server` | Keep the project in memory. Later commands in the project run on it and reread only changed files. Set `DECLSCOPE_SERVER=0` to bypass it |
| `skill install --agent codex` | Install the Ruby authoring and adoption skills. Preview with `--dry-run` |

## Output and exit status

JSON output is `{"version": 1, "findings": [...]}`. A finding about a declaration also
carries `declaration`, `scope`, `needs` and `evidence`. [output.schema.json](output.schema.json)
describes version 1, which only gains optional properties.

With `--since`, `github`, `sarif`, `gitlab` and `rdjson` place a finding at the use that changed if its
declaration did not, since reviews show only changed lines.

`--since` says nothing about files that git ignores or that a submodule does not track. A full check covers them,
and the findings that a changed configuration brings about in code that did not change.

Text output has one line for each file that uses the declaration, with the lines of further uses
at its end. It ends with the number of findings, on standard error. JSON lists every use in full.

Exit statuses are 0 for success, 1 for a read or parse failure, 2 for usage
or configuration errors, and 3 for findings remaining after any requested fixes.
Survey and inspect succeed regardless of finding counts.

## Pull requests

GitHub Actions checks out the merge of a pull request, whose first parent is the target branch.
This reports what the pull request changes as annotations, and fetches no more history than that.

```yaml
on: pull_request
permissions:
  contents: read
jobs:
  declscope:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 2
          persist-credentials: false
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: "3.4"
          bundler-cache: true
      - run: bundle exec declscope --since HEAD^ --format github
```

## Unused code

`dead` lists private methods and constants that nothing refers to, those that only such code
refers to, and instance and class variables that are assigned but never read. Not listed are:

- names that occur in a string, a native extension or an installed gem
- methods that a gem defines at the top level in `lib`
- methods with `# :doc:` on the line of `def`

`dead --fix` deletes methods with the comments above them, and the assignments of variables.
Preview it with `dead --fix --diff`. Run it again for what only the deleted code used.
It leaves the following and says why:

- constants
- a method that shares a line with other code, or that defines another method or a constant
- a method below a call that may be about it, such as `sig { void }`, or that `private :name` names
- a variable if an assignment stores more than a literal or another variable, is what a method
  returns, or has a comment above
- variables in files that mention `FFI` or `Fiddle`, as native code may need the object

With `--since REV`, `dead` lists and deletes only what the changes since then left without a use or
added without one. In a pull request, `dead --since HEAD^ --format github` does so as in the
workflow [above](#pull-requests).

It cannot see code that reads every variable of an object, as `Marshal` and `to_json` do.
In a project with a Gemfile or a gemspec, `--fix` needs the `Gemfile.lock`.

## Namespaces and directives

A directory is a package. Each file gets a namespace from its snake_case stem.
A test such as `spec/models/user_spec.rb` looks for `models/user.rb` under
`app`, `lib`, then the root. A test in `core/spec` looks in `core`, and
`test/cache_test.rb` of a gem finds `lib/my_gem/cache.rb` if only one directory
of `lib` has it. Put `# declscope:namespace ../user` at the top of
`models/user/authentication.rb` to join `models/user.rb`. Use
`# declscope:core` for a package's unnamed namespace, exempt from naming checks.

Place a directive on the declaration line or in the preceding comment group.
A blank line between a header group and the first statement gives it file scope.
The nearest directive wins, from declaration through enclosing class or module
bodies to the file. Reopening a class starts a new body.
A directive on a class also covers its body. To share only a private class, put the
directive on the `private_constant` that names it in the same file. If that call is in
another file, the namespace of that file may use the constant too.
Likewise, a file that defines the same method itself uses its own definition, and
so does a test that sets the same instance variable as another test.

Executables without an extension, such as `bin/setup`, are read if their first line names Ruby.
Each is a program of its own: two of them may define the same class.

A method at the top level of a Rakefile counts as used only in Rakefiles, one in a test
directory only in tests, and one in a script only below the same top directory. Those in `lib`,
`app`, `config` or the root count everywhere.

```ruby
# declscope:shared(test) -- used by fixtures
private def token = @token

# declscope:ignore boundary,qualify -- legacy mixin contract
private def normalize(value) = value.strip
```

`private` permits the same namespace, `shared(test)` also permits tests,
and `shared` permits any caller. A bare ignore covers every analyzer rule.
To suppress a candidate of `shrink` or `dead`, name `overpublic` or `unreferenced` explicitly.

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

## Baselines

Run `bundle exec declscope baseline` to record current boundary, surplus, qualify
and overpublic findings. Pass `--no-shrink` to omit the last group.
An explicit `baseline` setting names a path relative to its config. Otherwise
declscope looks up .declscope-baseline.yaml from each directory.
Use `-o PATH` for one output file. Regeneration replaces the file.
Use `--merge` to preserve entries for files outside the run. Use `--prune` to
drop entries that no longer apply without recording new findings. Entries track
package, rule, namespace and declaration, so moving code between lines is safe.
Ignores take precedence. A recorded name blocks automatic renaming.
After `rename`, record the baseline again if it lists the old name.
Code in an unrelated class may build a name at run time, as in `send("hel#{x}")`. `rename` therefore
asks for `--force` when nothing refers to a method or constant, and lists such code. It does not look
for it when there are other uses.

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

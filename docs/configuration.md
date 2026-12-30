# Configuration

Read .declscope.yaml or .declscope.yml from the project root down to each
file's directory. A closer setting wins. Vocabulary merges by namespace.
Every nonempty only list must match and an omit match anywhere excludes the file.
Filter patterns are relative to their configuration file. `db/` names a directory,
`schema.rb` a file in any directory, and `{app,lib}/**` both directories.

Without a filter, these files are checked: `.rb`, `.rake`, `.ru`, `.gemspec`, `.jbuilder`, `.thor`,
`Gemfile`, `Rakefile` and executables without an extension whose first line names Ruby.
Hidden directories, `tmp`, `node_modules`, symbolic links and files whose header says
`DO NOT EDIT`, `DO NOT MODIFY` or `automatically generated` are left out, and so is
`vendor` except below `app`.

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
  patterns: ["**/*_test.rb", "**/*_spec.rb", "test_*.rb", "**/{test,tests,spec}/**/test_*.rb"]
  roots:
    spec: [app, lib, "."]
    test: [app, lib, "."]
uses:
  callbacks: []
  blocks: []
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

## Defaults

`defaults` gives the scope of private declarations without a directive: `private`, `shared`
or relations in parentheses. A team that is fine with calls between a class and its
subclasses or mixins can admit them everywhere and keep the rest:

```yaml
defaults:
  private_methods: shared(descendants, ancestors)
  instance_variables: shared(descendants, ancestors)
```

`declscope survey` counts what the current findings need. `# declscope:private` still
closes a single declaration.

Tests often share helpers. A second file, `test/.declscope.yaml` or `spec/.declscope.yaml`,
admits every use of what is declared below that directory and leaves the rest as it is:

```yaml
defaults:
  private_methods: shared
  instance_variables: shared
  private_constants: shared
```

## Test roots

A test shares the namespace of the file it is about. `tests.roots` says where to look
for that file, by the directory of the test, at the root or inside another directory.
The mapping replaces the default one, so repeat the entries to keep:

```yaml
tests:
  roots:
    spec/enterprise: [enterprise/app, enterprise/lib]
    spec: [app, lib, "."]
```

## Knowledge packs

The index models inheritance, mixins, self calls and super. Knowledge packs
describe what frameworks add: hooks the runtime calls by name, blocks that
change self, macros whose symbols name methods and methods that macros generate.
declscope bundles the `ruby`, `activesupport`, `rails`, `rspec` and `minitest` packs.
Add custom positional symbol macros to uses.callbacks, also those called in blocks of the class body.
Add macros whose block and lambdas run on an instance, such as `expose :name, if: -> { shown? }`,
to uses.blocks. `declscope survey` lists macros that seem to belong there.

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
  block(/\Aon_/, self_is: :instance)
  macro :step, uses: { positional: true, keywords: %i[if unless] }
  macro :expose, defines: { names: :positional, private_if: :private }
  derive(/\Arun_(\w+)\z/, to: '\1!') # run_deploy calls deploy!
end
```

declscope warns when the locked gem falls outside the pack's versions.

## Limits

Runtime-generated methods, arbitrary receivers and code outside the project
can hide references. Possible references inhibit narrowing and renames.
In a directory with a gemspec, and below it, shrink checks only directories
listed under `internal` relative to the configuration file. Treat its
suggestions as review candidates, especially for framework entry points.

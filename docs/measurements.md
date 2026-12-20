# Measurements

Measured on 2026-12-19 on arm64 macOS with Ruby 3.4.13 and Prism 2.1.0.
Each tree was copied into a separate temporary root. No application dependencies
were installed and no application code was loaded.

| Tree | Ruby files analyzed | Private methods | Used from another file | Instance variables used from another file | Discovery and parse | Index, resolution and rules |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [Mastodon app and lib](https://github.com/mastodon/mastodon/tree/404178eb7d9a) | 1,376 | 3,184 | 210 | 60 | 0.236 s | 0.435 s |
| [Rails activerecord/lib](https://github.com/rails/rails/tree/9fd9f601e0e2/activerecord/lib) | 422 | 2,089 | 275 | 53 | 0.141 s | 0.213 s |

Times are single wall-clock samples in one process. Project construction includes
reading templates and other supported file types. Analysis used the .rb subset,
with baseline and fix generation disabled. The second interval includes index
construction, which the design prototype timed with parsing.

Count each declaration once when any resolved use is in a different file.
The prototype counted 186 cross-file private methods in Mastodon and 166 in
Active Record. Of the new totals, 11 and 77 respectively have only super calls
across files. Seven Mastodon methods have only symbol references across files.
These categories explain part of the difference. The prototype also omitted
concern blocks. The exact contribution of each change is unknown.
Active Record supplies 423 .rb files. The generated-file check excluded
`lib/active_record/connection_adapters/postgresql/oid/well_known_values.rb`.

To reproduce, copy the directories above into two roots, then run the following
in `bundle exec ruby -Ilib -rdeclscope` with each root as an argument.

```ruby
ARGV.each do |root|
  clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  start = clock.call
  project = Declscope::Project.new(root:)
  files = project.sources.select { |file| file.path.end_with?(".rb") }
  parsed = clock.call
  analysis = Declscope::Analysis.new(project, sources: files, baseline: false, fixes: false)
  finished = clock.call
  methods = analysis.sites.select { |s| s.decl.kind == :method && s.decl.visibility == :private }
  crosses = ->(s) { s.uses.any? { |u| u.file != s.file } }
  variables = analysis.sites.select { |s| s.decl.kind == :ivar }
  p [root, files.size, methods.size, methods.count(&crosses), variables.count(&crosses),
     parsed - start, finished - parsed]
end
```

On a separate copy of the entire Mastodon checkout, baseline generation recorded
487 entries including shrink candidates. Both ordinary analysis and shrink
returned an empty JSON array immediately afterwards.

On the app and lib copy alone, ordinary analysis found 270 crossings with no
baseline. One CLI invocation with `--fix` followed by a fresh JSON analysis
reduced that count to zero. This checks convergence. Runtime output comparisons
use the executable test fixtures, since the corpus applications are never run.

## Speed after the enhancement work

Measured on 2026-12-20 on arm64 macOS with Ruby 3.4.9 and Prism 2.1.0, on the
Mastodon app and lib copy above (1,388 sources). The machine's load average was
22 to 26 throughout, so treat the times as upper bounds. Each figure is the
minimum of ten runs unless stated.

| Step | Time |
| --- | ---: |
| Cold project construction (walk, read, parse, bind, collect) | 0.36 s to 0.46 s over three runs |
| Cold index, resolution and rules | 0.64 s to 0.81 s over three runs |
| Workspace project after editing one file | 0.12 s |
| Index replayed from facts after editing one file | 0.18 s |
| Index, resolution and rules after editing one file | 0.34 s |
| `check FILE --format json` through `declscope server`, including fix verification | 0.90 s to 1.06 s |

The 200 ms target for one changed file is not met on this machine. Index
construction and rule checks still run over the whole project.

Two planned speedups did not pay off and were removed. Marshal-loading all
parsed sources took 0.40 s against 0.33 s to parse, bind and collect them again,
so neither a disk cache nor forked parsers that send sources back can beat
parsing in one process. Raw Prism parsing took 0.24 s of that.

## Relation scope expressiveness

Measured on 2026-12-20 with Ruby 4.0.10. For each private declaration with a
use from another file, the narrowest scope was computed with no limit on names.
Mastodon is the app and lib copy above. The Rails libraries are taken from
rails/rails at 9fd9f601e0e294d4d09c333e6e7837a037f10867.

| Corpus | Crossing declarations | One relation | Two relations | One name | Two or more names |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mastodon `app/` and `lib/` | 270 | 257 (95.2%) | 2 | 11 | 0 (0.0%) |
| `activerecord/lib` | 328 | 201 (61.3%) | 4 | 94 | 29 (8.8%) |
| `actionpack/lib` | 41 | 24 (58.5%) | 0 | 17 | 0 (0.0%) |
| `activesupport/lib` | 80 | 65 (81.3%) | 2 | 13 | 0 (0.0%) |
| `activemodel/lib` | 21 | 18 (85.7%) | 0 | 2 | 1 (4.8%) |

Active Record misses the 5% target. Most of its two-name cases are adapter
modules, such as `PostgreSQL::SchemaStatements`, that call private methods of
the abstract module, such as `SchemaStatements`. The two modules are siblings:
neither chain contains the other, although every class that includes the
adapter module descends from the abstract one. Treating a module as a
descendant when every class that includes it descends from the owner brings
Active Record to 1 name and 0 two-name declarations, and Mastodon to 8 and 0.
That rule is not adopted, because `descendants` is defined by chains.

## Agreement with the runtime structure

Measured on 2026-12-20 with Ruby 4.0.10 by `declscope snapshot` and
`declscope doctor` on the Rails libraries above, each loaded with
`active_support/all` and eager loading. Chains are compared over project
modules, up to `Object`, leaving out core classes the project only reopens.

| Corpus | Modules compared | Chains that agree | Method disagreements |
| --- | ---: | ---: | ---: |
| `activesupport/lib` | 210 | 199 (94.8%) | 162 |
| `activemodel/lib` | 41 | 40 (97.6%) | 6 |

Both are below 99%, so Rails applications should build the snapshot in CI. In
Active Support, 8 of the 11 remaining chains get
`ToJsonWithActiveSupportEncoder`, which a loop prepends to core classes, and the
rest are standard library classes. Most method disagreements are methods that
`class_attribute`, `singleton_class.attr_accessor` and similar calls define, and
`module_function` methods that are private at runtime. Doctor found one analyzer
error, now fixed: a mixin inside a concern's `included` block was attached to
the concern instead of to each class that includes it.

## Trace overhead

Measured on 2026-12-20 with Ruby 4.0.10 on the Active Model test suite at the
Rails commit above (1,255 tests, leaving out the secure password tests that
need `argon2`), six interleaved runs each, under a load average near 20.

| Recording | Wall time |
| --- | ---: |
| None | 2.21 s to 2.83 s |
| One `:call` hook for every method, filtered in Ruby | 3.79 s to 4.67 s |
| One hook per project method with `enable(target:)`, turned off at the first call of a public method | 2.14 s to 2.63 s |

Both recorders found the same 947 calls. `declscope/trace` uses the per-method
hooks. Methods made by `attr_reader` and similar calls cannot be a hook target,
so they are left to the syntax.

## Editors

Checked on 2026-12-21 with `declscope lsp` from a checkout, scripted through
each editor's built-in client on a three-file project.

| Editor | Position encoding | Diagnostics | Code actions | Edit applied to an unsaved buffer | Hover | References |
| --- | --- | --- | --- | --- | --- | --- |
| Neovim 0.13.0, `vim.lsp` | utf-8 | Published | Narrowest scope, then `shared` | Diagnostics cleared | Explains the use | Listed |
| Emacs 31.1, Eglot | utf-16 | Shown by Flymake | Same | Diagnostics cleared | Same | Listed |

Hover and references landed on the right column after multibyte text in both.
The check found one bug, now fixed: references on a line that both declares a
method and uses another took the declaration even with the cursor on the use.

## Report accuracy

Sampled on 2026-12-21: 30 boundary findings from each corpus, drawn with a fixed
seed, each checked by reading the declaration, its visibility and the use.

| Corpus | Correct | Wrong |
| --- | ---: | ---: |
| Mastodon `app/` and `lib/` | 29 | 1 |
| `activerecord/lib` | 30 | 0 |

That is 59 of 60 (98%). The wrong one reads an instance variable across two
files that define the same class, `Paperclip::LazyThumbnail`, as alternatives:
only one of them is ever loaded.

On Active Model, the trace recorded during its tests confirmed 7 of the 21
static boundary findings and contradicted none. It also showed 26 crossings
that the syntax misses. Most are calls from a base class to a private method
that a subclass overrides, such as `Type::Value#cast` calling `cast_value`:
static resolution stops at the base class's own definition.

## Speed at 50,000 files

Measured on 2026-12-21 with Ruby 4.0.10 on 50,504 parsable Ruby files: the
installed gems of Ruby 4.0.10, some of Ruby 3.4.9, Mastodon and the Rails
libraries above. 47,388 files remained after the default exclusions. The load
average was 10 to 13.

| Step | Time |
| --- | ---: |
| Cold project construction | 60.5 s |
| Cold index, resolution and rules (49,574 findings) | 29.7 s |
| Workspace project, nothing changed | 6.9 s |
| Workspace project after editing one file | 8.3 s |
| Index, resolution and rules after editing one file | 24.5 s |
| `declscope --format json`, end to end | 186 s, 8.6 GB peak RSS |

Neither target is met: 60 seconds cold and 5 seconds with a warm cache. Before
the narrowest scope was computed lazily, index, resolution and rules took 80 to
93 seconds. Parsing takes a fifth of project construction, reading files an
eighth and recording uses a tenth. Warm runs still rebuild the index and check
every declaration.

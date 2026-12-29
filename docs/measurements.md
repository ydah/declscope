# Measurements

## Targets

| Goal | Target | Measured |
| --- | --- | --- |
| Reports are correct | 95% of a sample | 253 of 260 (97%), judged by a coding agent. A person has yet to confirm it |
| Ancestor chains match Ruby | 99% | 95.8% over 99 gems, where 79 agree in every chain. Rails applications should build the snapshot in CI |
| Private code that `dead` lists is unused | none wrong | 58 of 58 and later 33 of 33 in GitLab, judged by a coding agent. In ten more code bases 4 of 64 were wrong, which is fixed. Then 26 of 26 in ten others |
| Crossings that need two or more names | at most 5% per code base | 0% to 4.8% |
| Public methods that `shrink` lists can be private | none wrong | 1,085 of 1,086 in RuboCop, Puppet, RDoc, Active Record, Active Support and ten gems, by their tests |
| Whole Mastodon `app/` and `lib/`, cold | 2 s | 0.8 s |
| The same after editing one file, through the server | 200 ms | 78 ms median, 90 ms at most |
| 50,000 files, cold, four processes | 60 s | 26 s for 60,736 files |
| 50,000 files, cached, unchanged | 5 s | 0.7 s to 1.1 s |
| Code bases a baseline clears without configuration | 3 | 13 of 13 |
| Fixes that break or do not settle | 0 | 0 in 13 code bases |

Sections below give the conditions. Those dated 2026-12-23 ran on arm64 macOS
with 12 cores and Ruby 4.0.10, under a load average of 3 to 8.

## First port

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

## Code bases

Checked on 2026-12-29 with `corpus/run.rb` on the commits in
[corpora.yml](https://github.com/ydah/declscope/blob/master/corpus/corpora.yml), without configuration. A nightly
job repeats this. "All fixes" adds strict surplus and unused checks and renames
with `qualify: always`. Passes are the runs of `--fix` until nothing is left to
fix.

| Code base | Files | Crossings | Fixed | Fixed with all fixes | Passes | Invalid files | After a baseline |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| GitLab free edition | 31,355 | 2,653 | 2,653 | 3,102 | 1 | 0 | 0 |
| Discourse | 13,531 | 604 | 604 | 1,268 | 1 | 0 | 0 |
| Rails | 3,611 | 1,069 | 1,069 | 1,777 | 1 | 0 | 0 |
| Mastodon | 3,411 | 264 | 264 | 356 | 1 | 0 | 0 |
| RuboCop | 1,816 | 368 | 368 | 422 | 1 | 0 | 0 |
| Puma | 258 | 95 | 95 | 218 | 1 | 0 | 0 |
| Jekyll | 191 | 13 | 13 | 53 | 1 | 0 | 0 |

On 2026-12-25 the same held for Homebrew, fastlane, Vagrant, Chatwoot, Redmine and
Sidekiq: all 1,088 crossings were fixed in one pass, with no invalid file, and a
baseline cleared them.

RuboCop's own suite passed before the fixes, after the default fixes and after
all fixes: 38,573 examples each time. Active Support and Active Model load with
the same output after all fixes.

The first run found that one fix that did not settle made declscope drop every
fix, so none applied to Rails or Discourse. Now only the files a new finding
names keep their code. What did not settle was a directive above a `delegate`
call, a principal for a file whose name starts with a digit, `shared(test)`
suggested inside a test file, and one line that declares two things. All four
are fixed. What remains are directives on a private constant's class, which
also reach the declarations inside it.

`--since` was compared with full analyses over 128 consecutive commits: 60 of
RuboCop, 50 of Mastodon and 18 of Discourse. It reported all 16 crossings the
commits added, and one that was there before on a line a commit changed. Over another 95 steps of
four to twelve commits each in RuboCop, Mastodon, Chatwoot and Homebrew, it reported all 268 findings that they
brought about.

## Speed

Measured on 2026-12-24, the edit on GitLab on 2026-12-25. "Edit" is one changed file in a process that has the
project in memory, with fixes verified.

| Project | Cold, fixes verified | Unchanged | Edit, median |
| --- | ---: | ---: | ---: |
| Mastodon `app/` and `lib/` | 0.8 s | 26 ms | 39 ms |
| GitLab | 25 s | 0.7 s to 1.1 s | 0.9 s |

`declscope check FILE --format json` through `declscope server`, from process
start to exit, took 78 ms after an edit on Mastodon at the median of ten and
90 ms at most. Starting Ruby alone takes 37 ms of that. `declscope --format json`
on GitLab took 26 s with a peak of 2.2 GB in the main process.

On 2026-12-29 the language server stopped looking at every file when a client that watches files saves,
opens or closes one. On Discourse a save took 125 ms before and none since, opening a file 14 ms instead
of 130 ms, and closing it 29 ms instead of 140 ms, at the median of 15 files.

Fixes are verified only for `--fix` and for the `json` and `rdjson` formats, which tell whether a
finding has one. On 2026-12-25 a run with text output took 3.5 s on Rails, 4.8 s on Discourse and
0.9 s on Mastodon. With verification it took 5.1 s, 5.5 s and 1.1 s.

`declscope dead` also reads the installed gems of the lockfile and the standard library. On
2026-12-25 a run took 3.4 s of CPU time on Mastodon, where that is 10,478 files, and 0.3 s
on the racc gem. Before each file was searched only for the names in question, it took 10.2 s and 0.9 s.
On 2026-12-26 four processes began to share this work. Beyond an ordinary analysis, `dead` then took 0.6 s
instead of 1.0 s on Mastodon and 2.1 s instead of 3.4 s on Discourse.

All processes together took at most 0.7 GB of memory for a report on Discourse on 2026-12-29 and 1.1 GB
for `dead`, which took up to 1.8 GB before the main process collected its garbage first.

On 2026-12-23, reading and parsing Discourse took 5.3 s with one process, 3.7 s with two, 2.6 s
with four and 1.9 s with eight.

On 2026-12-28 a run with text output on GitLab, then 60,830 files, took 57 s of CPU time in all
processes together. It had grown from 54 s to 61 s in three days, mostly by searching every block of
the packs for each call and by building the paths where the file of a test may be.

The server is the only cache. On GitLab, a file with everything read from the
sources would be 144 MB and take 6.5 s to load, against 11 s to read them again
with four processes. With the index and the rules, which need the whole project,
that leaves about 17 s, too far from 5 s to be worth keeping such a file valid.

## Relation scope expressiveness

Measured on 2026-12-23. For each private declaration with a use from another
file, the narrowest scope was computed with no limit on names.

| Code | Crossing declarations | One relation | Two relations | One name | Two or more names |
| --- | ---: | ---: | ---: | ---: | ---: |
| Mastodon `app/` and `lib/` | 270 | 259 | 3 | 8 | 0 (0.0%) |
| Rails `activerecord/lib` | 327 | 315 | 12 | 0 | 0 (0.0%) |
| Rails `activesupport/lib` | 80 | 77 | 2 | 1 | 0 (0.0%) |
| Rails `actionpack/lib` | 42 | 42 | 0 | 0 | 0 (0.0%) |
| Rails `activemodel/lib` | 21 | 18 | 0 | 2 | 1 (4.8%) |
| Discourse `app/` | 88 | 87 | 1 | 0 | 0 (0.0%) |
| Discourse `lib/` | 230 | 225 | 1 | 4 | 0 (0.0%) |
| GitLab `app/` | 1,742 | 1,680 | 27 | 28 | 7 (0.4%) |
| GitLab `lib/` | 775 | 762 | 10 | 3 | 0 (0.0%) |
| RuboCop `lib/` | 366 | 360 | 2 | 4 | 0 (0.0%) |

With relations decided by ancestor chains alone, Active Record needed two or
more names for 29 declarations (8.8%). Most were adapter modules, such as
`PostgreSQL::SchemaStatements`, that call private methods of the abstract module.
Neither chain contains the other, although every class that includes the adapter
module descends from the abstract one. Mixins that no chain relates now follow
the classes that include them.

## Agreement with the runtime structure

Measured on 2026-12-23 by `declscope snapshot` and `declscope doctor` with every
loadable file of each library loaded. Chains are compared over project modules,
up to `Object`, leaving out core classes the project only reopens.

| Library | Modules compared | Chains that agree | Method disagreements |
| --- | ---: | ---: | ---: |
| Active Support | 123 | 119 (96.7%) | 107 |
| Active Model | 126 | 122 (96.8%) | 13 |

Both are below 99%, so Rails applications should build the snapshot in CI. Two
of the remaining eight chains, `Date` and `DateTime`, depend on the order in
which files load. Two more differ in where a mixin that `Object` and its
subclasses share appears. Three include `Type.new(...)` with a subclass of
`Module`, and one leaves out a mixin on a condition in an `included` hook.
Most method
disagreements are methods that `class_attribute`, `singleton_class.attr_accessor`
and similar calls define, and `module_function` methods that are private at runtime.

A concern that includes another leaves it to the class that includes both.
Doctor counts such a chain as agreeing.

The same comparison on installed gems, with every file under `lib/` that loads:

| Gems | Modules compared | Chains that agree |
| --- | ---: | ---: |
| Faraday, I18n, IRB, Mustermann, Prism, Rack, RDoc, Reline, RSpec (core, expectations, mocks), RuboCop AST, RuboCop Rails, Sinatra, Thor, YARD | 1,085 | 1,085 (100%) |
| RuboCop | 1,068 | 1,066 (99.8%) |
| Pry | 154 | 153 (99.4%) |
| Ruby LSP | 190 | 188 (98.9%) |
| Active Record | 242 | 236 (97.5%) |
| Action Pack | 385 | 375 (97.4%) |
| Active Support | 78 | 74 (94.9%) |
| Sidekiq | 36 | 34 (94.4%) |
| Haml | 62 | 58 (93.5%) |
| Capybara | 147 | 124 (84.4%) |

Capybara differs in where a module that its Minitest support adds appears, and
in a module that its RSpec matchers include only when RSpec is loaded.

On 2026-12-27 a wider set of 99 gems, each loaded by its main file alone, had
7,338 modules. In 7,027 of them (95.8%) the chains agree, and so does every chain
of 79 gems. Unparser (121) and RSS (101) make up most of the 311 others, because
they create mixins and classes while they load. In 51 chains declscope has a
module that Ruby lacks, often from a file that the main file does not load.

### Visibility

Checked on 2026-12-26 with 567 installed gems that load by their name. Of the 118,135 methods that Ruby
has in named modules and declscope finds in the source, 1,655 differ in visibility. All but 90 are the
private copies that `module_function` makes, which declscope takes for the public method. Of the 90, 86
are defined by `define_method` in a loop or by a gem's own `internal def`.

## Unused declarations

Checked on 2026-12-23 by reading each declaration that `declscope dead` lists
and searching the tree for its name. The gems above had their dependencies
installed. The applications did not.

| Code | Listed | Unused |
| --- | ---: | ---: |
| GitLab | 23 | 23 |
| Discourse | 9 | 9 |
| Rails | 3 | 3 |
| Jekyll | 2 | 2 |
| RuboCop | 1 | 1 |
| Mastodon and Puma | 0 | 0 |
| Chatwoot, fastlane and Homebrew | 11 | 11 |
| Redmine, Sidekiq and Vagrant | 0 | 0 |
| Gems above, without the one in the RuboCop row | 9 | 9 |

Nine in GitLab are writers of an `attr_accessor` that is only read.

On 2026-12-25 the latest installed version of 719 gems, 25,684 files, was analyzed one
gem at a time, without a lockfile. None failed, and 4,893 of 4,897 crossings got a
fix. `dead` listed 210 declarations, checked only by searching each gem for the name.
That search found a task of `bake` and two methods of Virtus that `instance_eval`
brings together, all of them in use. Tasks of `bake` are no longer listed.

On 2026-12-26 `dead` also began to list what only unused code refers to. In 304 code bases
that added 25 declarations to 208. A search for each name found no other use.

Variables that are assigned but never read came the same day: 306 in those code bases,
all checked against the places that read a variable of the same name. One in GitLab is in
use, in a module that `prepend_mod` puts before the class that reads it.

Fourteen of them, in Brakeman, RDoc and YARD, were then deleted from copies. The reports of
Brakeman on Mastodon and Discourse and the pages that the other two made of RDoc stayed the same.

On 2026-12-29 `dead --fix` ran on copies of the latest installed version of 697 gems, with the gems
they depend on. It deleted 905 lines from 244 files of 125 gems. Every file still parsed, a second run found
nothing more to delete, and the 117 gems that load by their name still loaded. Their tests did not run.

On 2026-12-28 `dead` listed 33 declarations in GitLab, where only Ruby files, templates and C
sources were checked out. All were unused by reading the source and searching those files for
the name.

## Renames

Checked on 2026-12-24 on copies of each code base. In each copy, `Analysis#rename` gave
private declarations another name one after another: 2,500 drawn at random from `lib/`
of RuboCop, and all of them in the Rails components. The tests then ran on the result.

| Copy | Renamed | Refused | Tests that ran | New failures |
| --- | ---: | ---: | ---: | ---: |
| RuboCop, first | 1,931 | 569 | 28,174 | 0 |
| RuboCop, second | 1,999 | 501 | 28,174 | 0 |
| Active Record, on SQLite | 878 | 2,514 | 10,523 | 0 |
| Active Model and Active Support | 652 | 1,259 | 8,004 | 2 |
| Ten gems: Faraday, I18n, IRB, Kramdown, Mustache, Rack, RDoc, Reline, Rouge, Thor | 967 | 1,454 | 12,438 | 0 |

The two failures come from a variable that `as_json` reads through `instance_variables`,
which syntax does not show. The last two rows leave out 57 and 156 renames that come with a
warning about code outside the project. One of them, of a variable that `Logger` also uses,
breaks 17 tests.

Tests that fail without any rename are not counted. The RuboCop examples leave out the
lint cops and the servers. Most refusals are for a name that also appears as a symbol or
a string, or for code that computes names.

On 2026-12-26 all of `lib/` in RuboCop was renamed where possible, 5,417 names with 1,516
refused, and 36,676 examples ran, those of the servers included. A first run broke five: two modules met in a
class of a gem, and `inherited` prepended one that called a private method. Both are now
refused. `--fix` with `naming.fix` on RuboCop, Active Model and Active Support broke none.

On 2026-12-28 both were renamed again where possible without a warning. In RuboCop 5,204 of the 6,941
private declarations of `lib/` got another name and 38,846 examples ran. In Active Model, Active
Record, Active Support, Active Job and Active Storage 1,794 did, and 27,679 tests of these, of Action
Pack and of Action View ran, on SQLite and without those of Active Storage. None failed that passes
without a rename. In Discourse, whose tests did not run, 436 private methods and constants without a
visible use need `--force`: a service calls most of them by a name that it builds.

On 2026-12-27 `rename --force` was tried on `lib/` in RuboCop, with the 104 methods that it
renames without a warning about code outside the project. The tests showed that 37 of these
needed a change elsewhere, most often in `send`, a symbol in a table or a stub in a spec. The
listed places had the line, or for some the file, of all 37.

Of 400 private declarations drawn from each code base, with the project in memory:

| Code | Can be renamed | CPU time, median | At most |
| --- | ---: | ---: | ---: |
| Mastodon | 210 | 47 ms | 94 ms |
| Rails | 99 | 175 ms | 1.3 s |
| Discourse | 237 | 312 ms | 0.9 s |

## Methods to make private

Checked on 2026-12-24. Every method of `lib/` that `shrink` lists was made private on a
copy of the code base, and the tests ran on the result, as for renames.

| Code | Made private | Tests that ran | New failures |
| --- | ---: | ---: | ---: |
| RuboCop | 174 | 28,174 | 0 |
| Active Record, on SQLite, and Active Support | 93 | 18,527 | 0 |
| The ten gems above | 286 | 12,438 | 0 |

On 2026-12-27 the same was done with Puppet and RDoc, tests included: 379 methods of Puppet with
25,230 examples and 154 of RDoc with 2,584 tests. In Puppet the same 167 examples failed before
and after. In RDoc one method could not be private, since a test defines it when it runs. Such
methods are no longer listed.

Methods without any visible caller are not listed. A framework or generated code calls many
of them: making them private broke 675 tests of RuboCop and 73 of Active Record.

On 2026-12-25, 115 of the 6,683 methods listed in 303 code bases turned out to be private
already, by `private_class_method :name` below `module_function`. They are no longer listed.

On 2026-12-30 all 318 methods listed in Forem and Mastodon were searched for by name instead. None is
called from another class, in Ruby, templates or routes.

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

On 2026-12-24 Neovim 0.13.0 also updated its diagnostics after `a.rb` changed on disk.

The wait for a hover sent after 20 edits, 100 ms apart, on a busy machine. Edits that arrive
during an analysis are now analyzed together.

| Code | One analysis per edit | Now |
| --- | ---: | ---: |
| Rails | 0.7 s to 0.8 s | 0.3 s to 0.4 s |
| Discourse | 2.2 s to 5.4 s | 0.5 s to 0.7 s |
| GitLab | 13.2 s to 13.6 s | 2.9 s to 3.2 s |

CPU time from one edit to its diagnostics, median of 10, for a client that watches files.
Such an edit no longer looks at the other files on disk, and fixes are checked when a quick
fix needs them. The diagnostics were identical.

| Code | Before | Now |
| --- | ---: | ---: |
| Mastodon | 76 ms | 23 ms |
| Rails | 246 ms | 93 ms |
| Discourse | 458 ms | 175 ms |
| GitLab | 2.2 s | 0.5 s |

`lsp`, `mcp` and `server` turn on YJIT. Over 40 edits, twice with it and twice without, the
median CPU time fell on Mastodon from 16 to 17 ms to 14 ms, on Rails from 67 to 81 ms to 59 to
61 ms, on Discourse from 130 to 165 ms to 95 to 117 ms and on GitLab from 409 to 448 ms to 358
to 373 ms. Other commands leave it off: a single run took 18% more CPU time on Mastodon and 10%
less on Discourse.

On 2026-12-27, 853 edits of real files in eleven code bases, such as a removed line, another
superclass or an unfinished definition, gave the same findings as a full analysis each time. The
slowest edits rename a class: 86 ms at the median in Decidim, and 301 ms at most.

## Report accuracy

Boundary findings drawn with a fixed seed, each checked by reading the
declaration, its visibility and the use. The second sample is
`corpus/sample.rb ROOT 10 20261223`.

| Date | Code | Correct | Wrong |
| --- | --- | ---: | ---: |
| 2026-12-21 | Mastodon `app/` and `lib/` | 29 | 1 |
| 2026-12-21 | Rails `activerecord/lib` | 30 | 0 |
| 2026-12-23 | Discourse | 9 | 1 |
| 2026-12-23 | GitLab, Rails, RuboCop and Puma, 10 each | 40 | 0 |
| 2026-12-25 | Homebrew, fastlane, Vagrant, Chatwoot, Redmine and Sidekiq, 10 each | 59 | 1 |
| 2026-12-25 | 40 installed gems, one each | 37 | 3 |
| 2026-12-30 | Capybara, Devise, Faraday, Forem, Hanami, Pry, RDoc, Rouge, Sequel and Sinatra, 5 each | 49 | 1 |

That is 253 of 260 (97%). Two wrong ones of the first five samples join files that are never loaded
together: two alternative definitions of `Paperclip::LazyThumbnail`, and two
scripts that each set `@username` at the top level. The third suggested
`shared(test)` for a use in `lib/trainer/xcresult/test_case_attributes.rb`, which
counted as a test by its name. Such files in `lib/` no longer do. Nothing had been tuned on the code of the last three samples.

In the 40 gems, one wrong report joins two example programs that each define a class
`Transmitter`. The other two were uses in a file that defines the same method itself, as
alternative implementations and separate scripts do. Of 8,412 crossings in 303 code bases, 62
were like that. They are no longer reported, nor is the one of `Paperclip::LazyThumbnail`.

The wrong one of the last sample joins two versions of the class `User` in the tests of Devise,
one for Active Record and one for Mongoid. It is still reported.

A look at each kind of crossing then found 13 reports that took a call in other code, such as
`find` in a page object, for a method at the top level of a Rakefile, a test or a script. They
are gone too, with one that was right: Einhorn calls a method that an example program defines.

On Active Model, the trace recorded during its tests confirmed 7 of the 21
static boundary findings and contradicted none. It also showed 26 crossings
that the syntax misses. Most are calls from a base class to a private method
that a subclass overrides, such as `Type::Value#cast` calling `cast_value`:
static resolution stops at the base class's own definition.

Traces of the tests of Active Model and Active Support on 2026-12-26 gave 156 calls of private
methods that the analysis did not know. With blocks of callbacks, tests and loops resolved, 5 are left.
In a sample of 3,754 examples of RuboCop, one of 661 calls was unknown, a `send` of a computed name.

With callbacks resolved, `shrink` was checked again: 174 methods of `lib/` in RuboCop and 35 in
Active Support were made private, and the tests of neither had a new failure.

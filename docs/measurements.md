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

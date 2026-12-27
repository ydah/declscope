# Runtime evidence

Syntax cannot show metaprogramming, mixins added at load time or `send` with a
computed name. Two opt-in layers add what the running program shows.

`bundle exec declscope snapshot` loads the application in a child process and
records each project module's ancestors and methods in
`tmp/declscope/snapshot.json`. It requires `config/environment.rb` in the test
environment, or the main file of a gem, such as `lib/shop.rb` for `shop.gemspec`.
To load something else, list files or features under `snapshot.require`. `lib` is
on the load path. Code that stays unloaded is not recorded, and `doctor` counts
it by directory. It gives up after
`snapshot.timeout` seconds. The application's code runs, so run it explicitly,
for example in CI. Rails applications should do so: on Active Support and
Active Model, 97% of the chains read from syntax match the runtime ones.
Analysis then uses the runtime ancestor chains and visibility, and adds methods such as those `define_method` creates in a loop.
Renames become possible below gem ancestors when no ancestor defines the new name.

```yaml
snapshot:
  require: [] # default: config/environment.rb or the main file of the gem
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

Processes of parallel tests are recorded too, except those that end with `exit!`.
Records of earlier runs stay in the directory and count as well. Delete it to
start afresh.

Observed calls add uses but never remove them. A use seen only at runtime is
reported with `observed` evidence and never drives a rename. `dead` leaves out
methods that the trace saw called or calling. Records about a
file that changed since, or about a module whose ancestor's file changed, are
ignored. `bundle exec declscope doctor` lists where the syntax and the snapshot
disagree. Add `--packs` to compare knowledge pack claims with runtime visibility.

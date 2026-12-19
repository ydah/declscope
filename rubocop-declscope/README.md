# rubocop-declscope

Add `gem "rubocop-declscope"` to the development group of your Gemfile and enable the plugin in `.rubocop.yml`.

```yaml
plugins:
  - rubocop-declscope
```

Run `bundle exec rubocop --only Declscope/Scope` from your project root.
The cop reads the saved project once per worker. Changes to Ruby files, templates,
configuration, and baselines invalidate RuboCop's cached results.
Files with unsaved edits or changes from other autocorrections are skipped until the next run.

`rubocop -a` can insert and remove directives. Use `declscope --fix` for renames.

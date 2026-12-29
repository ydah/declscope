# Development

## Public code bases

To check a change against public code bases, fetch them and compare
`corpus/results` afterwards. `corpus/sample.rb` prints random findings to judge.

```sh
ruby corpus/fetch.rb tmp/corpora rubocop mastodon
bundle exec ruby corpus/run.rb tmp/corpora rubocop mastodon
bundle exec ruby -Ilib corpus/sample.rb tmp/corpora/rubocop 10
```

## Releases

The release workflow expects RubyGems Trusted Publishing for
`ydah/declscope`, workflow `release.yml`, environment `rubygems` and a tag
matching `vX.Y.Z`. Publish skill_embed first, then declscope, then the
[RuboCop plugin](https://github.com/ydah/rubocop-declscope) and the Ruby LSP
add-on. The workflow does not publish the add-on: run `bundle exec rake release`
in `ruby-lsp-declscope`, which tags it `ruby-lsp-declscope-vX.Y.Z`.

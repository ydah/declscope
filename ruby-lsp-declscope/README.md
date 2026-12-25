# ruby-lsp-declscope

A [Ruby LSP](https://github.com/Shopify/ruby-lsp) add-on for
[declscope](https://github.com/ydah/declscope). Hovering a method call,
constant or variable that another file declares shows how declscope resolved
it and whether the declaration's scope admits the use.

Diagnostics are not part of the add-on. Use `declscope lsp` or run declscope
in CI for them.

## Installation

Neither gem is released yet. Add both to the application's Gemfile from a
checkout:

```ruby
group :development do
  git "https://github.com/ydah/declscope.git" do
    gem "declscope"
    gem "ruby-lsp-declscope"
  end
end
```

Ruby LSP loads the add-on on its next start. The add-on works with Ruby LSP
0.26.11 and later 0.26 releases.

## Behavior

- Hover reads the saved files. A buffer with unsaved changes gets no hover.
- The first analysis of a large project goes on in the background. Until it ends, hover shows only what
  Ruby LSP knows.
- A file with a syntax error counts as it last was without one.
- The analysis is kept until a Ruby file, a declscope configuration, a
  baseline or a runtime evidence file changes on disk.

## Development

```sh
bundle install
bundle exec rake
```

## License

MIT. See [LICENSE.txt](LICENSE.txt).

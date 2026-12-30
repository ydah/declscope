# Editors and agents

## Editors

`bundle exec declscope lsp` is a language server over stdio. It publishes
diagnostics for unsaved buffers, both at a private declaration and, as information, at the
uses in other files that its scope does not admit. Quick fixes at either place offer the
narrowest scope and `shared`. Others add or remove a directive as `--fix` would. On save an
editor can apply the latter with `source.fixAll`, which never admits a crossing.
It also explains a use or declaration on hover, finds definitions and cross-file uses,
and renames private declarations when no reference could be missed. If one could, an editor that
can ask for confirmation shows the edits with the places to check, and others show why not.
When you stop typing, an editor that can fade unused code does so with the private declarations
that [`dead`](usage.md#unused-code) lists, if the project has a `Gemfile.lock`. A quick fix deletes
one that `dead --fix` would.
Diagnostics follow changes made outside the editor, such as a branch switch, when the client
can watch files, and otherwise after the next save.
Point any LSP client at the command with the project as its root.
With Ruby LSP, the
[ruby-lsp-declscope](https://github.com/ydah/declscope/tree/master/ruby-lsp-declscope)
add-on shows the same hover. The
[RuboCop plugin](https://github.com/ydah/rubocop-declscope) reports and fixes through RuboCop.

## Agents

`bundle exec declscope mcp` serves five read-only MCP tools over stdio:
`scope_of`, `can_use`, `uses_of`, `check` and `contract`. The first three take a
path and line, or a declaration as findings name it, such as `User#token`. `check` returns
proposed directive edits as a diff instead of writing files. For each finding it
lists up to 20 uses in a file it was asked about and one in any other file. `unused` has up to 20
private declarations in these files that `dead` lists, if the project has a `Gemfile.lock`, and
`moreUnused` counts the rest. `notChecked` lists paths that are no source of the project. Every answer may have `leftOut`, the errors of files
that it does not cover, such as one with a syntax error. `scope_of` lists up to
20 uses and `uses_of` up to 200, those that cross first. `moreUses` counts the rest. Add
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

`bundle exec declscope skill install --agent codex` installs skills for adopting
declscope, writing code under it and resolving reports.

## Server

Start `bundle exec declscope server` in the project to keep these checks fast.
Editors, MCP tools and commands then share it, and unsaved buffers stay with
their editor. Large projects are read with up to four processes. Set
`DECLSCOPE_WORKERS` to change that.

# Changelog

## Unreleased

- Write scopes as principal lists: `test`, `descendants`, `ancestors` and namespace names.
  Boundary fixes insert the narrowest such scope, and surplus reports principals no use needs.
- Move framework knowledge into knowledge packs. Locked gems can ship their own packs.
  `delegate ..., private: true` now declares the generated methods.
- Add `check`, `explain`, `contract` and `map`, the `--since` diff mode and the `sarif`,
  `gitlab` and `rdjson` formats. JSON output gains a version and scope details.
- Add `declscope server`, which keeps parsed files in memory for later commands.
- Add `declscope lsp`, the read-only `declscope mcp` tools and a skill for resolving reports.
- Add opt-in runtime evidence: `declscope snapshot` (application structure),
  `declscope/trace` with `declscope trace merge` (calls observed in tests) and `declscope doctor`.
- Add `rules.scopes.max_names`, `rules.scopes.fix_scope` and `compat: declscope`.

## 0.1.0

- Check namespace boundaries for Ruby methods, variables and constants with Prism.
- Resolve inheritance, mixins, callbacks, concerns and test namespaces.
- Check redundant directives, excess sharing and opt-in naming rules.
- Preview and apply fixes, record baselines and inspect package crossings.
- Report candidates for private visibility with the read-only shrink command.
- Install authoring and adoption skills through the independent skill_embed gem.
- Expose diagnostics, local directive edits and a project checksum through Declscope.analyze.

---
name: declscope-ruby-adoption
description: Introduce declscope to a Ruby repository, measure namespace crossings and plan baseline reduction.
---

# Adopting declscope in Ruby

1. Run `bundle exec declscope survey --format json` at the Gemfile root. Check
   configuration chains, enabled rules, ignored and baselined counts. A rule
   with asked=false gives no evidence about the code. `needs` counts the scopes
   that the crossings need. If most are descendants or ancestors, ask whether the
   team accepts calls between a class and its subclasses or mixins. If so, set
   `defaults: {private_methods: "shared(descendants, ancestors)"}`, and the same
   for instance_variables and private_constants where it applies.
   `tests` counts the crossings declared in each directory of tests. If the team
   shares such helpers freely, set all three to `shared` in a `.declscope.yaml`
   there. `macros` lists those that seem to take names of private methods, for
   `uses.callbacks`, or to run blocks on an instance, for `uses.blocks`. Confirm
   that in the source and configure them first, as crossings through them are not
   reported until then.
2. Choose a package with reported crossings and run
   `bundle exec declscope inspect path/to/package`. Use the edges to distinguish
   inheritance, a shared mixin and two halves of the same concern. Investigate
   reciprocal edges before choosing to group files. Confirm callback names in
   the source.
3. Try one package with `bundle exec declscope --fix --diff path/to/package`.
   Review the public contract of each shared helper. Keep naming fixes disabled
   until the project has agreed on vocabulary and can test the changes.
4. With approval, record existing debt with `bundle exec declscope baseline`.
   Review the generated YAML and check that a second analysis passes. Commit the
   baseline and run `bundle exec declscope` in CI. Exit 3 means findings remain.
5. To clear one package, address the recorded declarations and regenerate with
   `bundle exec declscope baseline --merge path/to/package`. Review the diff.
   Without --merge regeneration discards entries outside the selection.
   Use `bundle exec declscope baseline --prune` to drop resolved entries without
   recording new findings.
6. Run `bundle exec declscope dead` after moving helpers. Confirm that each listed
   declaration is unused before deleting it. `bundle exec declscope dead --fix --diff`
   previews the deletion of the methods and variables, and `--fix` alone writes it.

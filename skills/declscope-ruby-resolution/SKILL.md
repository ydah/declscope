---
name: declscope-ruby-resolution
description: Resolve a declscope report in Ruby by moving the caller, extracting a shared module or writing a principal scope.
---

# Resolving a declscope report

Run `bundle exec declscope explain PATH:LINE:COL` at the reported use. Read the
owner, the ancestor chain, the declaration and the relation it prints. Then
pick one of three resolutions in this order.

1. Move the caller. If the use belongs with the declaration, move the calling
   method into the declaration's file. Choose this when the caller exists only
   to reach the helper or when both files describe one concern. When two files
   form one concern, join them with `# declscope:namespace ../name` instead.
2. Extract a shared module. If several namespaces need the helper and none of
   them owns it, move it into a module in its own file. Include that module
   where needed. Its namespace then names the dependency explicitly.
3. Write a scope. If the crossing is part of the design, write the narrowest
   principal list above the declaration, with a reason after ` -- `.
   - `shared(descendants)` for a hook a base class or mixin offers its subclasses
     or includers.
   - `shared(ancestors)` for a method a mixin or base class calls on its host.
   - `shared(test)` when only tests cross.
   - A namespace name, such as `shared(billing)` or `shared(../billing/invoice)`,
     for a sibling with no inheritance relation. Prefer the first two options when
     more than one name would be needed.

`bundle exec declscope --fix --diff PATH` previews the narrowest scope. Apply it
only when the crossing is intended. Do not widen an existing scope to `shared`
without asking. Run the tests and `bundle exec declscope check FILES` afterwards.

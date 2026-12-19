---
name: declscope-ruby-authoring
description: Write Ruby code under declscope, resolve cross-file use of private methods, variables and constants, and review fixes.
---

# Writing Ruby under declscope

Run `bundle exec declscope inspect path/to/directory` before moving declarations.
Read the nearest configuration and the file headers. A directory is a package.
Each file starts with its own namespace. A class reopened in two files spans both.

Keep a private helper with its callers. Follow bare calls, self, super, callbacks,
included modules and inherited methods. When two files implement one concern,
join their namespaces explicitly with a header such as
`# declscope:namespace ../user` in `user/authentication.rb`.
For an intentional crossing, put `# declscope:shared -- reason` directly above
the declaration. Prefer `# declscope:shared(test)` when only tests cross.
Ruby visibility stays unchanged. A class directive also affects its body.

Run `bundle exec declscope --fix --diff path`. Check all referenced paths before
applying a rename. A Ruby method may be reached by a framework, generated code or
reflection. Run the project's tests after applying fixes, then run declscope again.
Resolve unused directives and stale sharing at the source. Preserve existing
baseline entries while working on unrelated features. Ask before broadening a
baseline or suppressing new violations.

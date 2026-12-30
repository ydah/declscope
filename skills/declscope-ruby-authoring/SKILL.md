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
Before calling a private method, reading an instance variable or using a constant
from another file, run `bundle exec declscope contract FILE` on the file you edit.
For an intentional crossing, put the narrowest scope directly above the
declaration with a reason, such as `# declscope:shared(descendants) -- hook for
subclasses`. Use `shared(test)` when only tests cross. See the resolution skill.
Ruby visibility stays unchanged. A class directive also affects its body.

Run `bundle exec declscope --fix --diff path`. Check all referenced paths before
applying a rename. A Ruby method may be reached by a framework, generated code or
reflection. Run the project's tests after applying fixes, then run declscope again.
After removing calls, run `bundle exec declscope dead --since HEAD` before the commit. It
lists the private helpers that your change left without a use. Delete these.
Resolve unused directives and stale sharing at the source. Preserve existing
baseline entries while working on unrelated features. Ask before broadening a
baseline or suppressing new violations.

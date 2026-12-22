# Stability

From 1.0 until 2.0, these stay compatible.

- Directive and scope spelling, such as `# declscope:shared(descendants)`
- Configuration keys and values
- The baseline format
- JSON output, as version 1 of the [schema](output.schema.json), which only gains optional properties
- Exit statuses and rule names

Something to be removed first warns for one minor version.

These may change in any version.

- The knowledge pack API
- The files under `tmp/declscope` that `snapshot` and `trace` write
- The number of findings. Better resolution finds more uses, and a pack may explain others

## Moving from 0.x to 1.0

1. Update the gem. Run `bundle exec declscope` and resolve any `directive` finding or configuration error, which name each spelling that is no longer valid.
2. Run `bundle exec declscope baseline` in one commit, so that findings the new version adds do not block other work.
3. Delete `tmp/declscope` and record the snapshot and trace again if you use them.
4. Restart `declscope server`. A client refuses a server of another version and runs by itself.

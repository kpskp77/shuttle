# SystemVerilog API

The SV half is the package `sv/shuttle/shuttle_pkg.sv`, compiled with `weave_pkg` and `simlog_pkg` and
imported with `import shuttle_pkg::*;`. The message reflection macros live in
`sv/shuttle/reflect.svh` (included after the package, at compilation-unit scope). The package
defines the public classes, interfaces and functions referenced in the pages below; identifiers
ending in `_` are internal helpers and are not shown in this reference.

There are no exceptions on this side. A handle-returning constructor or factory reports failure by
returning `null` or an object whose `valid()` is false, with the reason in `last_error()` when the
class has one; other failures are written to the simlog trace, and waits report failure/timeout as
an `ok == 0` output or a `SHUTTLE_WAIT_*` status. `shuttle_c_last_error_()` is the DPI error
channel for the immediate-return entry points that do not expose `last_error()`.

## Reference by topic

- [Conventions and diagnostics](sv/core.md) — timeout and scheduling rules, shared constants, metadata/payload layout, primitive selection, failures and diagnostics.
- [Publishing and subscribing](sv/publish.md) — interfaces, registration functions, handles, publishing modes and batch operations.
- [Triggers](sv/triggers.md) — `shuttle_trigger` and the interface-edge watch wrappers.
- [Mailbox](sv/mailbox.md) — `shuttle_mailbox`, `shuttle_mailbox_item` and the byte mailbox.
- [Request and response](sv/requester.md) — `shuttle_requester`, `shuttle_call`, and `reply` on a publisher.
- [Codec and object references](sv/codec-and-refs.md) — reflection macros, payload helpers, field codecs and `shuttle_ref #(T)`.

## Related

- [C++ API](cpp.md) — the C++ counterpart of every class here.
- [Concepts](../concepts.md) — the shared ordering, snapshot, terminal-state and revocation rules.
- [Recipes](../recipes.md) — task-oriented SV and mixed-language examples.
- [Backends](../backends.md) — the DPI entry table, error channel and `SvScopeGuard` behaviour.

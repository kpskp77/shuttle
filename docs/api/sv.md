# SystemVerilog API

The SV half is the package `sv/shuttle/shuttle_pkg.sv`, compiled with `weave_pkg` and `simlog_pkg` and
imported with `import shuttle_pkg::*;`. The message reflection macros live in
`sv/shuttle/reflect.svh` (included after the package, at compilation-unit scope). The package
defines the public classes, interfaces and functions referenced in the pages below; identifiers
ending in `_` are internal helpers and are not shown in this reference.

There are no exceptions on this side. A handle-returning constructor or factory reports failure by
returning `null` or an object whose `valid()` is false; the reason is logged at error level on the
owning simlog logger, and `shuttle_requester` also exposes it through `last_error()`. Waits report
failure/timeout through an `ok == 0` output or a trace log.

## Package units

| Unit | Public surface | Reference |
| --- | --- | --- |
| Core conventions | `shuttle_meta`, shared constants, metadata and payload helpers | [Conventions and diagnostics](sv/core.md) |
| Publishing and subscribing | `shuttle_publisher #(T)`, `shuttle_publication`, `shuttle_subscription`, `shuttle_sink`, `shuttle_sink_nb`, `shuttle_cleanup_sink`, `shuttle_subscribe`, `shuttle_subscribe_nb`, `shuttle_subscribe_with_cleanup` | [Publishing and subscribing](sv/publish.md) |
| triggers | `shuttle_trigger`, `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, `weave_edge` (from `weave_pkg`) | [Triggers](sv/triggers.md) |
| mailbox | `shuttle_mailbox #(T)` / `shuttle_mailbox_bytes`, `shuttle_mailbox_item #(T)` | [Mailbox](sv/mailbox.md) |
| request / response | `shuttle_requester #(TReq, TResp)`, `shuttle_call #(TResp)`, `shuttle_publisher #(T)::reply` | [Request and response](sv/requester.md) |
| references | `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) ``, `shuttle_ref #(T)::free` / `clear` | [Object references](sv/codec-and-refs.md#object-references) |
| codec | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`, `shuttle_base`, `shuttle_u8` … `shuttle_vec_string` | [Codec](sv/codec-and-refs.md#codec) |

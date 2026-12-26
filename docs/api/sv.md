# SystemVerilog API

The SV half is the package `sv/shuttle/shuttle_pkg.sv`, compiled with `weave_pkg` and `simlog_pkg` and
imported with `import shuttle_pkg::*;`. The message reflection macros live in
`sv/shuttle/reflect.svh` (included after the package, at compilation-unit scope). The package
defines the public classes, interfaces and functions referenced in the topic pages; identifiers
ending in `_` are internal helpers and are not shown in this reference.

Each topic page also shows the matching C++ declarations. The type mapping and binary layout shared
with C++ are in [Codec and binary layout](codec.md).

There are no exceptions on this side. A handle-returning constructor or factory reports failure by
returning `null` or an object whose `valid()` is false; the reason is logged at error level on the
owning simlog logger, and `shuttle_requester` and `shuttle_publisher` also expose it through
`last_error()`. Waits report failure/timeout through an `ok == 0` output or a trace log.

## Conventions

All SV timeouts are `longint ..._fs` arguments in femtoseconds, the simulation-wide unit; `0`
means wait forever. Build a bound with `weave_ns` / `weave_us` / `weave_ms` / `weave_s` (not bare
integer literals in an arbitrary timescale) and read the current time with `weave_now()`. The
package's timeunit/timeprecision is `1ps/1ps`; time values still cross as femtoseconds.

Topic patterns follow the NATS syntax: `*` matches one segment and `>` a terminal tail. Wildcards
belong to subscription patterns only; a malformed pattern or a wildcard in a publish name is
rejected by the DPI layer and reported as a failed call or trace error. Metadata, shared constants
and payload helpers are documented on the pages that use them.

## Package units

| Unit | Public surface | Reference |
| --- | --- | --- |
| Publishing and subscribing | `shuttle_publisher #(T, C)`, `shuttle_publication`, `shuttle_subscription`, `shuttle_sink`, `shuttle_sink_nb`, `shuttle_cleanup_sink`, `shuttle_subscribe`, `shuttle_subscribe_nb`, `shuttle_subscribe_with_cleanup`, `shuttle_meta` | [Publishing and subscribing](publish.md) |
| Triggers | `shuttle_trigger`, `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, `weave_edge` (from `weave_pkg`) | [SystemVerilog triggers](triggers.md#sv-triggers) |
| Mailbox | `shuttle_mailbox #(T, C)` / `shuttle_mailbox_bytes`, `shuttle_mailbox_item #(T)` | [Mailbox](mailbox.md) |
| Type tag | `shuttle_type_tag #(T)::get()`, `` `shuttle_register_type(T, "Tag") `` | [Codec](codec.md) |
| Request and response | `shuttle_requester #(TReq, TResp, CReq, CResp)`, `shuttle_request_handle #(TResp)`, `shuttle_publisher #(TResp, CResp)::reply` | [Request and response](requester.md) |
| Codec | `shuttle_packer #(T, C)::unpack`, `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`, `shuttle_base`, `shuttle_codec_u8` … `shuttle_codec_vec_string`, `shuttle_codec_vec #(E, C)`, `shuttle_codec_vec_enum #(E)`, generated `encode` / `decode`, `` `shuttle_this(shuttle_codec_ref #(T)) ``, `shuttle_codec_vec_ref #(T)`, `shuttle_codec_ref #(T)::free` / `clear` | [Codec](codec.md) |

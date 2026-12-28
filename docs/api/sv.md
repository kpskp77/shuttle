# SystemVerilog API

The SV half is the package `sv/shuttle/shuttle_pkg.sv`, compiled with `weave_pkg` and `simlog_pkg` and
imported with `import shuttle_pkg::*;`. The message reflection and external-codec macros live in
`sv/shuttle/reflect.svh` (included after the package, at compilation-unit scope). The package
defines the public classes, interfaces and functions referenced in the topic pages; identifiers
ending in `_` are internal helpers and are not shown in this reference.

Each topic page also shows the matching C++ declarations. The type mapping and binary layout shared
with C++ are in [Codecs and binary layout](codec.md), reflection macros are in
[Reflection macros](reflection.md), and type identity is in [Type tags](typetag.md).

There are no exceptions on this side. A handle-returning constructor or factory reports failure by
returning `null` or an object whose `valid()` is false; the reason is logged at error level on the
owning simlog logger, and `shuttle_requester` and `shuttle_publisher` also expose it through
`last_error()`. Waits report failure/timeout through an `ok == 0` output or a trace log.

## Conventions

All SV timeouts are `longint ..._fs` arguments in femtoseconds, the simulation-wide unit; `0`
means wait forever. Build a bound with `weave_ns` / `weave_us` / `weave_ms` / `weave_s` (not bare
integer literals in an arbitrary timescale) and read the current time with `weave_now()`. The
package's timeunit/timeprecision is `1ps/1ps`; time values still cross as femtoseconds.

## Package units

| Unit | Public surface | Reference |
| --- | --- | --- |
| Publishing and subscribing | `shuttle_publisher #(T, C)`, `shuttle_publication`, `shuttle_subscription`, `shuttle_subscriber #(T)`, `shuttle_subscribe_bytes` / `_nb` / `_with_cleanup`, `shuttle_sink`, `shuttle_sink_nb`, `shuttle_sink_with_cleanup`, `shuttle_meta` | [Publishing and subscribing](publish.md) |
| Triggers | `shuttle_trigger`, `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, `weave_edge` (from `weave_pkg`) | [SystemVerilog triggers](triggers.md#sv-triggers) |
| Mailbox | `shuttle_mailbox #(T, C)` / `shuttle_mailbox_bytes`, `shuttle_mailbox_item #(T)` | [Mailbox](mailbox.md) |
| Type tag | `shuttle_type_tag #(T)::get()`, `` `shuttle_register_type(T, "Tag") `` | [Type tags](typetag.md) |
| Reflection | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_base` / `shuttle_reflect_end`, `shuttle_reflect_this(T)`, `shuttle_codec_begin` / `shuttle_codec_end`, `shuttle_codec_base`, generated `type_tag` / `encode` / `decode` | [Reflection macros](reflection.md) |
| Request and response | `shuttle_requester #(TReq, TResp, CReq, CResp)`, `shuttle_request_handle #(TResp)`, `shuttle_publisher #(TResp, CResp)::reply` | [Request and response](requester.md) |
| Codec | `shuttle_packer #(T, C)::unpack`, `shuttle_codec_u8` … `shuttle_codec_vec_string`, `shuttle_codec_vec #(E, C)`, `shuttle_codec_vec_enum #(E)`, `shuttle_codec_vec_ref #(T)`, `shuttle_codec_ref #(T)::free` / `clear` | [Codecs and binary layout](codec.md) |

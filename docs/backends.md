# Backends and the DPI boundary

This document is the layer-3 surface split covering the two simulation backends
(svdpi, systemc) and the C++ ↔ SystemVerilog DPI boundary of shuttle. It answers
"why is the boundary shaped this way" and "what exactly crosses it" for people
integrating, porting, or reviewing the backend code. It is the authority on the
DPI boundary: the import/export tables, the protocol constants, and the byte
layout below are the definition. Rules a change must satisfy live in [AGENTS.md](../AGENTS.md)
(see "Guarantees" and "Pitfalls in this environment (already hit)"), positioning
and first use live in [README.md](../README.md), and broker internals — delivery
scheduling, terminal-state accounting, entry selection — live in
[architecture.md](architecture.md).

## Backend selection is switching directories, not macros

`xmake.lua` selects the backend by enumerating a directory, and nothing else:

- The `backend` option (`svdpi` by default, `systemc` the only other value)
  picks exactly one directory: `add_files("src/*.cpp")` +
  `add_files("src/broker/*.cpp")` + `add_files("src/backend/<backend>/**.cpp")`.
  Core and backend are enumerated separately so no recursive rule ever compiles
  both backends into one library.
- There are no `SHUTTLE_BACKEND_*` macros and no `#if` around a backend TU:
  the two backend directories never include each other and cannot see each
  other's symbols. Switching backend = switching directory, so every entry of
  the backend contract must have a definition in whichever directory is
  compiled (see "Adding a backend").
- The `weave` dependency is required with
  `configs = { shared = true, backend = get_config("backend") }`, so shuttle and
  weave always build against the same backend. The floor is weave 0.1.0, the first
  release under the current numbering (renumbered from the earlier 1.x line without
  a code change) and the one that carries `weave::fatal`, which the self-wait
  diagnosis reports through; svdpi additionally requires the `svdpi` package,
  systemc the `systemc` package (both shared).
- What each build compiles: `src/*.cpp` (publication, subscription,
  introspection, exception, trigger — backend-agnostic translation units) plus
  `src/broker/*.cpp` (routing, dispatch, model) plus one backend directory.
  Under svdpi that directory is `facade.cpp` + `bridge.cpp` + `dpi.cpp`; under
  systemc it is a single `bridge.cpp`, and `facade.cpp`, `dpi.cpp`, and
  `sv/shuttle_pkg.sv` do not participate in the build at all.

Running the svdpi backend against a real simulator goes through
`tests/run-eda.sh`, the only VCS runner. Four phony xmake targets drive it —
`shuttle_examples_svdpi_vcs`, `shuttle_tests_svdpi_vcs`, and the fatal pair
`shuttle_tests_fatal_cpp_vcs` / `shuttle_tests_fatal_sv_vcs` — each passing its SV files
positionally (compile order as given) and its pass marker through `SHUTTLE_PASS_MARKER`; the fatal
pair passes `--expect-fatal --expect <text>` instead of a marker. `SHUTTLE_SV_TB` is only the
fallback testbench when no SV file is passed, and `SHUTTLE_SV_PKG` overrides the package for
compatibility probing. The script locates
vcs via `VCS_HOME`/`PATH`, compiles
`simlog_pkg.sv` + `weave_pkg.sv` + `shuttle_pkg.sv` + the testbench files, runs simv with the
payload library through `-sv_root`/`-sv_lib`, and judges pass by the output marker plus
the absence of `Error-[` / `^Error` / `][error]` lines; without vcs on `PATH` it prints
`[svdpi-test] skipped` and exits 0. simv is always launched through
`xmake run`, because xmake's prepared runtime search path is what lets simv find
`libshuttle.so` → `libweave.so` and their simlog/spdlog dependencies.

### Trace instrumentation: where the lines surface

The diagnostics contract — the `shuttle.*` logger tree, the level conventions, `SIMLOG_LEVEL` —
lives in [architecture.md](architecture.md). What remains here is where the lines physically go,
and what the SV half costs.

Under svdpi the ban on `printf` is a host-process property: the simulator mirrors only its own
output stream into `simv -l`, a DPI library's own `printf` never reaches it, and simlog's svdpi
sink writes exactly that stream. The svdpi build's sink prints through the simulator's output
routine (`simv -l sim.log`); the systemc build's goes to stdout.

The SV half carries one cost the C++ half does not: SystemVerilog has no variadic functions, so a
line's text is built at the call site with `$sformatf` and is therefore formatted even when the
level filters it out. The sites stay on the interesting paths and the formats stay short. Two
consequences for a hand-written simulator command line:

- `../simlog/sv/simlog_pkg.sv` must be compiled before `shuttle_pkg.sv` (the package imports
  `simlog_pkg::simlog_logger`), exactly like `weave_pkg.sv` — `tests/run-eda.sh` lists all three.
- Add `-timescale=1ps/1ps`. Neither `weave_pkg.sv` nor `simlog_pkg.sv` carries a `timescale`, and vcs
  rejects a `timescale`-bearing module that follows a unit without one (`ITSFM`, "has `timescale but
  previous module(s)/package(s) do not"). `-timescale` supplies the default for units that have
  none and leaves the testbench's own directives alone.

## The svdpi backend

The svdpi backend is the only build with an external subscriber channel. It
consists of four pieces with strictly separated concerns:

| File | Concern |
| --- | --- |
| `src/backend/svdpi/dpi.cpp` | The DPI-C surface: `shuttle_c_*` imports (called by the simulator) and the SV export prototypes. Only DPI type translation and error reporting; no broker state. |
| `src/backend/svdpi/facade.cpp` | The external facade: `ext_*` (byte-frame publish, external-subscription registration) and `pub_*` (per-`pub_id` queries/waits). Broker orchestration only; no DPI knowledge. |
| `src/backend/svdpi/bridge.cpp` | The `detail::backend` implementation: `available` / `dispatch` / `dispatch_nb` / `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`, `FrameScope`, plus the frame-pull channel. |
| `src/backend/svdpi/svdpi_internal.hpp` | Private header of the directory: `SvScopeGuard`, `FrameContext`, `g_frame`, the boundary codes, and the `ext_*`/`pub_*` declarations. |
| `sv/shuttle_pkg.sv` | The SV-side package: the DPI import/export declarations, the constants, the subscription registry, and the user API (`shuttle_publisher`, `shuttle_requester`, `shuttle_call`, `shuttle_responder`,
`shuttle_responder_nb`, `shuttle_cleanup_responder`, `shuttle_serve`, `shuttle_subscription`, `shuttle_publication`, `shuttle_trigger`, the `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class` macros (each writes an interface wrapper holding the vif, whose `after(n)` returns the generated `_<CLASS>_trigger_`, a `shuttle_trigger` subclass carrying the count), `shuttle_mailbox` / `shuttle_mailbox_item`, `shuttle_ref_publisher` / `shuttle_ref_mailbox` / `shuttle_ref_mailbox_item` / `shuttle_ref_subscription` / `shuttle_ref_sink` / `shuttle_ref_sink_nb` / `shuttle_ref_cleanup_sink` / `shuttle_ref_msg` / `shuttle_ref_codec`). |

Declarations and definitions are split along "who calls whom": SV calls into
`dpi.cpp`, which calls `facade.cpp` as `shuttle::detail::*`; the broker calls
`bridge.cpp` through the seven-entry contract in `src/backend/backend.hpp`;
`bridge.cpp` calls back into SV through the `shuttle_sv_*` exports declared in
`sv/shuttle_pkg.sv`.

### Payloads cross as SV→C++ copies and a C++→SV reverse pull

The two directions use deliberately asymmetric mechanisms:

| Direction | Entry | How the payload crosses |
| --- | --- | --- |
| SV → C++ | `shuttle_c_publish_now_` / `_serial` / `_concurrent` (import functions) | `byte payload[]` open array; C++ copies it in one `memcpy` through `svGetArrayPtr` into a `std::vector<std::byte>` (`read_payload` in dpi.cpp), falling back to per-element `svGetArrElemPtr1` when the layout is not canonical. |
| C++ → SV | `shuttle_sv_dispatch_` (export task) / `shuttle_sv_dispatch_nb_` (export function) | Not through arguments. C++ parks the frame's byte stream in the process-level global `g_frame` (via the RAII `FrameContext`) before calling the export; SV pulls it inside the export body with `shuttle_c_frame_len_()` (allocate this many bytes) + `shuttle_c_frame_payload_(b)` (fill them), so the payload crosses in one DPI call per frame and the C++ side copies it with a single `memcpy`. |

The reverse pull exists because VCS 2018.09's `svdpi.h` has no `svCreateArray`,
so C++ cannot construct an open array to pass by value; passing the payload as
an argument would also tie its lifetime to the caller's stack frame. The array
the pull fills is therefore SV-owned: `shuttle_c_frame_payload_` takes the
`byte payload[]` the SV side just allocated and writes it through
`svGetArrayPtr` (a `memcpy`), falling back to `svGetArrElemPtr1` per element
when the simulator reports a non-contiguous layout — both inside one crossing,
never one crossing per word. A plain
global is safe for exactly one reason: the single-active-process contract from
[AGENTS.md](../AGENTS.md) ("Invariants that must hold", invariant 1) —
while an export body runs, no other simulation process can run C++-side code,
so nothing can overwrite `g_frame` mid-pull. `FrameContext` is a save/restore
stack (hold the previous pointer, restore on destruction), which is what makes
nested dispatches — a subscriber that publishes to another SV subscriber
synchronously — safe.

`shuttle_frame_bytes_` returns the bytes through an `output byte b[]` parameter
rather than as a function result because VCS does not accept unpacked arrays as
function return types. `frame_len` / `frame_payload` are svdpi-only entries:
they are declared in `svdpi_internal.hpp`, not in `backend/backend.hpp`, so
only code inside an export body can reach them.

### The DPI surface

Imports — provided by libshuttle.so (dpi.cpp), called from SV
(`shuttle_pkg.sv`). All are `context` imports.

| Symbol | Kind | Signature | Purpose |
| --- | --- | --- | --- |
| `shuttle_c_publish_now_` | function | `(string topic, string type_tag, byte payload[], int now_policy, int unsigned corr_id = 0) → int` | Synchronous publish; returns this frame's `pub_id` (>0) or 0 on failure (see `shuttle_c_last_error_`). The nonblocking part has finished before it returns. |
| `shuttle_c_publish_serial_` | function | `(string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg, string trig_name, int unsigned corr_id = 0) → int` | Background publish on the topic's serial chain; returns `pub_id` or 0. |
| `shuttle_c_publish_concurrent_` | function | same as `_serial` | Background publish, one task per subscriber; returns `pub_id` or 0. |
| `shuttle_c_wait_pub_` | task | `(int pub_id, longint timeout_fs, output int status)` | Blocks the calling SV process until the publication completes, the deadline passes, the wait is cancelled, or the wait fails; `status` is a `SHUTTLE_WAIT_*` code. `timeout_fs <= 0` means wait forever. A cancellation (`SHUTTLE_WAIT_CANCELLED`) is a revocation of the frame the caller is working on, not a failure: the entry re-raises the cancellation on the calling task, so the rest of the SV callback is interrupted at its next C++-side wait. |
| `shuttle_c_pub_done_` | function | `(int pub_id) → int` | Nonzero when the publication has reached a terminal state. |
| `shuttle_c_pub_stat_` | function | `(int pub_id, int kind) → int` | Publication counter query; `kind` 0–5 = target / finished / skipped-by-policy / deferred / retired / revoked; unknown `pub_id` returns −1. |
| `shuttle_c_pub_revoke_` | function | `(int pub_id) → int` | Requests revocation of this publication: 1 = accepted, 0 = already terminal or already revoking, −1 = unknown `pub_id`. Nonblocking: it runs the cleanup hooks, cancels the running delivery, settles the targets that will never start, and returns; completion still needs `shuttle_c_wait_pub_` / `done()`. |
| `shuttle_c_pub_revoking_` | function | `(int pub_id) → int` | Nonzero when a revocation was accepted for this publication (latched, independent of the outcome counters). |
| `shuttle_c_revoke_topic_` | function | `(string pattern) → int` | Revokes every in-flight publication whose concrete `topic_name` matches the NATS pattern; returns how many this call moved into revoking (0 for a second call). |
| `shuttle_c_revoke_all_` | function | `() → int` | Same for every in-flight publication. |
| `shuttle_c_wait_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | Waits for the snapshot of in-flight publications whose concrete `topic_name` matches the NATS pattern; `timeout_fs <= 0` means forever. `status` is a `SHUTTLE_WAIT_*` code. The snapshot is taken before the first suspension, so later publishes are not waited for; a revoked frame still counts as finished. It is fatal to call this from a delivery whose own frame matches the pattern. |
| `shuttle_c_wait_all_` | task | `(longint timeout_fs, output int status)` | Waits for every in-flight publication in the same snapshot; same status and fatal rule. From inside any delivery callback the snapshot includes the frame being delivered, so the call is always fatal there. |
| `shuttle_c_quiesce_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | Waits until no in-flight publication whose concrete `topic_name` matches the NATS pattern remains. Not a snapshot: every pass re-reads the active set, so frames published while the task is suspended are included. `timeout_fs <= 0` means forever; otherwise a deadline with a matching frame still active returns `SHUTTLE_WAIT_TIMEOUT`. It is fatal to call this from a delivery whose own frame matches the pattern. |
| `shuttle_c_quiesce_all_` | task | `(longint timeout_fs, output int status)` | Same for every in-flight publication. From inside any delivery callback the current frame is always active, so the call is always fatal there. |
| `shuttle_c_subscribe_with_cleanup_` | function | `(string topic, string type_tag, int sv_sid) → int` | Registers an external blocking subscriber whose sink also implements `shuttle_cleanup_sink`; the blocking capability is implied (only a blocking entry can carry a hook — see `docs/architecture.md`, "Revocation is a decision taken while the frame is in flight"). Returns 0 on success. |
| `shuttle_c_pub_error_` | function | `(int pub_id) → string` | Error message of the first failed subscriber (empty = no failure). |
| `shuttle_c_sub_retired_` | function | `(int sv_sid)` | Called back by the SV registry when a dispatch finds its target already unsubscribed; lets C++ record that delivery as retired instead of delivered. |
| `shuttle_c_frame_revoked_` | function | `() → int` | Whether the frame of the delivery in progress has been revoked (0 = no, including for any call made outside a delivery). The responder adapters read it after the handler returns to withhold an answer to a request nobody waits for any more. It is not a settlement channel: the target's terminal state comes from the slot `Broker::revoke_pub` marked when it accepted the revocation. |
| `shuttle_c_subscribe_` | function | `(string topic, int caps, string type_tag, int sv_sid) → int` | Registers an external subscriber; `caps` is 1 (`SHUTTLE_CAP_BLOCKING`) or 2 (`SHUTTLE_CAP_NONBLOCKING`); `sv_sid` is the SV registry id, stored opaquely and returned verbatim at dispatch. Returns 0 on success. |
| `shuttle_c_unsubscribe_` | function | `(int sv_sid)` | Removes the external subscriber with this handle. |
| `shuttle_c_set_retained_` | function | `(string topic, bit retained)` | Enables/disables the retained latch on a topic. |
| `shuttle_c_take_corr_id_` | function | `() → int` | Allocates the next request/response correlation id from the counter `shuttle::Requester` uses; never 0. Kept C++-side so an SV requester and a C++ requester cannot mint the same id for two calls on one response topic. |
| `shuttle_c_last_error_` | function | `() → string` | The most recent error message on this process (the error channel for every entry that reports failure as a return code). |
| `shuttle_c_frame_len_` | function | `() → int` | Frame-pull protocol: byte length of the frame parked in `g_frame`. |
| `shuttle_c_frame_payload_` | function | `(output byte payload[])` | Frame-pull protocol: copies the parked frame into the array the SV side allocated (one `memcpy` when the handle is contiguous, per-element accessors otherwise). |

Exports — provided by `shuttle_pkg.sv`, called back by the C++ broker
(prototypes in bridge.cpp):

| Symbol | Kind | Signature | Purpose |
| --- | --- | --- | --- |
| `shuttle_sv_dispatch_` | task | `(int sub_id, string topic_name, string type_tag, longint topic_seq, longint stamp, int unsigned corr_id)` | Blocking entry of a delivery: runs in a background simulation process and may consume simulation time. Pulls the payload via the frame-pull protocol, then dispatches through `shuttle_registry_` to the subscriber's `shuttle_sink::invoke`. |
| `shuttle_sv_dispatch_nb_` | function | same arguments | Nonblocking entry: runs in the publisher's process context, must be zero-delay, lands in `shuttle_sink_nb::invoke_nb`. |
| `shuttle_sv_revoke_` | function | same arguments | Cleanup hook of a revoked delivery: C++ calls it from the revoking process (never from the cancelled one), and it lands in `shuttle_cleanup_sink::cleanup` for exactly the frame the callback received. A function, not a task: the hook must not consume time. |
| `shuttle_sv_trigger_wait_` | task | `(int trig_id, output int status)` | Wait for an SV-side trigger condition (`SHUTTLE_TRIG_SV`): C++ calls it from the frame's delivery task, the export looks the id up in the SV registry and runs `shuttle_trigger::wait_release()` in that process. `status` 1 = the id was released after the frame was created (a `<trigger>` failure on the frame), which is why the entry is a task with an out-argument and not an exception path. |

The meta fields cross as separate DPI arguments, not as packed bytes, so C++
logs and SV `$display` can align on `(topic_name, topic_seq)` directly.

### Protocol constants and the frame meta

The numeric values are part of the protocol: SV spells them as `localparam`s
and C++ compares against the same numbers (via `code_of(...)` on the C++ enums),
so the two sides cannot drift.

| Family | Constants |
| --- | --- |
| Subscription entries (`caps` of `shuttle_c_subscribe_`) | `SHUTTLE_CAP_BLOCKING = 1`, `SHUTTLE_CAP_NONBLOCKING = 2` — a registration is exactly one of them; any other value is rejected. |
| Type tag (`type_tag`) | Required in both directions. `"*"` is the wildcard and is accepted only on a subscription, where it becomes the empty internal filter; `""` is rejected everywhere, and `"*"` is rejected on a publish. Where the SV API lets the argument be omitted it defaults to `$typename(T)`. |
| `publish_now` policy (`now_policy`) | `SHUTTLE_NOW_REJECT = 0`, `SHUTTLE_NOW_SKIP = 1`, `SHUTTLE_NOW_DEFER = 2` (default: anything else falls back to defer). |
| Trigger kinds (`trig_kind`) | `SHUTTLE_TRIG_NONE = 0`, `SHUTTLE_TRIG_DELAY = 1` (`trig_arg` = femtoseconds), `SHUTTLE_TRIG_PUB = 2` (`trig_arg` = another `pub_id`), `SHUTTLE_TRIG_EDGE = 3` (`trig_name` = a `weave_edge` name, `trig_arg` = how many fires to wait for, 0 meaning one — `after_edge` only), `SHUTTLE_TRIG_SV = 4` (`trig_arg` = the registry id of the SV-side trigger object, allocated at its first publish; `trig_name` empty — the condition is an object in SV and the wait runs there, see *An SV-side trigger condition*). |
| Wait status (`status` of `shuttle_c_wait_pub_`) | `SHUTTLE_WAIT_OK = 0`, `SHUTTLE_WAIT_TIMEOUT = 1`, `SHUTTLE_WAIT_FAILED = 2` (subscriber failure or internal error), `SHUTTLE_WAIT_CANCELLED = 3` (the frame was revoked and the wait was cancelled; not a failure). |
| Mailbox overflow | `SHUTTLE_OVERFLOW_DROP_OLDEST = 0`, `SHUTTLE_OVERFLOW_DROP_NEWEST = 1` (no `block`/`reject` on the SV side). |
| Publication lifecycle (`pub_state`) | 0 = running, 1 = done, 2 = done with failures; −1 = unknown `pub_id` (`kUnknownPub`). |
| Publication counters (`shuttle_c_pub_stat_`) | 0 = target, 1 = finished, 2 = skipped-by-policy, 3 = deferred, 4 = retired, 5 = revoked. |

The frame meta (`shuttle::Meta` / `shuttle_meta`) has five fields in the same
logical content on both sides: `topic_name`, `type_tag`, `topic_seq`,
`corr_id`, `stamp`. Only `corr_id` is written by the publisher (0 =
uncorrelated); the broker fills the rest, and `stamp` comes from
`weave::now()`, not from the backend. On the C++ side the field is a
`weave::time_point`; the boundary converts it to the femtosecond count that SV
spells `longint`.

### Payload byte layout

It is defined by `include/shuttle/codec.hpp`, mirrored by the SV message-class
convention in the `shuttle_pkg.sv` header:

- Fields are encoded in declaration order — no field names, no padding, no
  alignment; nested structs expand recursively.
- Integers and floats are big-endian (floats as the IEEE-754 bit pattern);
  enums encode as their underlying integer type, so the SV base type must have
  the same width.
- `std::string` and `std::vector<T>` carry a 32-bit big-endian length prefix
  followed by the elements in order; `std::array` has no prefix.
- SV packing must use the streaming operator `{>>{...}}`: declaration order,
  each field most-significant-byte-first — exactly the C++ `Writer` layout.
  `{<<{...}}` reverses the entire bit stream and is never compatible. A string
  field streams as `{>>{32'(s.len()), s}}` to match the length prefix.

Decoding is bounds-checked per integer (`Reader::take` throws `DecodeError`),
and length-prefixed decoders validate the declared length against the bytes
actually remaining before allocating, so a corrupt length cannot trigger a huge
pre-allocation.

### Scope fixing is needed only for our own package-level exports

Measured on VCS 2018.09: after an SV process has called an import that returns
`string` (such as `shuttle_c_last_error_`), subsequent calls to package-level
exports from that same process fail with `Error-[DPI-DXFNF]` — the import call
changed the current `svScope`, making the export invisible. `SvScopeGuard`
(`svdpi_internal.hpp`) therefore switches to the scope cached by package name
(`scope_for`, one entry, no locking needed under the single-active-process
contract) before each of our exports and restores the caller's scope on exit.

The consequences:

- `dispatch`, `dispatch_nb`, `revoke` and `wait_sv_trigger` (bridge.cpp) construct a
  `SvScopeGuard` around the export call — every entry that calls back into SV carries it, so the
  export resolves in `shuttle_pkg` whatever scope the broker was running in.
- The publish imports may indirectly drive weave (creating tasks, suspending),
  yet need no scope switch of their own: weave's DPI backend wraps
  every one of its own imports in its scope guard, so its exports resolve in
  whatever scope the caller happens to be in. Shuttle therefore never calls
  weave's exports directly and never switches scope for `weave_pkg`; the early
  `WeaveScopeGuard` / `SHUTTLE_WEAVE_SV_PACKAGE` approach was deleted precisely
  because importing weave's exports from dpi.cpp would bypass weave's own
  guard and re-couple shuttle to weave's package layout.
- Entries that never call an export need no guard: `shuttle_c_set_retained_`,
  `shuttle_c_take_corr_id_`, and the read-only queries (`shuttle_c_pub_done_` / `_pub_stat` / `_pub_error`,
  and the frame-pull pair, which only runs inside an export body already under
  a guard).
- The package name itself can be overridden with `-DSHUTTLE_SV_PACKAGE=`; only
  shuttle's own package needs it.

### publish_now's synchronous segment can only touch nonblocking entries

DPI forbids an export **task** inside an import **function** call chain
(`Error-[DPI-INCDIC]`). Because the publish imports are functions, the
synchronous segment of `publish_now` can only invoke entries that are
themselves functions — the nonblocking ones (`shuttle_sv_dispatch_nb_`). This is
enforced structurally, not by a delivery-time parameter: `dispatch_now`
partitions the target set by each registration's capability before the
synchronous loop, so blocking-entry targets never enter it. Under the `defer`
policy those targets reach `shuttle_sv_dispatch_` later, from a background weave
task, where the import call chain no longer exists; under `skip` they are
counted and not delivered; under `reject` the frame is refused before anything
is built. The same constraint is why `shuttle_sv_dispatch_nb_` is a function:
the compiler then enforces zero-delay on the SV side.

### The SV registry turns static export names into integer-handle dispatch

DPI export names are static — there can be no "one export function per
subscriber" — so the SV side holds a registry and the C++ side holds only
integers:

- `shuttle_registry_` maps an integer id (`sv_sid`, allocated from 1 upward) to
  the callback object, in one of two associative arrays: `sinks_` (objects
  implementing `shuttle_sink`, the blocking entry) and `sinks_nb_` (objects
  implementing `shuttle_sink_nb`, the nonblocking entry). One object may
  implement both interfaces, but only registering twice makes both entries
  live — one registration is one entry, matching the C++ rule.
  `shuttle_serve` registers exactly one of them, decided by which factory —
  `::blocking`, `::with_cleanup` or `::nonblocking` — was called. It reaches
  them through three small adapters, `shuttle_serve_sink_` (holds a
  `shuttle_responder`, whose `task respond(..., output TResp resp)` may
  suspend), `shuttle_serve_cleanup_sink_` (the same, plus the `cleanup` of
  `shuttle_cleanup_responder`, registered through
  `shuttle_subscribe_with_cleanup` so the id lands in `sinks_cleanup_` too) and
  `shuttle_serve_sink_nb_` (holds a `shuttle_responder_nb`, a plain
  `function TResp respond_nb`), so the shape of the user's handler decides the
  entry without the registry knowing about responders at all.
- `sv_sid` ownership is SV-side: the registry allocates it, passes it to C++
  as the opaque `handle` of `shuttle_c_subscribe_`, and C++ returns it verbatim
  at dispatch time. Neither side maintains a mapping. `pub_id` ownership is
  the mirror image: C++ allocates it at publish time and SV stores it in
  `shuttle_publication`.
- Dispatch is two hops: the export (`shuttle_sv_dispatch_` / `_nb`) pulls the
  payload and builds the `shuttle_meta`, then `shuttle_registry_::dispatch_` / `dispatch_nb_`
  routes by id to `invoke` / `invoke_nb`.
- Unsubscribe-during-flight: `shuttle_registry_::remove_` deletes the sink and
  sets `retired_[id]`. A dispatch that arrives after that is dropped silently
  on the SV side — not an error — but calls `shuttle_c_sub_retired_` so C++
  records the delivery as retired (a real terminal state) instead of a phantom
  delivered. An id that was never registered still logs an `error` line on
  `shuttle.sub`, preserving visibility of genuine defects.
- Registrations with a cleanup hook are a third, independent array:
  `shuttle_cleanup_sink extends shuttle_sink` (`shuttle_cleanup_responder` extends
  `shuttle_responder` the same way, for `shuttle_serve::with_cleanup`), and
  `shuttle_subscribe_with_cleanup` registers the object in `sinks_` *and* `sinks_cleanup_`. Keeping it out of
  `shuttle_sink` is deliberate — a cleanup hook is a property of the registration,
  not of every subscriber, and adding a `cleanup` method to `shuttle_sink` would
  force every existing sink to implement a body it never needs. Being revocable is
  not what the array marks; every target is revocable, and the array says where
  the cleanup of a revoked frame runs. `shuttle_sv_revoke_` routes by id to
  `dispatch_cleanup_`, which is silent for an id whose subscriber already left
  (nothing can be running) and an `error` for an id that was never registered
  that way (a broker/registry mismatch).
- Revocation cannot be pushed into an SV process the way it is into a C++
  coroutine: the C++ broker is inside the export call, so it has no continuation
  to resume. It still reaches SV, through the waits the framework owns: a
  `shuttle_c_wait_pub_` suspension is a weave `Event` wait with an abort leg, so
  cancelling the delivery unit cancels that wait and the entry answers
  `SHUTTLE_WAIT_CANCELLED` (see *wait_done suspends a plain SV process*). A
  callback suspended where weave cannot see it — a plain `#delay`, an `@` on an
  SV event — cannot be interrupted, and the revocation waits for its return.
  Either way the terminal state is the broker's decision, not the sink's: the
  hook (`revoke`) tells the callback *what* to stop for, and `deliver` publishes
  the frame's revocation flag (`FrameScope`) for the duration of the dispatch,
  so the target is counted `revoked` and the responder adapters drop the answer
  the callback may still have computed. Nothing in the SV API declares a
  terminal state.
- An error-level log line on the SV side never propagates back to C++: an import that the SV
  code called successfully returns successfully. Interfaces that need a strict
  error channel must return it explicitly (which is why `shuttle_c_subscribe_`
  and the publish imports answer with codes, and why `shuttle_publisher::publish_now`
  stays silent on failure while `publish_serial` / `publish_concurrent` log
  immediately — fire-and-forget async interfaces have no later moment to
  surface an error).

### wait_done suspends a plain SV process through a leaf weave wait

`shuttle_publication::wait_done()` needs to park an ordinary `initial`/`always`
process until a publication completes, and the mechanism is entirely weave's
public C++ API:

1. `shuttle_c_wait_pub_` asks `pub_state(pub_id)`; an already-terminal
   publication is answered without suspending.
2. `pub_check_self_blocked(pub_id)` runs before any suspension: a frame whose
   delivery chain is held by the very process waiting for it can never
   complete, so this ends the run through `weave::fatal` — the diagnosis and the
   wait graph reach the simulator log, and the wait never returns (an exception
   would only be catchable and turn the hang into a silent one).
3. Otherwise it registers a `pub_on_complete` hook that sets a private
   `weave::Event`, and suspends the calling SV process on
   `Event::wait()` — a leaf wait that weave allows without a task identity,
   which is exactly what a plain SV process is.
4. A positive `timeout_fs` bounds that same leaf wait
   (`Event::wait(weave::duration)`): weave answers `false` when the deadline
   expired and `true` when the event was set, so there is no deadline task to
   arm and no loser to cancel, and a flag already set — or set in the same tick
   — is never missed.
5. The wait's answer maps to the `SHUTTLE_WAIT_*` status: `false` means the
   deadline expired (`TIMEOUT`), otherwise `done_with_failures` means `FAILED`
   (the subscriber failure text comes from `shuttle_c_pub_error_`, an internal
   error from `shuttle_c_last_error_()`).
6. The event wait is also where a revocation reaches SV: when the caller is
   itself a weave task (an SV callback inside a delivery), `Event::wait()`
   registers an abort leg, so cancelling the delivery unit cancels this wait.
   The entry catches that `CancelledError`, re-raises the cancellation on the
   calling task — the SV callback cannot catch a C++ exception, so the re-raise
   is what interrupts the rest of it at its next C++-side wait — and answers
   `SHUTTLE_WAIT_CANCELLED`.

The completion hook exists because `pub_complete` runs its `on_complete` hooks
before setting the done event, so a woken waiter never observes an
intermediate "completed but SV process not yet signalled" state. The separate
facade entry `pub_wait` (used internally by the `SHUTTLE_TRIG_PUB` trigger, not
exposed as a DPI import) answers through `done_ev` / `wait_pub_timed` inside a
weave task context instead.

### SV waits and SV time are weave's, in femtoseconds

`shuttle_pkg` never reads the simulator clock. Absolute time is `weave_sv_now_fs()`, and a
duration is built with `weave_ns` / `weave_us` / `weave_ms` / `weave_s` / `weave_ps` /
`weave_fs`, so both sides of the boundary count femtoseconds — the unit `Meta::stamp` already
carries and the one `shuttle_c_wait_pub_`'s `timeout_fs` already takes. A `time` argument cannot
do that job: it crosses a scope boundary as a bare tick count in the **caller's** timeunit, so a
`timeunit 1ns` testbench passing `1_000_000` to this `timeunit 1ps` package asked for 1 ms, and
the deadline then mixed two units. Every shifted bound — `shuttle_mailbox::recv`,
`shuttle_ref_mailbox::recv`, `shuttle_call::recv` / `wait_for` / `wait_all` — is therefore
`longint timeout_fs`, 0 meaning wait forever; a `#delay` in SV code keeps its own unit suffix.

The three wakeup carriers (a mailbox queue, a reference mailbox queue, one call's reply slot) are
`weave_pulse`, weave's public SV half of `weave::Pulse`: `fire()` from the delivery side,
`wait_pulse()` or `wait_pulse_for(fs, hit)` from the waiter. Nothing is latched — a fire with no
waiter is gone — and that is what these designs want: the queue, or the call's `cancelled_` flag,
is the state, and the wait loop re-checks it after each wake with the deadline compared against
`weave_sv_now_fs()`. So `hit` answers "the wait ended early", never "a frame arrived": a push and
the deadline can land in the same time slot, and the old status flag could not tell them apart.

`close()` and `cancel()` close the pulse. `weave_pulse::close()` never suspends — it releases the
waiters parked at that moment and destroys the id right there, or hands it to the last one out —
so both verbs stay nonblocking functions (`cancel()` is also reached from `revoke()`), and the
event is released with the state it woke instead of lingering for the rest of the run. The
delivery side keeps its own verb: a push or a reply that arrives after the close still queues,
because `fire()` on a closed pulse is a no-op and the queue — not the event — is the state.

### An SV-side trigger condition

`SHUTTLE_TRIG_SV` is the one kind whose condition is code the user writes in SV: the publish path
(`shuttle_trig_scalars_`) puts the object's registry id in `trig_arg`, and `build_trigger` turns it
into a lambda that calls
`wait_sv_trigger(id)` — a `SvScopeGuard` plus the export `shuttle_sv_trigger_wait_`, nothing else.
So the trigger object, the release latch and `fire()` all stay in SV; only an integer crosses.

An interface edge is this kind with the edge as the condition. The `*_watch_class` macro writes two
classes: an interface wrapper that holds the vif and an `after(n)` that builds triggers, and the
trigger it returns — a `shuttle_trigger` subclass that registers itself in its constructor
(`kind_ = SHUTTLE_TRIG_SV`, `arg_ = id_of_`), holds the count, and overrides `wait_ready()` with
`repeat (count_) @(posedge vif_.clk)`. The count is an argument of `after(n)`, not of the type or of
`shuttle_trigger`: one wrapper serves every count, and every call is a new trigger with its own
sticky flag and `fire()`. No shared base class exists for the edge family — the two lines it would
save per macro (registration, the repeat) are not worth a public type users never name: the
generated class names its own condition directly. Nothing runs between frames: the edge is waited in
the delivery process of the frame that needs it, so there is no producer process and no per-edge DPI.
The cost is the cancellation boundary, and it is real: a revoked frame settles at once and never
delivers, but the parked wait ends only when the edge (or a `fire()`) arrives. `after_edge(weave_edge)`
keeps `Edge::wait()` and therefore a cancellable wait — that is why the built-in trigger kinds stay
on the C++ path.

### VCS 2018.09 constraints

- `small`, `edge` and `bind` are reserved words (Verilog-AMS keywords) and
  cannot be identifiers; `shuttle_trigger` names its field `edge_name_`
  accordingly, and error locations often point at the adjacent token.
  `release` is reserved too, which is why the lifetime verb on an SV
  `shuttle_trigger` is `drop()`.
- Methods cannot be overloaded inside a class — a second `after_edge` fails
  with `Error-[IPD] Identifier previously declared as Function`, which is why the
  edge form is a factory method on the wrapper (`w.after(n)`) rather than an
  overload of a static one.
- A class is a type only once its declaration has been read: naming it in a method
  declared above it fails with `Error-[SE] Syntax error ... Token 'X_trigger' not
  recognized as a type`. The watch macros therefore emit `_<CLASS>_trigger_` before the
  wrapper, and use token pasting (`` `` ``, LRM-2001) for the second name instead of
  a nested class — not every tool of this vintage accepts one.
- A class in a package may name an interface type only if the interface is
  compiled before the package; `virtual IF` members then work there (verified).
  That is what makes the `*_watch_class` wrappers usable from a package or an
  agent instead of a module-scope `always`.
- An inline `new(...)` in an argument list does not parse — `f(new("x"))` fails
  with `Error-[SE] Syntax error ... token is '('`; allocate first
  (`weave_edge e = new("clk");`) and pass the handle. The trigger examples
  therefore always use a named local, never `after_edge(new("clk"))`.
- The `svdpi.h` of this vintage has no `svCreateArray`, which is what forced
  the reverse-pull payload protocol; VCS also rejects unpacked arrays as
  function return types (hence `output byte b[]`) and local functions inside
  packages (hence `shuttle_register_` is a package function with an
  internal-marking name).
- In-package exports work on VCS (verified); if a target simulator rejects
  them, the two export entries move into a module — the protocol is unchanged.
- simv's stderr is swallowed inside the docker-shimmed vcs container: debug
  with `$display` or logs written under the repo's `build/`, not by watching
  stderr.
- The container identity-mounts `~/workspace`, so `/tmp` is invisible to the
  simulator; probe and run directories (e.g. `svdpi_work_*`) live inside the
  repo, which `tests/run-eda.sh` already arranges.
- The docker shim resolves shared libraries through the environment xmake
  prepared; running simv by hand with a self-assembled `LD_LIBRARY_PATH`, or
  copying/symlinking `libweave`/`libsimlog`/`libspdlog` next to simv, breaks
  resolution instead of fixing it. `xmake run` is the supported entry.

## The systemc backend is the broker without an external subscriber channel

`src/backend/systemc/bridge.cpp` implements the same seven
`detail::backend` entries (plus `FrameScope`) as a set of contract stubs:

- `available()` returns `false`: the build has no external subscriber channel.
- `dispatch` / `dispatch_nb` / `revoke` throw `std::logic_error` — unreachable
  in a correct configuration, but every entry must have a definition (switching
  backends is switching directories, not interfaces), and a throw fails fast
  where a missing definition would only fail at link time.
- `note_retired_delivery()` is a no-op and `take_retired_delivery()` is
  constantly `false`: no SV registry exists to report an in-flight unsubscribe.
  `frame_revoked()` is likewise constantly `false` — no delivery in this build
  can belong to a revoked frame.
- `FrameScope` is a pair of no-ops: nothing here needs frame-scoped answer
  dropping, because nothing here can answer.
- Simulation time never passes through the backend, and shuttle owns no clock:
  `Meta::stamp` and all timeout arithmetic read `weave::now()` directly
  (under systemc, weave's own port reads `sc_time_stamp()`), so no backend can
  disagree about what time it is.

The broker is unaware of which backend it runs on: pure-C++ usage is identical
under both. The asymmetry that remains is visible only in the build — the
svdpi directory (and `shuttle_pkg.sv`) does not compile under systemc, so
external-subscriber code paths have no existence there at all.

## Handle identity across the boundary is two one-way allocations

Crossing the DPI boundary never exchanges object references — only integers,
each allocated on one side and echoed back by the other:

| Handle | Allocated by | Stored by | Returned via |
| --- | --- | --- | --- |
| `sv_sid` (subscriber) | `shuttle_registry_::add_` (SV) | broker `Subscriber::handle` (opaque) | `shuttle_sv_dispatch_` / `shuttle_sv_dispatch_nb_` first argument |
| `pub_id` (publication) | the broker at publish time (`PubState::id`) | `shuttle_publication::pub_id_` (SV) | every `shuttle_c_pub_*` / `shuttle_c_wait_pub_` call |

The only genuinely per-process state on the C++ side of the boundary —
`g_frame`, the retired-delivery flag, the last-error string — is safe as plain
globals for the same reason the pull protocol is: the single-active-process
contract guarantees at most one simulation process is inside C++ bookkeeping
at any moment, so no locking and no `thread_local` is needed. Chain ownership
and the self-wait diagnosis built on top of it belong to the broker layer and
live in architecture.md, not here.

## Adding a backend means implementing seven entries

A new backend is a new directory `src/backend/<name>/` whose `bridge.cpp`
provides the seven entries declared in `src/backend/backend.hpp`:

| Entry | Contract |
| --- | --- |
| `available()` | Whether this build has an external (SV) subscriber channel. |
| `dispatch(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | Blocking delivery of `serial`/`concurrent`, called in a weave task context; `handle` is the backend-side number the subscriber received at registration, passed through without interpretation; the meta fields are forwarded verbatim so `Meta` is identical in both languages. |
| `dispatch_nb(...)` | Delivery for `publish_now`, called in the publisher's process context; must not block at all. |
| `revoke(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | Runs the cleanup hook of a delivery that is in flight (revocation of an external subscriber). Called in the revoking process, never in the cancelled one; must not block or consume time. |
| `note_retired_delivery()` / `take_retired_delivery()` | The unsubscribe feedback channel: the backend sets a flag when a dispatch finds its target already unsubscribed; the broker collects it after the call to record the delivery as retired. |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | The revocation fact, published by the broker rather than reported by the backend: `Broker::deliver` constructs a `FrameScope` over the frame's `revoke_requested` around `dispatch` / `dispatch_nb`, and the backend exposes it through `frame_revoked()`. The scope is keyed by the delivery task (`weave::current_task()`), not held in one process-wide slot: several blocking entries can be suspended at the same time and resume in neither LIFO nor FIFO order, so each task reads the flag of its own frame. Scoped values nest within a task, so a delivery triggered from inside a callback restores the outer one on return. One reader: the SV responder adapters (withhold an answer). It never settles a target — the broker does that from its own slot, which is what makes the outcome the same for a callback weave could and could not interrupt. |

Neither the broker nor the header changes when a backend is added — unless the
new backend cannot provide delivery at all, in which case the contract itself
is the wrong shape. Time is deliberately not part of this contract: simulation
time is owned by weave, and the broker reads `weave::now()` directly.

The same directory split applies at every level: DPI-C surface, external
facade, `detail::backend` implementation, and SV package sources stay inside
the backend's own directory (or `sv/`) and never enter `backend.hpp` or the
public headers.

### svdpi is the only FFI-carrying backend, and there will never be a second one

Only svdpi has a foreign-function interface to maintain: it is the sole
backend with an external caller, so `dpi.cpp` (the DPI surface) and
`facade.cpp` (the external facade and FFI error channel) live in the svdpi
directory and the systemc build does not compile them. The price is an
explicitly accepted, permanent asymmetry: the svdpi directory sees broker
internals (`broker/broker.hpp`) because `facade.cpp` must orchestrate
preflight, envelope construction, and target-set snapshots, while the systemc
backend knows the broker only through the seven-entry narrow port above. A
future backend with external subscribers would follow the svdpi arrangement —
its own FFI surface in its own directory — and the seven-entry contract would
still be the only face the broker sees.

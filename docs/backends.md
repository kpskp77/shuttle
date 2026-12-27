# Backends

A backend is the part of Shuttle that runs the external subscriber channel for a simulation
environment. It implements the port in `src/backend/backend.hpp`: seven functions plus
`FrameScope`. That port is the whole boundary between broker and backend. The broker chooses
targets, serial chains, delivery policy, waits, revocation and terminal accounting; the backend
only delivers a selected frame to an external callback and reports the two facts the broker cannot
observe from its side — a target that left before delivery, and the revoked flag of the frame in
flight.

Shuttle ships two implementations. `svdpi` has an external subscriber channel and carries
callbacks into SystemVerilog. `systemc` has no external subscriber channel: pure C++ behaves
identically, and the port's delivery entries are contract stubs. The DPI symbols, SV package,
payload transfer, scope handling and registry behind `svdpi` are its private implementation.
They are not the backend interface and must not leak into `backend.hpp` or another backend.

## The port contract

| Entry | Contract |
| --- | --- |
| `available()` | Whether this build has an external (SV) subscriber channel. |
| `dispatch(...)` | Blocking delivery for `serial` / `ordered` / `unordered`, called in a task context: run the external callback for the selected frame. `handle` is a backend-side number allocated at registration; the broker stores it and passes it back without interpreting it. The meta fields are forwarded verbatim so `Meta` is identical in both languages. |
| `dispatch_nb(...)` | Delivery for `publish_now`, called in the publisher's process context; must not reach a blocking point. |
| `revoke(...)` | Run the cleanup hook of a delivery that is still in flight. The broker calls it synchronously from the revoking process, never from the cancelled one; it must not block and must tolerate a delivery that has already left. Returns 0 on success; a nonzero status is recorded as a `Failure` and settles the target `failed`. |
| `note_retired_delivery()` / `take_retired_delivery()` | The in-flight unsubscribe channel: the backend raises the flag when a dispatch finds its target already unsubscribed; the broker collects it after the call and records the delivery as retired. |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | The broker installs the frame's revoked flag around `dispatch` / `dispatch_nb`; the backend exposes it through `frame_revoked()`. The scope is keyed by delivery task (`weave::current_task()`), not by process: parked deliveries resume out of order, so each task must read its own frame. Scopes nest within one task and restore the outer one on return. The SV reply path reads it to withhold an answer; it never settles a target — the broker settles from its own slot. |

Simulation time is not part of the contract. The broker reads `weave::now()` directly, so no
backend can disagree about what time it is. The same goes for routing, type matching, chains,
`publish_now` policy, waits, revocation decisions and completion counters: the backend sees one
selected external delivery, never the policy behind it.

## The two implementations

|  | svdpi | systemc |
| --- | --- | --- |
| External channel | SV callbacks across DPI | none |
| `available()` | `true` | `false` |
| `dispatch` / `dispatch_nb` / `revoke` | implemented by `bridge.cpp`, forwarded into the SV package | throw `std::logic_error` |
| Retired feedback | the SV registry reports a target removed before dispatch | `take_retired_delivery()` is always false; `note_retired_delivery()` is a no-op |
| `FrameScope` / `frame_revoked()` | active for the delivery task | `frame_revoked()` is always false; construction and destruction are no-ops |

In `src/backend/svdpi/`, only `bridge.cpp` implements the port. `facade.cpp` orchestrates the
external calls on the broker side, `dpi.cpp` holds the DPI-C surface, `svdpi_internal.hpp` carries
directory-private declarations, and the SV half lives in `sv/shuttle/shuttle_pkg.sv`. How a
payload crosses, how scopes are fixed and how an integer handle maps to an SV object all stay
inside that directory. A future backend with an external channel can use a completely different
transport; the broker and `backend.hpp` do not change.

`src/backend/systemc/bridge.cpp` provides the contract stubs. `dispatch`, `dispatch_nb` and
`revoke` throw `std::logic_error` because a correct configuration never reaches them, while a
missing definition would only fail at link time. The systemc build compiles neither the svdpi
directory nor `sv/shuttle/shuttle_pkg.sv`. Pure C++ publish, subscribe, waits and counters are
identical under both builds because those paths belong to the broker, not to a backend.

## Selecting a backend at build time

The `xmake.lua` option `backend` defaults to `svdpi`; the other value is `systemc`. It selects
exactly one directory, `src/backend/<backend>/**.cpp`. Core sources are enumerated separately, so
no rule ever compiles both backends into one library. There is no `SHUTTLE_BACKEND_*` macro and no
conditional compilation in a backend translation unit; the two backend directories never include
each other and cannot see each other's symbols. `weave` and `simlog` are required with the same
`backend` configuration as shared libraries, so shuttle and its dependencies always use the same
simulation backend.

A new backend is a new directory implementing the port. The contract in `backend.hpp` stays
unchanged unless a backend cannot provide delivery through it at all; the steps are in
[adding a backend](contributing/backends.md).

## Handles and boundary state

Across a backend with an external channel, no object reference is exchanged — only integers, each
allocated on one side and echoed back by the other:

| Handle | Allocated by | Stored by | Returned through |
| --- | --- | --- | --- |
| Subscriber handle | the backend at registration | broker `Subscriber::handle`, opaque | the `handle` argument of `dispatch` / `revoke` |
| `pub_id` | the broker at publish time | the external publication object | publish, wait and query entries |

Boundary-side process state can be plain globals for a reason that holds for every backend: the
single-active-process contract guarantees at most one simulation process is inside C++ bookkeeping
at any moment, so no lock or `thread_local` is needed. Chain ownership and self-wait diagnosis
belong to the broker layer and live in [architecture.md](architecture.md), not here.

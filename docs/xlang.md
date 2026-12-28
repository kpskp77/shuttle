# External language interfaces

Shuttle is a C++ broker. It has no simulation backend of its own: weave provides the simulation
kernel (time, tasks, events), and shuttle reaches it only through weave's public API. Switching
between weave's `svdpi` and `systemc` simulation backends therefore changes nothing in shuttle's
code or interface.

The other direction is different: other languages need to publish to, subscribe to and receive
callbacks from the broker. Shuttle owns that boundary and calls it an **external language
interface**. SystemVerilog over DPI is the interface that ships today; another language such as
Python would be another interface, not another backend. Several interfaces can be compiled into the
same library and be active in the same run: the broker stores each external subscriber's language
table, so an SV publish can reach a Python subscriber and a Python publish can reach an SV
subscriber through the ordinary routing. An interface implements the `detail::xlang::Language`
table in `src/xlang/xlang.hpp`: `dispatch`, `dispatch_nb` and `revoke`, plus the shared
`FrameScope` / `frame_revoked()` scope that `src/xlang/xlang.cpp` implements for every
language. The broker chooses targets, serial chains, delivery policy, waits, revocation and
terminal accounting; the interface only delivers a selected frame to an external callback and
reports the two facts the broker cannot observe from its side — a target that left before delivery,
and the revoked flag of the frame in flight.

Broker-side orchestration of external calls is shared as well: the entries without a public C++
API — byte-frame publish, external-subscriber lifecycle, per-`pub_id` queries, completion tracking
and revocation — live in `src/xlang/broker_facade.hpp/.cpp`, outside every language directory.
Operations that already have a public entry point (batch waits, quiescence, bulk revocation) are
called directly from the adapter through `<shuttle/publication.hpp>`. A language directory keeps
only the translation between that shared facade and its own FFI: type conversion, handles and
registry, payload transfer, scope handling and its error channel. Language-specific details such
as the DPI symbols, the SV package, payload transfer, scope handling and the SV registry behind
`src/xlang/sv/` are private to it. They are not part of the port and must not leak into `xlang.hpp`
or another language directory.

## The port contract

| Entry | Contract |
| --- | --- |
| `Language::dispatch(...)` | Blocking delivery for `serial` / `ordered` / `unordered`, called in a task context: run the external callback for the selected frame. `handle` is a language-side number allocated at registration; the broker stores it and passes it back without interpreting it. The meta fields are forwarded verbatim so `Meta` is identical in every language. Returns `true` when the interface found the target already unsubscribed and dropped the delivery; the broker records that delivery as retired. |
| `Language::dispatch_nb(...)` | Delivery for `publish_now`, called in the publisher's process context; must not reach a blocking point. Returns `true` for an already-unsubscribed target, like `dispatch`. |
| `Language::revoke(...)` | Run the cleanup hook of a delivery that is still in flight. The broker calls it synchronously from the revoking process, never from the cancelled one; it must not block and must tolerate a delivery that has already left. Returns 0 on success; a nonzero status is recorded as a `Failure` and settles the target `failed`. |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | The broker installs the frame's revoked flag around `dispatch` / `dispatch_nb`; an interface exposes it through `frame_revoked()`. The core implements the scope keyed by delivery task (`weave::current_task()`), not by process: parked deliveries resume out of order, so each task must read its own frame. Scopes nest within one task and restore the outer one on return. The SV reply path reads it to withhold an answer; it never settles a target — the broker settles from its own slot. |

Simulation time is not part of the contract. The broker reads `weave::now()` directly, so no
interface (and no simulation backend) can disagree about what time it is. The same goes for
routing, type matching, chains, `publish_now` policy, waits, revocation decisions and completion
counters: the interface sees one selected external delivery, never the policy behind it.

## The SV implementation

`src/xlang/xlang.cpp` is the shared core half of the port: it implements `FrameScope` and
`frame_revoked()` for all languages, and `src/xlang/broker_facade.cpp` is the shared broker-side
facade for all external calls. In `src/xlang/sv/`, `bridge.cpp` defines the SV `Language` table
and forwards into the SV package, `dpi.cpp` holds the DPI-C surface and the SV error channel,
`sv_internal.hpp` carries directory-private declarations and the SV frame-pull channel, and the
SV half lives in `sv/shuttle/shuttle_pkg.sv`. How a payload crosses, how scopes are fixed and how
an integer handle maps to an SV object all stay inside that directory. A future language reuses
the shared facade and keeps only its own transport, bridge and FFI; the broker and `xlang.hpp` do
not change.

An external interface is compiled only when the build selects it. A build with no interface
selected — including every `backend=systemc` build — adds no interface sources and poses no
language-package requirement of its own; the shared port in `xlang.cpp` and the shared facade in
`broker_facade.cpp` are always compiled, and a program can only reach a language table it
registered a subscriber through.

## Several languages in one run

The broker stores a pointer to the owning `Language` table in each external `Subscriber`. A
delivery reads that table and calls its entry; routing, snapshots, chains and counters stay
language-neutral. Registration passes the table together with the handle's language, so a new
language needs no central registration list or build switch: its bridge hands the table to the
shared facade, which passes it to `Broker::register_sub` when registering an external subscriber.

Across external languages, no object reference is exchanged — only integers, each allocated on one
side and echoed back by the other:

| Handle | Allocated by | Stored by | Returned through |
| --- | --- | --- | --- |
| Subscriber handle | the language table at registration | broker `Subscriber::handle`, keyed with the language table, opaque | the `handle` argument of that table's `dispatch` / `revoke` |
| `pub_id` | the broker at publish time | the external publication object | publish, wait and query entries |

Subscriber handles are per language, so the broker's external subscriber table keys them by
`(language table, handle)`; two languages cannot collide. `pub_id` is assigned by the broker and is
unique across languages.

Boundary-side process state can be plain globals because the single-active-process contract
guarantees at most one simulation process is inside C++ bookkeeping at any moment, so no lock or
`thread_local` is needed. Chain ownership and self-wait diagnosis belong to the broker layer and
live in [architecture.md](architecture.md), not here.

## Build selection

`xmake.lua` has two build options. `backend` (`svdpi` or `systemc`, default `svdpi`) selects
weave's simulation backend and is forwarded to the `weave` and `simlog` packages, so shuttle and its
dependencies always share one simulation backend. `xlang` selects the external language
interfaces compiled into the library: `auto` (default) enables `sv` for `backend=svdpi`, `none`
enables none, and a comma-separated list (currently `sv`) enables those interfaces. `backend=systemc`
has no simulator and therefore builds no external interface regardless of `xlang`, and its build
does not require the `svdpi` package. A disabled interface adds no source files and no package requirement
to shuttle; with `svdpi` and `sv` enabled, `src/xlang/sv/*.cpp` is compiled and `svdpi` is
required. There is no `SHUTTLE_BACKEND_*` macro, no conditional compilation inside a language
directory, and language directories never include each other or see each other's private symbols.

The saved recipes pass both options: `just` recipes for local SystemC runs use
`--backend=systemc --xlang=none`, and recipes for the simulator use
`--backend=svdpi --xlang=sv`.

A new external language is a new directory implementing the port; the steps are in [adding an
external language](contributing/xlang.md).

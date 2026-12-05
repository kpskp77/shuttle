# AGENTS.md

Constraints for changes in this repository. Rules only: no rationale, no mechanism descriptions, no
file maps — those live in [architecture.md](docs/architecture.md) (design decisions),
[backends.md](docs/backends.md) (backend and DPI protocol), [README](README.md) (positioning),
and in the header comment of the file a rule names.

**Rule = one imperative constraint you can check against a diff.** If a sentence explains *why*, it
belongs in `docs/architecture.md`, not here.

## The premise

Shuttle is a typed publish-subscribe broker inside an EDA simulation environment; all concurrency
orchestration is delegated to weave. **A simulation process is a coroutine, not an OS process**:
exactly one runs at a CPU instant, it suspends only at explicit weave blocking points, and it is
never preempted. Every guarantee below follows from that model — when no rule covers your case,
derive the answer from the model instead of guessing. Never design against preemptive threading:
no locks, no atomics, no threads anywhere in the broker.

## Guarantees (every change)

- Broker state (`topics` / `subs` / `pubs`) stays lock-free plain data; no `std::mutex`,
  `std::atomic`, spinlock or `std::thread` in `src/`.
- Simulation time is weave's: read `weave::now()`.
- One registration = one subscriber = one entry, decided by the registering call (`subscribe(fn)`
  vs `subscribe(nb(fn))`; `shuttle_subscribe` vs `shuttle_subscribe_nb`; bare `serve` handler vs
  `nb(handler)`).
- `publish_now`'s synchronous segment invokes nonblocking entries only; blocking targets are
  partitioned out before the loop (`dispatch_now`). Delivery never picks an entry by any parameter.
- `defer` reuses `publish_serial`'s serial chain; background order on a topic equals enqueue order.
  Immediate frames hand off the chain tail inside the publish call; delayed frames hand off only
  after `wait_trigger` returns, inside the delivery task.
- Chain-tail handoff goes through `chain_join(topic, key, mine)` in both chains (topic chain and
  per-subscriber `sub_chains`); capture the tail link at enqueue, never read the chain at
  completion. A frame joins exactly once, chosen by `queued = trig.immediate()` — an empty tail means
  "nothing in flight", not "not joined yet". `ChainLink::task` is set once, from the handle
  `weave::create_task` returns, and never cleared; it is the release signal itself (`await_chain`, no
  separate event). `Broker::remove_sub` erases the id's tail slot.
- Self-wait diagnosis (`detail::check_self_blocked`) runs before the suspension in
  `Publication::wait()` / `wait(timeout)` / SV `shuttle_c_wait_pub_` — never at enqueue. It ends the
  run through `weave::fatal`; no exception type for it exists or is added (`catch` would only turn
  the diagnosis into a silent hang).
- Batch waits (`wait_topic` / `wait_all` / `shuttle_c_wait_topic_` / `shuttle_c_wait_all_`) take
  the `Broker::active_pubs` snapshot at the call, wait only for that set, and never exclude the
  caller's own frame. `wait_all` in a delivery and `wait_topic` whose pattern matches the frame
  being delivered end through `weave::fatal` from `check_batch_self_wait`, before any suspension;
  an unrelated topic is allowed. The diagnosis reads `PubState::units` and `sync_owner` (set only
  around `publish_now`'s synchronous segment), never a global delivery stack and never a
  `current_task()` call in `deliver`.
- Quiescence (`quiesce_topic` / `quiesce_all` / `shuttle_c_quiesce_topic_` / `shuttle_c_quiesce_all_`)
  loops over fresh active-set snapshots until a pass sees an empty matching set; it never waits on
  one snapshot, and the empty check and return have no suspension point between them. The timed form
  returns false when the deadline expires with a matching frame still active; the untimed form
  returns nothing. Reuse `check_batch_self_wait` and `check_self_blocked` on every pass; a delivery
  callback calling `quiesce_all`, or `quiesce_topic` covering its own frame, is fatal.
- Unsubscribe-during-flight is terminal state `retired` from both sources: C++
  (`Subscriber::removed`, checked in `deliver` before the kind dispatch) and SV (registry
  `retired_[id]` → `shuttle_c_sub_retired_` → `take_retired_delivery()`). It counts into `dropped`,
  never into `delivered`, and produces no `Failure`. No backend-specific terminal states.
- Revocation is a second terminal-state source for an in-flight frame, not a delivery path:
  `settle_target(pub, idx, end)` is the only producer, a target settles at most once, and
  `dropped = retired + skipped + failed + revoked` holds at topic and subscriber level
  (`Topic::dropped()`, `Subscriber::dropped()`); a frame's `finished` counts settled targets and
  must reach `target_count`, which is `subscriber_count()` plus the defer section.
- `Publication::revoke()` is nonblocking and idempotent (false when already terminal or already
  revoking); a pending or queued target settles `revoked` at once, a running one gets the cleanup
  hook and then `Task::cancel` on its delivery unit, never "let the active callback finish". A
  `serial` frame has one unit, so targets behind the active one settle `revoked` through the
  backfill path. Completion still goes through `target_finished` / `pub_complete`.
- `revoke_topic(pattern)` matches the concrete topic name of the in-flight snapshot
  (`PubState::topic_view`, `Broker::active_pubs`, erased in `pub_complete`), never future publishes,
  retained values, topic sequences or topic lifetimes; the snapshot is copied before revoking. Both
  bulk forms return the count they newly moved into revoking (0 on a repeat call) and never wait.
- The cleanup hook is a property of the registration (`subscribe_with_cleanup` /
  `shuttle_subscribe_with_cleanup`; `serve_with_cleanup` is the same hook on a responder), blocking
  entries only, invoked only for targets `active` at
  revocation time, synchronously in the revoking process and before the cancel; it receives the
  frame payload, must not block, must be idempotent, and its failure is a `Failure` on the frame
  without stopping the revocation. SV `shuttle_serve::with_cleanup` is that hook on a responder
  (`shuttle_cleanup_responder`, blocking shape only); a service that answers asynchronously keeps
  using the manual `shuttle_cleanup_sink` composition, and neither form is preferred.
- Nothing on the SV side declares a terminal state. A revocation reaches an SV callback as a
  cancelled wait (`shuttle_c_wait_pub_` → `SHUTTLE_WAIT_CANCELLED`, then the cancellation is
  re-raised on the calling task); the broker settles the target `revoked` from the slot the
  revocation marked (`TargetSlot::revoke_seen`), and publishes the frame's `revoke_requested` for
  the duration of the dispatch (`backend::FrameScope` → `frame_revoked()`) only so the responder
  adapters can skip the reply. A callback weave cannot reach (a plain SV `#delay`) is still counted
  `revoked`, and its answer is still dropped. No `shuttle_delivery_revoked`, no
  `note_/take_revoked_delivery`, no user-called DPI entry for a terminal state.
  `shuttle_cleanup_sink` is a separate interface class — `shuttle_sink` gains no `cleanup`.
- Revocation interrupts a delivery unit only at a weave blocking point: never cancel through
  `weave::shield` (the shielded task runs to completion), a callback inside a region weave cannot
  see (a foreign blocking call, the tail after its last blocking point) runs on and still settles
  `revoked` because the revocation was accepted while it was active, and the cleanup hook runs
  before any cancel — so a hook must tolerate its callback still running.
- `publish_now`'s synchronous segment is a target list like any other: it is tracked in
  `Broker::active_pubs` and its remaining targets settle `revoked` when a callback revokes the frame
  it is part of, so the publisher's own stack is the only place such a revocation can originate
  (there is no delivery unit to cancel from elsewhere). The handle additionally forwards revocation
  to `PubState::deferred_pub` and merges its counts back on completion. `Requester::call()` is never
  cancelled implicitly: `Call::revoke()` / `shuttle_call::revoke()` is the explicit verb and does
  both halves (`publication().revoke()` + `cancel()`) in one step, returning the frame's answer.
- Target set = name ∩ type, fixed at snapshot (`match_subs`). Type-disjoint subscribers are not
  targets: no `target_count`, no delivery unit, no `dropped`. Typed subscribers never receive
  `raw_ops` frames (`deliver` throws `PublishError`).
- An empty `filter_tag` matches every tag, but no user-facing entry point accepts one. The SV
  wildcard spelling is `"*"` (subscription side only: `svdpi` maps it to the empty internal
  filter) and every `shuttle_c_*` tag argument rejects `""`; a publication names one type, so it
  rejects both. SV entry points (`shuttle_subscribe`, `shuttle_subscribe_nb`,
  `shuttle_subscribe_with_cleanup`, `shuttle_mailbox::new`) take `type_tag` as a required
  argument, and where it may be omitted it defaults to `$typename(T)`, never `""`. Only the byte
  verbs (`subscribe_bytes`, `mailbox_bytes`) reach an empty filter from C++; the broker spells it
  `*` in the `shuttle.sub` registration line.
- `finished` advances per target only in `Broker::target_finished()`; every terminal path goes
  through it, including the backfill of unattempted targets (unit-level failure, revocation). The
  one exception is the `publish_now(defer)` merge, which adds the deferred chain's `target_count` in
  one step when that chain completes, because those targets never get a slot of their own.
  Zero-target publishes complete immediately (`publish_serial` short-circuits).
- Wildcards appear in subscription patterns only. Validate names/patterns in `check_topic_name` /
  `check_pattern` before building any state; `now_preflight` validates before the policy decision.
  Read-only queries do not validate.
- Replies go through `detail::pub_now` with `NowPolicy::skip`; never `publish_serial`. A response
  topic is an ordinary topic to the broker: blocking entries may register on it and are simply
  never reply targets (counted in `skipped()`/`dropped()`); reply watchers use `nb()` and tell
  replies apart by `Meta::corr_id`. `dispatch_now` keeps the `kMaxNowDepth` reentrancy bound.
- `SHUTTLE_TRIG_EDGE` passes an edge name, never an event id; waits go through `Edge::wait()` /
  `Pulse::wait()` in C++ and `weave_edge` / `weave_pulse` in SV, never a weave identifier
  carrying weave's trailing-underscore convention. No `shuttle_event` / `shuttle_c_event_*` /
  `SHUTTLE_TRIG_EVENT` resurrection.
- SV code reads time only through `weave_sv_now_fs()` and builds durations only with
  `weave_ns` / `weave_us` / `weave_ms` / `weave_s` (plus `weave_ps` / `weave_fs`): no `time`,
  `realtime`, `$time` or `$realtime` in `sv/`, and every shifted/blocking bound is a
  `longint ..._fs` argument (`0` = wait forever). A `#delay` in SV code keeps its own unit
  suffix (`#(10ns)`), because a bare number is read in the module's timeunit.
- An SV-side trigger (`SHUTTLE_TRIG_SV`: a constructed `shuttle_trigger`, a subclass overriding
  `wait_ready()`, a generated edge trigger) keeps its condition in SV: only
  the registry id crosses in `trig_arg`, the wait is entered on demand through the export
  `shuttle_sv_trigger_wait_` in the frame's own delivery process, and `fire()` (deliver) stays
  distinct from `Publication::revoke()` (settle without delivering). Built-in kinds keep their
  weave-visible waits (`weave::sleep`, `pub_wait`, `Edge::wait()`); an override's native `@` is
  never required to be cancellable.
- `Mailbox` / `Requester` stay header-only with zero broker state; the mailbox entry is
  nonblocking, bounded mailboxes reject `OverflowPolicy::block` at construction, and overflow
  accounting uses `overflowed()` vs `Subscription::dropped()` as the two existing channels. The SV
  mailbox is pure SV (`shuttle_subscribe_nb` + weave events) — no DPI entry for it.
- Object references cross the boundary as a 4-byte internal id: the only user-facing surface is
  `shuttle_ref_publisher` / `shuttle_ref_mailbox` / `shuttle_ref_subscription` (+ the
  `shuttle_ref_sink` / `shuttle_ref_sink_nb` / `shuttle_ref_cleanup_sink` callbacks and the
  `::blocking` / `::nonblocking` / `::with_cleanup` factories), tagged `$typename(T)`; the id table is
  internal, ids are monotonic and never reused, and `free(obj)` / `clear()` are the only lifetime
  verbs — no user-facing `alloc`, no id→object lookup, no id-table access, no DPI entry, no broker
  state. A reference inside a value message rides the ordinary codec surface
  (`shuttle_ref_codec #(T)` behind a typedef, used with `` `shuttle_field ``): no
  `shuttle_ref_requester` / `shuttle_ref_serve` exists, and none is added.
- Diagnostics go through simlog module loggers, all eight declared in
  `include/shuttle/detail/trace.hpp` (`shuttle.broker`, `shuttle.sub`, `shuttle.dispatch`,
  `shuttle.pub`, `shuttle.trigger`, `shuttle.svdpi`, `shuttle.mailbox`, `shuttle.requester`);
  `sv/shuttle_trace.svh` mirrors the five the SV side writes with the same names (`trace_pub_()`,
  `trace_sub_()`, `trace_trigger_()`, `trace_mailbox_()`, `trace_requester_()`), so one
  `SIMLOG_LEVEL` rule addresses
  both halves — no separate `shuttle.sv.*` subtree, no second definition site. No `printf` /
  `std::cout` / `std::cerr` / `$display` / `$error` for diagnostics, no
  second sink: a failure is an `error`-level line on the logger that owns the path (the run script
  fails a run carrying one), `$fatal` only where the run cannot continue, and test pass markers
  keep their own `$display`. An SV registration is reported once, by the broker's
  `register_sub` (`shuttle.sub`, handle spelled `sv sid N`); `shuttle_register_` / `unsubscribe()` in
  `sv/shuttle_subscription.svh` add no line of their own. `debug` for lifecycle and failure
  diagnosis, `trace` for hot-path bookkeeping; C++ arguments stay cheap (ids, views), never a
  pre-built string. In SV the text is `$sformatf`-built at the call site, so a line only goes where
  it is worth formatting.
- Exception classes have out-of-line definitions (a key function) — header-only exceptions break
  cross-DSO `catch` in simv with `undefined symbol`.
- SV packing is `{>>{...}}` (declaration order, MSB-first per field), matching the C++ `Writer`
  big-endian byte order; strings carry a 32-bit length prefix. Never `{<<{...}}`.
- Call `shuttle_pkg` exports only under `SvScopeGuard`; never call weave's exports directly.
- `add_headerfiles` in `xmake.lua` stays `include/(shuttle/**.hpp)` — a narrower glob silently
  drops `detail/abi.hpp` from installed packages.
- Backend selection is the `src/backend/<backend>/` directory enumeration in `xmake.lua` only: no
  `SHUTTLE_BACKEND_*` macros, no cross-backend includes. A new backend defines the seven functions
  of `src/backend/backend.hpp` (`available`, `dispatch`, `dispatch_nb`, `revoke`,
  `note_retired_delivery`, `take_retired_delivery`, `frame_revoked`) plus `FrameScope`'s constructor
  and destructor, and changes nothing else in the broker.

## Build and verify (mandatory after changes)

After **every** change run the narrowest recipe that covers it, and `just test-all` when the broker
core, dispatch, the DPI surface or a public header changed:

```bash
just example-all   # examples on both backends (systemc locally, VCS under the simulator)
just test-all      # full suites, both backends: tests/*.cpp + tests/shuttle_tests*.sv
```

- Broker core, dispatch, public headers, or DPI surface changed → `just test-all`, both backends.
- Example-only changes → `just example-all` suffices.
- Without VCS, `tests/run-eda.sh` printing `[svdpi-test] skipped` and returning 0 counts as a
  compile-only pass.
- Run simv only through `xmake run`; never add `add_rpathdirs` / `LD_LIBRARY_PATH` hacks for
  external or absolute paths (the repo's own `add_rpathdirs("$ORIGIN")` idiom is the exception), and
  never copy/symlink `libweave`/`libsimlog`/`libspdlog` into a build directory.

## Definition of done

- The recipes above pass (or the narrower one this change requires).
- Only the files you changed were formatted (see below).
- A changed public header compiles standalone under C++17 with `-Wall -Wextra -Werror`.
- A changed English doc has its `_zh` twin updated in the same commit, rewritten from the
  facts rather than translated sentence by sentence.
- No debug `printf`, no commented-out code, no temporary files left behind.

## Where new content goes

| Content | Location |
|---|---|
| New public API surface | `include/shuttle/<name>.hpp` + umbrella include from `shuttle.hpp` |
| New broker state or publish scheduling | `src/broker/` + a chapter in `docs/architecture.md` |
| New internal data model | `src/broker/model.hpp` only (backend-independent) |
| New DPI entry | `src/backend/svdpi/dpi.cpp` + `sv/shuttle_dpi.svh` + the tables in `docs/backends.md` (+ `_zh`) |
| New backend | `src/backend/<name>/` defining the seven functions of `backend.hpp` plus `FrameScope` + the `add_files` line in `xmake.lua` + a chapter in `docs/backends.md` |
| New SV-only API (no DPI) | `sv/shuttle_<name>.svh` + an `` `include `` line in `sv/shuttle_pkg.sv` + the API list in `docs/backends.md` |
| New example subject | `examples/shuttle_demo_<subject>.cpp` exposing `void shuttle_demo_<subject>()` (called by `examples/shuttle_demo.cpp`) and `examples/shuttle_demo_<subject>.sv` (listed in the SV compile order in `xmake.lua`) + a row in `examples/README.md` |
| New test case | `caseN` in `tests/shuttle_tests_<suite>.cpp` + the case task in `tests/shuttle_tests_<suite>.sv`; a new suite also needs its call in `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv` and the SV file in the `xmake.lua` list |
| Test body that must end the run | `WEAVE_TEST` body in `tests/shuttle_tests_fatal.cpp` (+ the SV top when the SV entry is what dies) + its `xmake.lua` payload target/phoney run + the `justfile` recipe in `test-all` |
| New rule / guarantee | this file (imperative, diff-checkable); its *why* goes to `docs/architecture.md` |
| Positioning, quick start | `README.md` (+ `README_zh.md`) |

Header layering: `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` →
`subscription` → `publisher` → `mailbox` → `requester` → `broker`, umbrella `shuttle.hpp` last.
Dependencies point downwards only.

## Naming

- Topic syntax follows NATS (`*` one segment, `>` terminal tail); async-flavored names follow
  asyncio via weave (`CancelledError`, `TimeoutError` naming already settled there). Check the
  familiar model first; do not invent.
- Subscriber handles in diagnostics are spelled `cpp sub N` / `sv sid N` (see `Failure::subscriber`).
- SV private is spelled by the trailing underscore: every internal identifier — class data members
  (`kind_`, `sv_id_`), internal classes (`shuttle_registry_`, `shuttle_ref_table_`), internal
  package-level functions/tasks/variables/typedefs (`trace_pub_`, `lg_pub_`, `shuttle_sv_logger_`) —
  ends in one `_`, and every DPI symbol does on both sides: the C++ declaration carries the same
  spelling, no `c_name` mapping. Public identifiers keep none (`shuttle_subscribe`, `shuttle_pkg`
  classes, `shuttle_meta` fields, the `SHUTTLE_*` localparams, interface methods `invoke` /
  `invoke_nb` / `cleanup` / `respond`, public class methods).
- C++ conventions otherwise: `snake_case` functions, `PascalCase` types, `detail::` and `g_*`
  unconstrained. Build as C++17 and keep the public API complete there.
- Docs and commits in English; `_zh` twins rewrite, never translate (no calques: stacked 的, long
  attributive chains, 被-passives, 落地/对账/同构/裸抛/形状/钉住/卫兵/撕裂/第一性).

## Tests

- One `caseN` per case in the matching `tests/shuttle_tests_<suite>.cpp`, named by the `run_case`
  label (`run_case(__func__, "caseN", ...)`); assertions go through the shared `expect()` /
  `expect_eq()` outlet in `tests/shuttle_tests_runner.hpp`, which throws the bare failure text —
  the `"caseN: "` prefix belongs to the pre-registration `throw` in `tests/shuttle_tests_fatal.cpp`
  only. The suites are registered by name in `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv`.
- One suite = one subject file per language: `tests/shuttle_tests_<suite>.cpp` exposing
  `void shuttle_tests_<suite>()` and `tests/shuttle_tests_<suite>.sv` as one module with its own case
  tasks and classes; shared fixtures go to `tests/shuttle_tests_fixtures.sv`. Only
  `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv` carry the registration and the call order
  (weave orders registered tests by name, so an explicit call list is the contract).
- Cross-language suites are compiled out of the systemc build (`SHUTTLE_TESTS_XLANG` is defined only
  by the svdpi target), never skipped at run time.
- A body that ends the run on purpose (the self-wait fatal path) lives in
  `tests/shuttle_tests_fatal.cpp` plus one SV top per half (`tests/shuttle_tests_fatal_cpp.sv` via
  `weave_run`, `tests/shuttle_tests_fatal_sv.sv` from a plain SV process), is excluded from the
  suite targets by `remove_files`, and is judged with inverted expectation only
  (`tests/expect_fatal.sh`, `tests/run-eda.sh --expect-fatal`). It prints no pass marker.
- Assertion bodies stay backend-agnostic in `tests/shuttle_tests_<suite>.cpp`; anything svdpi-only
  belongs in a file excluded from the systemc target by `remove_files` in `xmake.lua` (as
  `tests/shuttle_tests_xlang.cpp` is) and must not compile into the systemc suite.
- A cross-language behavior needs coverage on both sides (C++ suite entry + SV assertion) before
  the broker code that enables it lands.

## Formatting (before committing)

Every `.cpp` / `.hpp` / `.lua` file you touch must be formatted — run the formatter on the modified
files only, not the whole tree:

```bash
clang-format -i <changed .cpp/.hpp>     # .clang-format
stylua <changed .lua>                   # .stylua.toml
```

## Docs and commits

- Follow schema from [here](https://gist.githubusercontent.com/kpskp77/66866026b906531fa9682c851af83a0f/raw/08371b50b8fca4996f05eece1dc344a34187583f/documentation-schema.md)
- Docs and code comments never cite test case numbers or test files as evidence for a claim: the
  doc states the law, the case's opening comment names the law it pins. A case may be renamed, split,
  merged or deleted without leaving a stale reference behind. Paths to a suite or a runner are
  operational (how to run, where a new case goes), a citation of a case is not — in `README.md`,
  `examples/README.md`, `docs/*.md`, `src/`, `include/` and `sv/` alike.
- `README.md`, `docs/*.md` and `examples/README.md` exist as English + `_zh` twins; `AGENTS.md`
  stays single-language. Change one, update the twin in the same commit.
- Write a `_zh` twin from the facts, not from the English sentences: list the facts first, draft
  the Chinese from that list, then use the English only to check that none was lost. If a
  paragraph translated back to English reproduces the source word order, rewrite it.
- Chinese prose: one clause per sentence; keep subject and predicate close; split long
  attributive chains; prefer active voice (`被` only when the agent is unknown or irrelevant).
  Replace nominalizations (`对……进行……`, `进行……处理`) and `使得……` / `通过……来……` with a verb
  where one exists. Keep identifiers, API names and error text verbatim; translate only the prose
  around them.
- Bad: `批量等待取快照，且永不排除调用者；这是完成屏障，不是 result_all()。`
  Good: `批量等待只等调用时的那份快照，调用者自己也在其中。它只负责等完成，不汇总失败；要读失败，仍从发布句柄上取。`
- Commits are Conventional Commits: `type(scope): subject`, one line. Types: `feat`, `fix`,
  `docs`, `chore`, `refactor`, `test`, `build`, `perf`. Scopes: `broker`, `dispatch`, `api`,
  `svdpi`, `systemc`, `sv`, `meta`, `requester`, `mailbox`, `trigger`, `codec`, `xlang`, `test`,
  `docs`, `build`, `release`.
- One topic per commit. Do not commit unless asked.

## Pitfalls in this environment (already hit)

- `/home/penn/.synopsys/bin/vcs` is a docker shim; the container identity-mounts `~/workspace` and
  friends, so `/tmp` is invisible to the simulator — keep probe files inside the repo.
- simv's stderr is swallowed inside the container; debug with `$display` or logs written under
  `build/`.
- VCS 2018.09 treats `small` and `edge` as reserved words (Verilog-AMS keywords); the SV trigger
  field is `edge_name`, and error locations often point at the adjacent token.
- VS Code IntelliSense: `.vscode/c_cpp_properties.json` `compilerPath` must be `/usr/bin/g++`
  (plain `gcc` yields only C system headers). The container-generated `compile_commands.json`
  records `/usr/bin/g++-11`, which does not exist on the host — rewrite `arguments[0]` to the real
  host compiler, then `Developer: Reload Window` or `C/C++: Reset IntelliSense Database`.

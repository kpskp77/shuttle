# AGENTS.md

Constraints for changes in this repository. Rules only: no rationale, no mechanism descriptions, no
file maps — those live in [architecture.md](docs/architecture.md) (design decisions),
[xlang.md](docs/xlang.md) (external language interface and DPI protocol),
[positioning.md](docs/positioning.md)
(scope), [getting-started.md](docs/getting-started.md) (first use),
and in the header comment of the file a rule names.

**Rule = one imperative constraint you can check against a diff.** If a sentence explains *why*, it
belongs in `docs/architecture.md`, not here.

## The premise

Shuttle is a typed publish-subscribe broker inside an EDA simulation environment; all concurrency
orchestration is delegated to weave. **A simulation process is a coroutine, not an OS process**:
exactly one runs at a CPU instant, it keeps the CPU until it yields, and a weave task suspends only at
explicit in-weave blocking points (out-of-weave blocking yields simulation time without being a
blocking point). Every guarantee below follows from that model — when no rule covers your case,
derive the answer from the model instead of guessing. Never design against preemptive threading:
no locks, no atomics, no threads anywhere in the broker.

## Guarantees (every change)

`§Title` names a heading in [architecture.md](docs/architecture.md) that carries the reasoning and
the mechanism. Read that heading before changing the code it governs; a rule here never restates it,
and every bullet is checkable against a diff on its own.

**Model**

- Broker state (`topics` / `subs` / `pubs`) stays lock-free plain data: no `std::mutex`,
  `std::atomic`, spinlock or `std::thread` in `src/`.
- Simulation time is weave's: read `weave::now()`, no shuttle-side time source and no forwarding wrapper.
  `§The model everything derives from`

**Delivery**

- One registration = one subscriber = one entry, decided by the registering call: `subscribe(fn)`
  vs `subscribe(nb(fn))`, `shuttle_subscriber #(T)::sub` vs `sub_nb` (raw bytes:
  `shuttle_subscribe_bytes` vs `shuttle_subscribe_bytes_nb`), bare `serve` vs
  `nb(handler)`. `§One registration = one subscriber = one entry`
- `publish_now`'s synchronous segment invokes nonblocking entries only; blocking targets are
  partitioned out before the loop, and delivery never picks an entry by any parameter.
  `§Blocking vs nonblocking describes the callback, not the call`
- Target set = name ∩ type, fixed at snapshot. A type-disjoint subscriber is no target (no
  `target_count`, no unit, no `dropped`), and a typed subscriber never runs its callback on a
  `raw_ops` frame; the frame still settles against it as `failed` (counted in `dropped`).
  `§The target set is name ∩ type, fixed at snapshot; type mismatch is not a target`
- Replies go through `detail::pub_now` with `NowPolicy::skip`, never `publish_serial`;
  `Broker::start_now` keeps the `kMaxNowDepth` bound.
  `§Responses travel on publish_now; blocking entries are never reply targets`

**Chain and waits**

- One serial FIFO chain per topic, one per (topic, subscriber) for `publish_ordered`; background
  order follows chain-join order (publish time for immediate frames, trigger time for delayed
  frames), `defer` reuses that chain, and `publish_unordered` joins or creates no chain — no second
  scheduling mechanism.
- `publish_unordered` starts one independent delivery unit per target: no chain, no
  `blocked_by` dependency, and neither order nor overlap guarantees.
- Capture the chain tail when the frame joins its chain — at publish time, or at trigger time
  for a delayed trigger; never read the chain at completion.
  `§The serial chain hands off the tail at publish or trigger time`
- Self-wait diagnosis runs before the first blocking point in `wait()` / `wait(timeout)` /
  `shuttle_c_wait_pub_`, never at enqueue; it ends the run through `weave::fatal`, and no exception
  type for it exists or is added.
  `§Self-waiting is diagnosed at the wait site, not the enqueue site`
- Batch waits (`wait_topic` / `wait_all` / `shuttle_c_wait_topic_` / `shuttle_c_wait_all_`) wait the
  `active_pubs` snapshot taken at the call and never exclude the caller's own frame; `wait_all` in a
  delivery, and `wait_topic` covering the frame being delivered, are fatal before the first
  blocking point.
  `§Batch waits are snapshots, and they never exclude the caller`
- Quiescence loops over fresh snapshots until a pass sees an empty matching set, with no blocking
  point between that check and the return; the timed form returns false when the deadline expires with a
  matching frame still active.
  `§Quiescence is a loop over snapshots, not a bigger snapshot`

**Terminal states**

- Unsubscribe-during-flight is terminal state `retired` from both sources (C++
  `Subscriber::removed`, checked in `deliver`; SV `retired_[id]` → `shuttle_c_sub_retired_` →
  `sv_note_retired_delivery()`, and the language's `dispatch` returns retired). It counts into
  `dropped`, never `delivered`, and raises no `Failure`.
  `§Unsubscribe takes effect immediately; in-flight deliveries retire`
- Revocation is a second terminal-state source, not a delivery path: `settle_target(pub, idx, end)`
  is the only producer, a target settles at most once, and `dropped = retired + skipped + failed +
  revoked` holds at topic and subscriber level.
  `§Revocation is a decision taken while the frame is in flight`
- `Publication::revoke()` is nonblocking and idempotent (false when terminal or already revoking); a
  running target gets the cleanup hook, then `Task::cancel` — never "let the callback finish".
- `revoke_topic(pattern)` matches the concrete topic name of in-flight frames only, never future
  publishes, retained values, sequences or topic lifetimes, and copies the snapshot before revoking.
  Both bulk forms return the count they newly moved into revoking and never wait.
- Nothing on the SV side declares a terminal state: no `shuttle_delivery_revoked`, no
  `note_/take_revoked_delivery`, no user-called DPI entry for one. A revocation reaches an SV
  callback as a cancelled wait (`SHUTTLE_WAIT_CANCELLED`).
  `§Revocation only interrupts at an in-weave blocking point`
- A callback cannot be cancelled inside out-of-weave blocking (a plain SV `#delay`) or inside a
  `weave::shield` span: the target still counts `revoked` and its answer is dropped; the cleanup
  hook runs before any cancel, and a cancel awaiting a shield proxy interrupts at the await while
  the span finishes underneath.
- The cleanup hook is a property of the registration (`subscribe`, `subscribe_bytes`, and `serve`
  cleanup overloads / `shuttle_subscriber #(T)::sub_with_cleanup` /
  `shuttle_subscribe_bytes_with_cleanup`), blocking entries only, and it must not
  block. `shuttle_sink` gains no `shuttle_cleanup`.
- A request handle is never cancelled implicitly; `RequestHandle::revoke()` / `shuttle_request_handle::revoke()` is
  the explicit verb.
- `finished` advances per target only in `Broker::settle_target()`, and every terminal path goes
  through it; the `publish_now(defer)` merge is the one exception, adding that chain's
  `target_count` in one step. `§Exactly one completion advance point`

**Public surface**

- An empty `filter_tag` matches every tag, but no user-facing entry accepts one: raw byte entries
  have no type filter (SV spelling on the wire is `"*"`), every `shuttle_c_*` tag argument rejects
  `""`, a publication rejects both, and on the SV side a value-type entry resolves the tag from `T`,
  falling back to `$typename(T)`, never `""`. Only `subscribe_bytes` / `mailbox_bytes` and the SV
  raw byte entries reach an empty filter.
- Wildcards appear in subscription patterns only; validate names and patterns before building any
  state, and leave read-only queries unvalidated.
  `§Wildcards belong to subscription patterns only`
- `SHUTTLE_TRIG_EDGE` passes an edge name, never an event id; waits go through `Edge::wait()` /
  `Pulse::wait()` in C++ and `weave_edge` / `weave_notify` in SV. No `shuttle_event` /
  `shuttle_c_event_*` / `SHUTTLE_TRIG_EVENT`.
  `§Delayed triggers name an edge, they never pass an event id`
- SV code reads time only through `weave_now()` and builds durations only with `weave_ns` /
  `weave_us` / `weave_ms` / `weave_s` (`weave_ps` / `weave_fs` too): no `time`, `realtime`, `$time`
  or `$realtime` in `sv/`, every wait timeout is a `longint ..._fs` argument (`0` = forever),
  duration arguments such as `after_delay(longint fs)` are `longint` femtoseconds as well, and a
  `#delay` keeps its own unit suffix (`#(10ns)`).
- An SV-side trigger (`SHUTTLE_TRIG_SV`) keeps its condition in SV: only the registry id crosses, in
  `trig_arg`, and the wait is entered on demand in the frame's own delivery process; built-in kinds
  keep their in-weave waits, and `fire()` (deliver) stays distinct from `revoke()` (settle).
  `§An SV-side condition is waited on demand, never pre-armed`
- `Mailbox` / `Requester` stay header-only with zero broker state; the mailbox entry is nonblocking,
  a bounded mailbox takes its capacity and overflow policy directly, overflow stays on `overflowed()`
  vs `Subscription::dropped()`, and the SV mailbox is pure SV with no DPI entry.
  `§Mailbox is a subscriber plus a queue, not a new delivery mechanism`
- A reference is a field codec, not a messaging path and not a macro family: a handle class
  reflects itself with the one-piece `shuttle_reflect_this(T)` form, and `shuttle_codec_ref #(T)`
  is used like `shuttle_codec_u8`; no `shuttle_reflect_ref*` macros and no
  `shuttle_ref_msg` / `shuttle_ref_codec` wrapper or `shuttle_ref_publisher` /
  `shuttle_ref_subscription` / `shuttle_ref_mailbox*` / `shuttle_ref_sink*` family or DPI entry.
  `T` is used with publisher, mailbox, subscription, requester/serve and as a field codec; object
  references cross as a 4-byte big-endian id tagged by the ordinary reflection class token; ids
  are monotonic, never reused, `shuttle_codec_ref #(T)::free(obj)` / `shuttle_codec_ref #(T)::clear()` are the
  only lifetime verbs, and no public `alloc`, id→object lookup or id-table access exists.
  `§Object references cross the boundary as an internal id`

**Build and diagnostics**

- Diagnostics go through the eight loggers declared in `include/shuttle/detail/trace.hpp`, and
  `sv/shuttle/trace.svh` mirrors the five the SV side writes under the same names. No `printf` /
  `std::cout` / `std::cerr` / `$display` / `$error` for diagnostics and no second sink: a failure is
  an `error`-level line on the logger that owns the path, `$fatal` only where the run cannot
  continue. An SV registration is reported once, by the broker's `register_sub`; `debug` for
  lifecycle, `trace` for hot-path; C++ arguments stay ids and views.
  `§Diagnostics: one simlog logger per module`
- Exception classes have out-of-line definitions (a key function): header-only ones break cross-DSO
  `catch` in simv.
- SV byte layout matches C++ `Codec<T>` byte for byte: fields in declaration order, big-endian
  through the `shuttle_codec_*` codecs, strings with a 32-bit big-endian length prefix.
- Call `shuttle_pkg` exports only under `SvScopeGuard`; never call weave's exports directly.
- `add_headerfiles` in `xmake.lua` stays `include/(shuttle/**.hpp)`.
- Shuttle has no simulation backend: weave owns it, and the `backend` option only configures weave
  and simlog. `backend=systemc` builds no external interface; `backend=svdpi` enables `sv` by
  default, and the `xlang` option selects the compiled interfaces (`auto`, `none`, or
  comma-separated names). An enabled language's sources and package dependencies are added only by
  that selection; no `SHUTTLE_BACKEND_*` macros, no cross-language includes. A new external
  language defines one `detail::xlang::Language` table (`name`, `dispatch`, `dispatch_nb`, `revoke`)
  from `src/xlang/xlang.hpp`, registers it on its subscribers, and adds only its private
  bridge/FFI/registry sources; shared external→broker orchestration stays in
  `src/xlang/broker_facade.hpp/.cpp`, and `FrameScope` / `frame_revoked()` in
  `src/xlang/xlang.cpp` are shared.

## Build and verify (mandatory after changes)

After **every** change run the narrowest recipe that covers it, and `just test-all` when the broker
core, dispatch, the DPI surface or a public header changed:

```bash
just example-all   # examples on both simulation backends (systemc locally, VCS under the simulator)
just test-all      # full suites, both simulation backends: tests/*.cpp + tests/shuttle_tests*.sv
```

- Broker core, dispatch, public headers, or DPI surface changed → `just test-all`, both simulation
  backends.
- Example-only changes → `just example-all` suffices.
- Documentation changed → `just docs-build` (the VitePress build fails on a dead cross-reference).
- Without VCS, `tests/run-eda.sh` prints `[svdpi-test] skipped` and exits 0 before any SV compile
  or simv run; this counts as a compile-only pass for the C++ payload only, with no SV verification.
- Run simv only through `xmake run`; never add `add_rpathdirs` / `LD_LIBRARY_PATH` hacks for
  external or absolute paths (the repo's own `add_rpathdirs("$ORIGIN")` idiom is the exception), and
  never copy/symlink `libweave`/`libsimlog`/`libspdlog` into a build directory.

## Definition of done

- The recipes above pass (or the narrower one this change requires).
- Only the files you changed were formatted (see below).
- A changed public header compiles standalone under C++17 with `-Wall -Wextra -Werror`.
- A changed English doc has its Chinese twin updated in the same commit, rewritten from the facts
  and reread standalone under the Chinese prose rules rather than translated sentence by sentence.
- A changed doc passes `just docs-build`, whose dead cross-reference check is the link gate.
- No debug `printf`, no commented-out code, no temporary files left behind.

## Where new content goes

| Content | Location |
|---|---|
| New public API surface | `include/shuttle/<name>.hpp` + umbrella include from `shuttle.hpp` |
| New broker state or publish scheduling | `src/broker/` + a chapter in `docs/architecture.md` |
| New internal data model | `src/broker/model.hpp` only (external-language-independent) |
| New DPI entry | `src/xlang/sv/dpi.cpp` + `sv/shuttle/dpi.svh` + the tables in `docs/xlang.md` (+ `docs/zh/xlang.md`) |
| New external language | `src/xlang/<language>/` defining one `detail::xlang::Language` table (`name`, `dispatch`, `dispatch_nb`, `revoke`) + its private bridge/FFI/registry sources using the shared `src/xlang/broker_facade.hpp/.cpp` facade + its entry in the `xlang` selection in `xmake.lua` (sources and packages only when enabled) + a chapter in `docs/xlang.md` and the port contract in `docs/contributing/xlang.md` (+ `docs/zh/`) |
| New SV-only API (no DPI) | `sv/shuttle/<name>.svh` + an `` `include `` line in `sv/shuttle/shuttle_pkg.sv` + the API list in `docs/api/index.md` (+ `docs/zh/api/index.md`) |
| New example subject | `examples/shuttle_demo_<subject>.cpp` exposing `void shuttle_demo_<subject>()` (called by `examples/shuttle_demo.cpp`) and `examples/shuttle_demo_<subject>.sv` (listed in the SV compile order in `xmake.lua`) |
| New test case | `caseN` in `tests/shuttle_tests_<suite>.cpp` + the case task in `tests/shuttle_tests_<suite>.sv`; a new suite also needs its call in `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv` and the SV file in the `xmake.lua` list |
| Test body that must end the run | `WEAVE_TEST` body in `tests/shuttle_tests_fatal.cpp` (+ the SV top when the SV entry is what dies) + its `xmake.lua` payload target/phoney run + the `justfile` recipe in `test-all` |
| New rule / guarantee | this file (imperative, diff-checkable); its *why* goes to `docs/architecture.md` |
| Positioning | `docs/positioning.md` (+ `docs/zh/positioning.md`) |
| Quick start, install, first frame | `README.md` (+ `README_zh.md`), `docs/getting-started.md` (+ `docs/zh/getting-started.md`) |
| New documentation page | `docs/<path>.md` + its twin `docs/zh/<path>.md` + a sidebar entry for both locales in `docs/.vitepress/config.mts` |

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
  spelling, no `c_name` mapping. Public identifiers keep none (`shuttle_subscriber`, `shuttle_pkg`
  classes, `shuttle_meta` fields, the `SHUTTLE_*` localparams, interface methods `shuttle_invoke` /
  `shuttle_invoke_nb` / `shuttle_cleanup`, public class methods).
- C++ conventions otherwise: `snake_case` functions, `PascalCase` types, `detail::` and `g_*`
  unconstrained. Build as C++17 and keep the public API complete there.
- Docs and commits in English; twins under `docs/zh/` rewrite, never translate (no calques: stacked 的, long
  attributive chains, 被-passives, 落地/对账/同构/裸抛/形状/钉住/卫兵/撕裂/第一性).

## Tests

- One `caseN` per case in the matching `tests/shuttle_tests_<suite>.cpp`, named by the `run_case`
  label (`run_case(__func__, "caseN", ...)`); assertions go through the shared `expect()` /
  `expect_eq()` outlet in `tests/shuttle_tests_runner.hpp`, which throws the bare failure text —
  the `"caseN: "` prefix belongs to the guard `throw` in `tests/shuttle_tests_fatal.cpp` only.
  The suites are called from `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv` in explicit order.
- One suite = one subject file per language: `tests/shuttle_tests_<suite>.cpp` exposing
  `void shuttle_tests_<suite>()` and `tests/shuttle_tests_<suite>.sv` as one module with its own case
  tasks and classes; shared fixtures go to `tests/shuttle_tests_fixtures.sv`. Only
  `tests/shuttle_tests.cpp` / `tests/shuttle_tests.sv` carry the registration and the call order
  (weave orders registered tests by name, so an explicit call list is the contract).
- Cross-language suites are compiled out of the systemc build (`SHUTTLE_TESTS_XLANG` is defined
  only by the svdpi target), never skipped at run time.
- A body that ends the run on purpose (the self-wait and batch-self-wait fatal paths) lives in
  `tests/shuttle_tests_fatal.cpp` plus the SV tops (`tests/shuttle_tests_fatal_cpp.sv` via
  `weave_run`, `tests/shuttle_tests_fatal_sv.sv` from a plain SV process, and
  `tests/shuttle_tests_fatal_sv_batch.sv` for the SV batch-wait path), is excluded from the suite
  targets by `remove_files`, and is judged with inverted expectation only
  (`tests/expect_fatal.sh`, `tests/run-eda.sh --expect-fatal`). It prints no pass marker.
- Assertion bodies stay language-agnostic in `tests/shuttle_tests_<suite>.cpp`; anything SV-only
  belongs in a file excluded from the systemc build by `remove_files` in `xmake.lua` (as
  `tests/shuttle_tests_xlang.cpp` and `tests/shuttle_tests_ref.cpp` are) and must not compile into
  the systemc suite.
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

- Docs and code comments never cite test case numbers or test files as evidence for a claim: the
  doc states the law, the case's opening comment names the law it pins. A case may be renamed, split,
  merged or deleted without leaving a stale reference behind. Paths to a suite or a runner are
  operational (how to run, where a new case goes), a citation of a case is not — in `README.md`,
  `docs/**/*.md`, `src/`, `include/` and `sv/` alike.
- `docs/` holds the English pages; `docs/zh/` mirrors that tree file for file in Chinese. `README.md`
  and its Chinese twin `README_zh.md` stay at the repository root and are not site pages. Change one
  and update its twin in the same commit, at the mirrored path.
- A docs page carries no language-switch line: the site's locale menu and the `/zh/` path prefix own
  that navigation. Only the two root READMEs link to each other.
- Write a Chinese twin from the facts, not from the English sentences: list the facts first, draft
  the Chinese from that list, then use the English only to check that none was lost. If a
  paragraph translated back to English reproduces the source word order, rewrite it.
- Chinese prose carries one main point per sentence: split stacked clauses, long attributive chains
  (`……的……的……`) and nested conditions into their own sentences. Keep subject and predicate
  adjacent: no long modifier or parenthetical between them, and no long fronted `……时（例如……）`
  clause.
- Prefer active voice (`被` / `由` only when the actor is unknown or irrelevant). Replace
  nominalizations (`对……进行……`, `进行……处理`) and `使得……` / `通过……来……` with a verb where one
  exists.
- Never calque English syntax or word order. Name the Chinese fact and actor directly instead of
  translating English constructions such as "X that use them" (`用到它们的 X`) or "in an owning
  task" (`在拥有它的任务里`).
- Reuse the Chinese term already established in `docs/zh/` for a concept; grep the Chinese tree
  before coining or reusing a term. Keep identifiers, API names and error text verbatim; translate
  only the prose around them.
- Bad: `批量等待取快照，且永不排除调用者；这是完成屏障，不是 result_all()。`
  Good: `批量等待只等调用时的那份快照，调用者自己也在其中。它只负责等完成，不汇总失败；要读失败，仍从发布句柄上取。`
- Bad: `在拥有它的任务里，等待期间置位的取消会在这次调用处抛 CancelledError。`
  Good: `任务有主时，等待期间置位的取消就在这里以 CancelledError 抛出。`
- Reread each changed Chinese paragraph alone, with the English page closed, and rewrite every
  sentence that still reads as a translation before finishing.
- Code, comments, identifiers, test names and commit messages are English.
- Commits are Conventional Commits: `type(scope): subject`, one line, imperative-ish, no body unless
  a *why* is genuinely non-obvious. Types: `feat`, `fix`, `docs`, `chore`, `refactor`, `test`,
  `build`, `perf`. Scopes: `broker`, `dispatch`, `api`, `svdpi`, `systemc`, `sv`, `meta`,
  `requester`, `mailbox`, `trigger`, `codec`, `xlang`, `test`, `docs`, `build`, `release`.
- One topic per commit. Do not commit unless asked.

## Pitfalls in this environment (already hit)

- `/home/penn/.synopsys/bin/vcs` is a docker shim; the container identity-mounts `~/workspace` and
  friends, so `/tmp` is invisible to the simulator — keep probe files inside the repo.
- simv's stderr is swallowed inside the container; debug with `$display` or logs written under
  `build/`.
- VCS 2018.09 treats `small` and `edge` as reserved words (Verilog-AMS keywords); the SV trigger
  field is `edge_name_`, and error locations often point at the adjacent token.
- VS Code IntelliSense: `.vscode/c_cpp_properties.json` `compilerPath` must be `/usr/bin/g++`
  (plain `gcc` yields only C system headers). The container-generated `compile_commands.json`
  records `/usr/bin/g++-11`, which does not exist on the host — rewrite `arguments[0]` to the real
  host compiler, then `Developer: Reload Window` or `C/C++: Reset IntelliSense Database`.

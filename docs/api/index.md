# API reference

Shuttle exposes the same messaging primitives in C++ and SystemVerilog. Both halves share topic
names, type tags, ordering, frame metadata and terminal-state accounting, and the `svdpi` backend
carries frames across the language boundary.

This reference documents the behavior of each symbol: where it may be called from, whether it
suspends, whether cancellation or revocation can reach it, which failures it reports, and how the
counters then read. The examples pin the intended use; the rules behind them are in
[Concepts](../concepts.md) and [Architecture](../architecture.md).

## References

- [Codec and binary layout](codec.md) — shared type mapping and binary layout for both languages.
- [C++ API](cpp.md) — headers, public symbols and topic pages.
- [SystemVerilog API](sv.md) — package units, public classes and topic pages.

## Failures

Failures have three grades. A section's **Failures** table lists the entries its own symbols can
produce.

| Grade | Types | Typical cause |
|---|---|---|
| Recoverable misuse | `std::logic_error`, `std::invalid_argument` | Empty handle (`Publication::wait`, `Mailbox::recv`, `Requester::send_*`), identical/empty request and response topics. Thrown before any state is mutated. |
| Operational failure | `ShuttleError` family, `weave::CancelledError`, `std::optional`-like return channels (`false`, `null`, `std::nullopt`) | `PublishError` (encode failure / length limit / `publish_now` nesting past the reentrancy bound / frame not materialized as `T`), `CapabilityError` (`NowPolicy::reject`), `TypeMismatchError` (two type tags on one topic), `TopicPatternError` (wildcard or segment syntax), `DecodeError` (truncated/trailing bytes), `MailboxClosed`, `MailboxOverflowError`. A timeout is a `false` or `nullopt`, not an exception. |
| Contract violation | `weave::fatal` — the run ends | A self-wait, `Trigger::wait` over `after(const Task&)` without a task context, or `nb(...)` / `shuttle_sink_nb` reaching a blocking point inside `publish_now`. The core prints the diagnosis and terminates through weave's failure channel. |

`ShuttleError` derives from `std::runtime_error`; `weave::CancelledError` is weave's type and does
not derive from `ShuttleError`. A subscriber callback's own exception is not rethrown by the
broker to other subscribers: it is recorded as that target's `Failure`, and `Publication::result()`
rethrows the first one.

On the SystemVerilog side there are no exceptions. Handle-returning entry points return `null` or
an invalid object (`valid()` false) and log the reason at error level on the owning logger.
`shuttle_requester` also exposes `last_error()` for its own construction and `send_*` failures, and
`shuttle_publication::first_error()` exposes a delivery failure. Waits do not throw: some report
success through an `ok` output, while the rest return nothing and log timeout or failure through
the trace. `$fatal` is reserved for a malformed codec length that would make decoding impossible.

## Related

- [Concepts](../concepts.md) — the execution model, publish flavors, terminal states and
  revocation rules these APIs implement.
- [Recipes](../recipes.md) — task-oriented examples built on the same surface.
- [Architecture](../architecture.md) — why the broker and dispatch paths behave this way.
- [Backends](../backends.md) — the DPI protocol and backend obligations.

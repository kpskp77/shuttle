# C++ API

The C++ public surface lives under `include/shuttle/`. Include `<shuttle/shuttle.hpp>` for the
whole surface, or one header directly. The headers are layered `types` → `exception` → `meta` →
`codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` →
`requester` → `broker`; dependencies point downwards only.

The pages below together reference every public C++ symbol: signature, scheduling and cancellation
contract, failure modes and counters. The SystemVerilog twin starts at the [SV API](sv.md).

## Reference by topic

- [Core types, metadata and exceptions](cpp/core.md) — `types.hpp`, `meta.hpp`, `exception.hpp`: the shared vocabulary, frame metadata and exception classes.
- [Codec](cpp/codec.md) — `codec.hpp`: `Writer`, `Reader`, `Codec<T>`, encoding helpers and reflection macros.
- [Publishing, delivery and introspection](cpp/publish.md) — `publication.hpp`, `subscription.hpp`, `publisher.hpp`, `broker.hpp`: frames, subscriptions, publishing modes, batch waits and broker queries.
- [Triggers and Gate](cpp/triggers.md) — `trigger.hpp`, `gate.hpp`: delayed conditions and manual release.
- [Mailbox](cpp/mailbox.md) — `mailbox.hpp`: a queued subscriber with bounded or unbounded capture.
- [Request and response](cpp/requester.md) — `requester.hpp`: `Requester`, `Call`, `serve` and reply routing.

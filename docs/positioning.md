# Positioning

Shuttle is a typed publish-subscribe broker that lives inside one simulation process. It decides
which of a frame's matching subscribers are called, when, through which entry, and with what
recorded outcome — in C++, in SystemVerilog, and across the DPI boundary. It is not a general
message bus, and it is not an RPC framework.

The concurrency model it relies on comes from [weave](https://github.com/kpskp77/weave): a
simulation process is a coroutine, exactly one runs at a CPU instant, and it suspends only at
explicit in-weave blocking points. Shuttle adds no time source, no scheduler, no thread and no lock.

## What shuttle does

- **One broker for every language.** C++ and SystemVerilog publishers and subscribers meet on the
  same topics, type tags, ordering and counters, and future external languages join the same
  broker. The SV external language interface carries frames across the DPI boundary. The
  `xlang` build option chooses which external interfaces are compiled: `backend=svdpi` enables
  SV by default, and `backend=systemc` builds none. Simulation backends belong to weave, not to
  shuttle.
- **Delivery is countable.** Every target of every frame ends in exactly one terminal state, and
  `subscriber_count()`, `finished()` and `failures()` answer what happened without guesswork.
- **The registration decides the callback's capability.** A blocking entry may reach a weave
  blocking point; a nonblocking entry may not. The publish flavor schedules work but never picks an
  entry.
- **Composition over new mechanisms.** A mailbox is a subscriber plus a queue; a requester is two
  topics plus a correlation id; an SV-defined trigger condition is a wait entered on demand. None
  of them adds a second delivery path.

## What shuttle does not provide

- RPC pairing in the base model. The request-response sugar is a composition, and request/reply
  topics are a convention, not broker knowledge.
- Cross-machine communication, persistence or replay.
- A UVM adaptation layer.
- Backpressure for plain subscriptions. Plain subscriptions have no per-subscriber queue; use a
  bounded `Mailbox` to hold a backlog.
- A simulation-time implementation of its own. Simulation time is weave's (`weave::now()`); there is
  deliberately no `shuttle::now_fs()`-style forwarding wrapper.

## Known limitations

- An SV-side error line does not propagate back to C++. This is a protocol consequence: a strict
  error channel would extend `dispatch`'s return value.
- Cross-language payloads are value-semantics with a declared-field subset — no variants,
  pointers, references or handles in the encoding. An object graph crosses as internal object ids,
  never as a payload.
- `TopicInfo::deferred` is topic-cumulative while `Publication::deferred()` is per-frame; the two
  granularities share a name.

## Design philosophy for large language models

Shuttle assumes an LLM knows pub-sub messaging and asyncio-style scheduling, but not EDA
simulation semantics. The framework's job is to make the simulation-specific part explicit and
countable: which callbacks may consume simulation time, and what "delivery order" can mean when
there is exactly one CPU.

Three generalisation rules follow:

- Never introduce a second communication mechanism when a composition of entry capability, queue
  and topic convention expresses the need.
- Never let a terminal state exist that is not visible in the counters.
- Never add broker state for a header-only component.

Every past violation of these rules grew a shadow system — a parallel event table, a
language-specific terminal state, a duplicate simulation-time implementation — that later had to be
deleted.

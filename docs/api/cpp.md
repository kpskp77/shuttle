# C++ API

The complete C++ surface. Every header lives under `include/shuttle/`; `<shuttle/shuttle.hpp>` includes them all. Any blocking call (`wait`, `recv`, a trigger wait) needs a weave task context.

## Message declaration

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)          // type tag "UartTx" + codec
SHUTTLE_REFLECT_DERIVED(Pkt, Frame, data)    // derived: base encoded via Codec<Base>
```

The codec subset: integers, floats, `bool`, `std::string`, enums (underlying
width), `std::vector<T>`, `std::array<T,N>`, nested registered structs — up to
64 fields, encoded in declaration order, big-endian. Types without
`SHUTTLE_REFLECT` still work on pure-C++ topics (zero-copy); cross-language
delivery requires the registration.

## Publishing

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");        // binds topic ↔ type at construction

auto h0 = pub.publish_now(msg);                     // NowPolicy::defer by default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                  // Trigger {} = immediate
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_concurrent(msg, shuttle::after(10_us));

pub.set_retained(true);
pub.topic();                                        // the topic name
```

The message is taken by value: a prvalue argument (`publish_serial(Msg{...})`)
is elided into the frame, not copied.

## Subscribing

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",       // raw bytes, no codec
    [](const std::vector<std::byte>& b, const shuttle::Meta& m) { });
```

`Subscription` (shared semantics; the last handle's destructor unsubscribes):
`unsubscribe()` (idempotent, counters stay readable), `valid()`, `topic()`
(wildcards verbatim), `capability()`, `received()`, `dropped()`, `revoked()`.

## Waiting on a publication

```cpp
h2.wait();                       // all targets finished (requires task context)
if (!h2.wait(1_ms)) { /* timeout */ }
h2.result();                     // wait + rethrow the first failure

h2.subscriber_count();           // targets at snapshot (excludes skipped)
h2.finished();                   // terminal states reached
h2.done();                       // finished() == subscriber_count()
h2.skipped(); h2.deferred(); h2.retired();
for (const auto& f : h2.failures()) { /* f.subscriber, f.error */ }
```

## Waiting for more than one frame

```cpp
std::size_t n = shuttle::wait_topic("uart0.*");  // active frames at this call
shuttle::wait_all();                              // every active frame
if (!shuttle::wait_all(1_ms)) { /* deadline expired */ }
```

Both take a snapshot of `Broker::active_pubs` at the call and wait only for that
set — frames published afterwards are not included. `wait_topic` returns the
snapshot size; the timed forms return false on timeout. A revoked frame still
finishes, so it satisfies the wait. Failures are not aggregated: read
`failures()` on the handles you kept.

`wait_all()` inside a delivery callback can never return, because the snapshot
includes the frame the callback is delivering; it ends the run through
`weave::fatal`. `wait_topic()` does the same only when the pattern matches that
frame — waiting for an unrelated topic is legal.

## Waiting until a topic is quiet

```cpp
shuttle::quiesce_topic("uart0.*");   // no matching frame left active
shuttle::quiesce_all();              // no active frame at all
if (!shuttle::quiesce_all(1_ms)) { /* still busy at the deadline */ }
```

A quiesce is not a snapshot wait. Each pass takes a fresh snapshot and waits for
it; a frame published while the call is suspended is picked up by the next pass,
and the call returns only when a pass sees the matching active set empty. A
system that keeps publishing can therefore keep an untimed quiesce waiting
forever; the timed form returns false when the deadline expires with a matching
frame still active. Neither form cancels or revokes anything. The self-wait rule
is the batch-wait one: `quiesce_all()` in a delivery callback, or
`quiesce_topic()` whose pattern covers the frame being delivered, is fatal;
quiescing an unrelated topic is legal.

## Revoking a frame

```cpp
auto s = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) {
      try {
        // ... may reach a weave blocking point ...
      } catch (const weave::CancelledError&) {
        throw;  // run the cleanup hook, then let the frame record the revocation
      }
    },
    [](const UartTx& tx, const shuttle::Meta& m) { /* cleanup hook, must not block */ });

if (h2.revoke()) { /* accepted: it was still in flight */ }
h2.revoke_requested();                  // a revocation was accepted (latched)
h2.revoked();                           // targets counted revoked

shuttle::revoke_topic("uart0.*");       // every in-flight frame on a matching topic
shuttle::revoke_all();                  // every in-flight frame
```

The rules — which targets get interrupted, what happens to the ones that do not, and what the
counters then mean — are the same in both languages and are stated in
[concepts](../concepts.md#revoking-a-frame-in-flight). This section is the C++ spelling of the
same verbs.

## Triggers

```cpp
shuttle::after(weave_event);        // sticky weave::Event
shuttle::after(pulse);              // weave::Pulse (edge semantics)
shuttle::after(edge);               // weave::sv::Edge, cross-language by name
shuttle::after(10_us);              // simulation delay
shuttle::after(task);               // a weave task reaches a terminal state
shuttle::after_all({t1, t2});
shuttle::after_any({t1, t2});       // must be constructed in a task context

shuttle::Gate gate(shuttle::after(10_us));   // "the trigger, or my fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; false on a repeat
```

## Mailbox

```cpp
// the factory is the only way to build one: the constructor is private
auto mb = shuttle::mailbox<Resp>("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item = mb.recv();              // blocks; throws MailboxClosed when drained
auto maybe = mb.recv(1_ms);         // std::optional; nullopt = timed out
auto now   = mb.try_recv();         // never blocks, never throws
mb.size(); mb.closed(); mb.received(); mb.overflowed(); mb.subscription();
mb.close();                         // idempotent; queued items stay readable
shuttle::mailbox_bytes("raw.>");    // byte mailbox
```

## Request / response

```cpp
// responder (any number, either language)
shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{...}; });   // blocking entry
shuttle::serve<Req, Resp>("dev.req", "dev.resp", shuttle::nb(handler)); // nonblocking

// requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});        // send_now / send_concurrent too
auto rsps = call.wait_all(1_ms);                // n = request's subscriber_count()
auto rsp  = call.recv(1_ms);                    // one reply, optional
call.wait_for(2, 1_ms); call.cancel();          // stop accepting replies
call.revoke();                                  // ... and revoke the request frame too
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

## Introspection

```cpp
shuttle::broker::topics();                       // topics with ≥1 publication
auto info = shuttle::broker::topic_info("uart0.tx");
// info->published / delivered / dropped / retired / skipped / failed /
//      revoked / deferred / subscriber_count / type_tag / retained
```

## Exceptions

All derive from `shuttle::ShuttleError` (itself `std::runtime_error`):
`PublishError` (encode failure, payload length limit, `publish_now`
nesting beyond the reentrancy bound), `CapabilityError`
(`NowPolicy::reject`), `TypeMismatchError` (type-binding conflict),
`TopicPatternError` (wildcard
misuse), `DecodeError`, `MailboxClosed`, `MailboxOverflowError`.


# Requester

**Header:** `<shuttle/requester.hpp>`

`Requester<TReq, TResp>` is the requester's half of request/response; `Call<TResp>` is one
outstanding request; `serve` / `serve_with_cleanup` are the responder's half. Both are sugar over
the ordinary publish/subscribe primitives plus the frame's `corr_id`: `Requester` allocates the
id, subscribes a nonblocking response entry and routes replies by id; `serve` subscribes the
request pattern and publishes the handler's answer through `publish_now` with
`NowPolicy::skip`, echoing `corr_id`.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Requester<TReq, TResp>(req_topic, resp_topic)` | no | — | `std::invalid_argument` (empty/identical topics); `TopicPatternError`; `TypeMismatchError` |
| `Requester::valid()` / `req_topic()` / `resp_topic()` / `next_corr_id()` / `inflight()` / `stale_responses()` | no | — | never throw (valid handle) |
| `Requester::send_serial(req, trig)` / `send_ordered(req, trig)` / `send_unordered(req, trig)` / `send_now(req, policy)` | no (returns a `Call`; `send_now` runs the synchronous section) | — | `std::logic_error` on invalid handle; publish errors propagate for `send_now`; background failures on the call's publication |
| `Call<TResp>()` | no | — | invalid handle (queries safe) |
| `Call::valid()` / `corr_id()` / `publication()` / `queued()` / `cancelled()` | no | — | never throw |
| `Call::recv()` | yes, until a reply / cancel | yes | `std::logic_error`? no — invalid returns `nullopt`; `weave::CancelledError` if task cancelled |
| `Call::recv(timeout)` | bounded | yes | `std::nullopt` on timeout/cancel; `weave::CancelledError` |
| `Call::wait_for(n, timeout)` / `wait_all(timeout)` | bounded | yes | returns fewer replies on timeout/cancel; `weave::CancelledError` |
| `Call::cancel()` | no | — | idempotent; safe on invalid handle |
| `Call::revoke()` | no | — | returns `false` if frame terminal/already revoking; idempotent |
| `serve<TReq, TResp>(pattern, resp_topic, handler, opts)` | no | — | `std::invalid_argument`; `TopicPatternError`; `TypeMismatchError` |
| `serve<TReq, TResp>(..., nb(handler), opts)` | no | — | same (nonblocking registration) |
| `serve_with_cleanup<TReq, TResp>(..., handler, on_cleanup, opts)` | no | — | same; hook failure recorded at revocation |

```cpp
template <typename TReq, typename TResp>
class Requester {
 public:
  Requester(std::string req_topic, std::string resp_topic);

  [[nodiscard]] bool valid() const;
  [[nodiscard]] const std::string& req_topic() const;
  [[nodiscard]] const std::string& resp_topic() const;
  [[nodiscard]] std::uint32_t next_corr_id() const;
  [[nodiscard]] std::size_t inflight() const;
  [[nodiscard]] std::uint64_t stale_responses() const;

  Call<TResp> send_serial(TReq req, Trigger trig = {}) const;
  Call<TResp> send_ordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_unordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_now(TReq req, NowPolicy policy = NowPolicy::defer) const;
};

template <typename TResp>
class Call {
 public:
  Call() = default;
  [[nodiscard]] bool valid() const;
  [[nodiscard]] std::uint32_t corr_id() const;
  [[nodiscard]] Publication publication() const;
  [[nodiscard]] std::size_t queued() const;
  [[nodiscard]] bool cancelled() const;

  [[nodiscard]] std::optional<TResp> recv();
  [[nodiscard]] std::optional<TResp> recv(weave::duration timeout);
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout);
  std::vector<TResp> wait_all(weave::duration timeout);

  bool revoke();
  void cancel();
};

template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler,
                   SubOptions opts = {});
template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler, SubOptions opts = {});
template <typename TReq, typename TResp, typename F, typename R>
Subscription serve_with_cleanup(std::string req_pattern, std::string resp_topic,
                                F&& handler, R&& on_cleanup, SubOptions opts = {});
```

## Contracts

### Requester

- **Construction.** Both topic names are required and must differ; otherwise
  `std::invalid_argument` is thrown before any state is created (`shuttle: request/response needs
  two non-empty topic names`, `shuttle: request/response topics must differ`). The request topic
  is validated as a concrete topic and bound to `TReq` through the internal request publisher;
  the response topic is subscribed as a nonblocking typed subscription of `TResp` (and a concrete
  response topic is type-bound to `TResp`). Malformed names throw `TopicPatternError`; tag
  conflicts throw `TypeMismatchError`. Construction has no meaningful "invalid handle" state; a
  successful construction leaves `valid() == true`.
- **Correlation.** `corr_id` is allocated from a process-global broker counter, skipping 0
  (`next_corr_id()` reports the next value). The same sequence serves C++ and SV requesters, so a
  shared response topic cannot hand one id to two live calls. The id is written into the request
  frame's `Meta::corr_id`; `serve` echoes it into the response frame. `send_*` returns a `Call`
  whose `corr_id()` is the allocated id.
- **Sending.** `send_serial` / `send_ordered` / `send_unordered` publish through the matching
  background flavor and return immediately; `send_now` runs `publish_now` with the given policy
  (default `defer`) on the caller's stack. In all four, the call slot is registered before the
  frame is published, so
  a nonblocking responder answering inside `publish_now` already finds its call and queues the
  reply; after `send_now` returns, `queued()` is already 1 for such a reply. The returned call's
  `publication()` is the request frame handle (covers completion, failures and `subscriber_count()`).
  If publishing throws (for example `send_now` under `NowPolicy::reject` or a callback
  exception), the exception propagates to the caller and no usable call is returned.
- **Reply routing.** The response subscription is a nonblocking entry with type `TResp`. A reply
  frame is unpacked to `TResp` and routed by `corr_id` to the matching call's queue. Frames whose
  id has no live call (timed-out/erased/cancelled or published after cancellation) are counted in
  `stale_responses()`, never silently dropped; the receive path never throws for them. A response
  with a wrong type never reaches this requester (type-disjoint target). `inflight()` reports the
  number of live call slots (expired slots are pruned on send). `stale_responses()` counts every
  reply that found no live, non-cancelled call.
- **Lifetime.** A `Call` keeps its slot alive through the requester's table; a response subscription
  stays registered as long as the requester/table is alive. Dropping a `Call` without cancelling
  leaves its slot to expire; subsequent replies are counted stale once the slot is pruned. Call
  `cancel()` or `revoke()` explicitly when a call is no longer waited for.

### Call

- **Queries.** `valid()` is false for a default-constructed call; `corr_id()` is 0, `publication()`
  invalid, `queued()` 0, `cancelled()` true for an invalid call. `recv()` / `wait_for()` /
  `wait_all()` on an invalid call return `std::nullopt` / an empty vector without blocking.
  `queued()` is the number of unread replies queued for this call. `cancelled()` is the sticky
  cancellation flag.
- **`recv()`** blocks until a reply is queued or the call is cancelled, then returns the oldest
  reply (FIFO). It never converts an already-queued reply into a timeout or cancellation error: the
  queue and cancellation flag are checked before any blocking point. Cancellation of the owning
  task throws `CancelledError`; `cancel()` on the call makes it return `std::nullopt`.
- **`recv(timeout)`** checks the queue first, then waits at most `timeout`; returns `std::nullopt`
  on timeout or if the call was cancelled. `timeout <= 0` is an immediate query.
- **`wait_for(n, timeout)`** collects up to `n` replies within one deadline shared by the whole
  call, not a deadline per reply. It returns as soon as `n` replies are collected, or earlier when
  the call is cancelled or the deadline expires (then fewer than `n`, with a debug log). The
  queue is checked before the wait; already delivered replies are never lost to a deadline.
- **`wait_all(timeout)`** is `wait_for(subscriber_count(), timeout)`: the expected count is the
  request frame's `subscriber_count()` (0 if no publication handle), fixed at publish time. It
  assumes every target answers exactly once; a responder that may not answer needs `recv` or
  `wait_for`. A revoked frame still has its fixed snapshot count; missing answers surface as
  timeout rather than an endless wait.
- **`cancel()`** is nonblocking and idempotent. It sets the cancelled flag, clears queued replies,
  wakes any parked `recv`/wait (which return empty), and erases the call slot from the requester
  table; replies arriving later count `stale_responses()`. It does not revoke the request frame.
- **`revoke()`** is the composition `publication().revoke()` + `cancel()`: it tries to revoke the
  request frame (returning the frame's `revoke()` answer: `true` only if this call newly accepted
  revocation; `false` if already terminal/revoking or no publication), then cancels the call
  regardless. It is nonblocking and idempotent; calling `cancel()` first and `revoke()` later still
  attempts the frame revocation (C++ does not short-circuit on the call's cancelled flag; SV does
  — see [SV API](../sv/requester.md#request-and-response)). A revoked request is settled by the broker and its
  later replies, if any, are discarded/stale.
- **`publication()`** returns the request frame's `Publication`; use it for `failures()`,
  `subscriber_count()` and `revoke_requested()`. Once the request frame is done, `done()` is true.

### serve

- **Topics.** Request `req_pattern` may be a subscription pattern (wildcards allowed); response
  `resp_topic` is a concrete topic. Both must be non-empty and must differ as strings; otherwise
  `std::invalid_argument` is thrown before any subscription or publisher is created. A response
  topic equal to the request pattern deadlocks the serial chain, hence the rejection.
- **Handler shape.** `serve<TReq, TResp>(req_pattern, resp_topic, handler)` requires
  `handler(const TReq&, const Meta&) -> TResp` (a blocking handler: it may suspend). The
  nonblocking overload takes `nb(handler)` and invokes it synchronously on the publisher's stack;
  the handler must not block. `serve_with_cleanup` requires both
  `handler(const TReq&, const Meta&) -> TResp` and
  `on_cleanup(const TReq&, const Meta&) -> void`; it registers the blocking entry plus the cleanup
  hook, mirroring `subscribe_with_cleanup`.
- **Registration and reply.** The returned `Subscription` is the request registration; the
  response publisher is created for `TResp` on `resp_topic` (validating the concrete name and
  binding `TResp`, throwing `TopicPatternError` / `TypeMismatchError` on failure). Each request
  invokes the handler with the unpacked `TReq` and metadata; the returned `TResp` is published on
  `resp_topic` through `publish_now` with `NowPolicy::skip` and the request's `corr_id`, so
  blocking subscribers on the response topic are never reply targets (`skipped()`). Responses to
  a revoked request follow the revocation rules: the broker settles the request target, and a
  response computed after revocation is not delivered as a reply (the request frame's terminal
  state is authoritative). Handler exceptions follow normal delivery failure rules: they become
  that request target's `Failure` and are not thrown to the requester.
- **Cleanup hook.** `serve_with_cleanup` carries `on_cleanup(const TReq&, const Meta&)`, called in
  the revoking process before the handler task is cancelled at its next in-weave blocking point,
  with the decoded request and metadata; it must not block, must be idempotent, and releases what
  the handler acquired. There is no nonblocking cleanup variant. A hook exception is recorded as
  that target's `Failure`.
- **No requester side.** `serve` never waits for request completion or manages `Call` objects;
  requesters own their calls. The responder's response frame's own counters are internal (its
  `Publication` is not exposed); failures of response delivery are logged/recorded on that internal
  frame, while the request target itself settles normally unless the handler throws.

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Requester` ctor | empty or identical request/response topics | `std::invalid_argument` |
| `Requester` ctor | malformed request topic / response pattern; type binding conflict | `TopicPatternError` / `TypeMismatchError` |
| `send_now` | blocking target with `NowPolicy::reject`, callback exception, encode error | `CapabilityError` / original exception / `PublishError` propagates |
| `Call::recv`, `recv(d)`, `wait_for`, `wait_all` | owning task cancelled while parked | `weave::CancelledError` |
| `Call::recv(d)` / `wait_for(d)` / `wait_all(d)` | deadline expires first | `std::nullopt` / fewer replies (no exception) |
| `Call::revoke` | frame terminal or already revoking | returns `false`; call is still cancelled |
| `serve` | empty or identical topics | `std::invalid_argument` |
| `serve` | malformed pattern/topic; type conflict | `TopicPatternError` / `TypeMismatchError` |
| `serve` | handler throws | request target `failed`, recorded on the requester's call publication; no throw to requester |
| `serve_with_cleanup` | hook throws on revocation | target `failed`; recorded as `Failure` |

## Example

```cpp
// Responder: blocking entry (may suspend), optional cleanup hook
auto svc = shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op * 2}; });
auto svc_nb = shuttle::serve<Req, Resp>("dev.rq2", "dev.rs2",
    shuttle::nb([](const Req& r, const shuttle::Meta&) { return Resp{r.op}; }));
auto svc_clean = shuttle::serve_with_cleanup<Req, Resp>("dev.rq3", "dev.rs3",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op}; },
    [](const Req&, const shuttle::Meta&) { /* cleanup: no blocking */ });

// Requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});       // or send_now / send_ordered / send_unordered
auto rsps = call.wait_all(1_ms);               // n = request subscriber_count()
auto one = call.recv(1_ms);                    // optional
auto two = call.wait_for(2, 1_ms);
call.cancel();                                 // stop accepting replies
call.revoke();                                 // cancel + revoke the request frame
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

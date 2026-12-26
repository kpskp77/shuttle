# Request and response

**C++ header:** `<shuttle/requester.hpp>` ·
**SV package:** `shuttle_pkg` (`shuttle_requester`, `shuttle_call`, `shuttle_publisher`, `shuttle_subscribe_with_cleanup`)

`Requester<TReq, TResp, CReq, CResp>` / `shuttle_requester #(TReq, TResp, CReq, CResp)` is the
requester’s half of request/response; `Call<TResp>` / `shuttle_call #(TResp)` is one outstanding
request. C++ codec parameters default to `Codec<TReq>` / `Codec<TResp>`:
a type with an available codec crosses an SV or byte boundary automatically, while a type without
one still works inside C++; pass another codec type to select a different byte layout. SV codec
parameters default to `TReq` / `TResp`; both type tags come from
`shuttle_type_tag #(TReq)::get()` / `shuttle_type_tag #(TResp)::get()`, and the codec never sets
them. The responder’s half is `serve` in C++
and an ordinary subscription sink calling `shuttle_publisher::reply` in SystemVerilog. Both are
sugar over the ordinary publish/subscribe primitives plus the frame’s `corr_id`: the requester
allocates the id, subscribes a nonblocking response entry and routes replies by id; the responder
subscribes the request pattern and publishes the handler’s answer through `publish_now` with
`NowPolicy::skip`, echoing `corr_id`.

## At a glance

| Concept | C++ | SystemVerilog |
|---|---|---|
| Request side | `Requester<TReq, TResp, CReq, CResp>` | `shuttle_requester #(TReq, TResp, CReq, CResp)` |
| Outstanding request | `Call<TResp>` | `shuttle_call #(TResp)` |
| Responder registration | `serve` (blocking / nonblocking / cleanup) | `shuttle_subscribe` / `shuttle_subscribe_nb` / `shuttle_subscribe_with_cleanup` |
| Response publish | built into `serve` | `shuttle_publisher #(TResp, CResp)::reply` |
| Sending | `send_now`, `send_serial`, `send_ordered`, `send_unordered` | same four methods |
| Receiving | `recv`, `try_recv`, `wait_for` | `recv`, `try_recv`, `wait_for` |

## Requester and call {#requester-and-call}

::: code-group

```cpp [C++]
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>>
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
  [[nodiscard]] bool closed() const;

  [[nodiscard]] std::optional<TResp> recv();
  [[nodiscard]] std::optional<TResp> recv(weave::duration timeout);
  [[nodiscard]] std::optional<TResp> try_recv();
  std::vector<TResp> wait_for(std::size_t n);
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout);

  bool revoke();
  void close();
};
```

```systemverilog [SystemVerilog]
class shuttle_requester #(type TReq, type TResp, type CReq = TReq, type CResp = TResp)
    extends shuttle_reply_target_;
  function new(string req_topic, string resp_topic);

  function bit valid();
  function string last_error();
  function string req_topic();
  function string resp_topic();
  function int inflight();
  function longint stale_responses();

  function shuttle_call #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_call #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
endclass

class shuttle_call #(type TResp);
  function int unsigned corr_id();
  function shuttle_publication publication();
  function int queued();
  function bit closed();

  function bit try_recv(output TResp msg);
  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);

  function bit revoke();
  function void close();
endclass
```

:::

### Construction and correlation

Both topic names are required and must differ; otherwise no state is created. C++
`Requester` throws `std::invalid_argument` (`shuttle: request/response needs two non-empty topic
names`, `shuttle: request/response topics must differ`); SV `new` leaves `valid() == false`, sets
`last_error()` and logs a debug line. The request topic is validated as a concrete topic and bound
to `TReq` through the internal request publisher; the response topic is subscribed as a nonblocking
typed subscription of `TResp`, and a concrete response topic is type-bound to `TResp`. Malformed
names throw `TopicPatternError`; tag conflicts throw `TypeMismatchError` in C++. The concrete
request and response topics are bound to `TReq` and `TResp` eagerly during construction. SV
registers the response subscription first, then constructs the request publisher; if that request
publisher has `valid() == false`, SV unsubscribes the response subscription, clears the publisher,
and reports the constructor invalid with the publisher's `last_error()`, logging a debug line. C++
construction has no meaningful invalid-handle state: successful construction leaves `valid() ==
true`. SV `valid()` / `last_error()` report whether construction fully succeeded and why;
`req_topic()` / `resp_topic()` return the stored names even after failure.

`corr_id` is allocated from a process-global broker counter, skipping 0; C++ `next_corr_id()`
reports the next value. The same sequence serves C++ and SV requesters, so a shared response
topic cannot hand one id to two live calls. The id is written into the request frame’s
`Meta::corr_id`; the responder echoes it into the response frame. `send_*` returns a call whose
`corr_id()` is the allocated id.

### Sending and call lifetime

`send_serial` / `send_ordered` / `send_unordered` publish through the matching background flavor
and return immediately; `send_now` runs `publish_now` with the given policy (default `defer`) on
the caller’s stack. In all four, the call slot is registered before the frame is published, so a
nonblocking responder answering inside `publish_now` already finds the call and queues the reply;
after `send_now` returns, `queued()` is already 1 for such a reply. The returned call’s
`publication()` is the request frame handle and covers completion, failures,
`subscriber_count()` and `revoke_requested()`. If publishing throws in C++ (for example `send_now`
under `NowPolicy::reject` or a callback exception), the exception propagates to the caller and no
usable call is returned. In SV, a failed publish removes the slot and `send_*` returns `null` with
`last_error()` set; the request may already have reached targets, and the failure concerns the
completion handle.

A call stays in the requester table until closed or pruned. SV has no weak references, so a call
merely forgotten by the caller is not detectable: call `close()` or `revoke()` when done; closed
calls are removed from the table on the next send. C++ dropping a `Call` without closing leaves
its slot to expire; later replies are counted stale once the slot is pruned. Call `close()` or
`revoke()` explicitly when a call is no longer waited for.

### Reply routing

The response subscription is a nonblocking entry with value type `TResp` and codec type `CResp`;
it delivers on the responder’s stack or inline in `publish_now`. In C++, the typed subscription
decodes the frame to `TResp` and routes it by `corr_id` to the matching call’s queue. In SV,
`shuttle_requester::accept_response_` first checks that `corr_id` has a live, non-closed call,
then unpacks the frame through `CResp` and passes it to that call. Frames whose id has no live,
non-closed call (timed-out or pruned calls, closed calls, or replies published after the call was
closed) are counted in `stale_responses()`, never silently dropped; SV does not decode
them, and the receive path does not throw for them. A response
with a wrong type never reaches this requester because it is not a target. `inflight()` reports the
number of live call slots (expired slots are pruned on send); SV closed calls are pruned on the
next `send_*`, so a closed call can still be counted until then.

### Receiving

C++ `recv()` blocks until a reply is queued or the call is closed, then returns the oldest reply
in FIFO order. It never converts an already-queued reply into a timeout or a closed-call result: the
queue and closed flag are checked before any blocking point. Cancellation of the owning task
throws `weave::CancelledError`; `close()` on the call makes it return `std::nullopt`.
`recv(timeout)` checks the queue first, then waits at most `timeout`; it returns `std::nullopt` on
timeout or if the call was closed. `timeout <= 0` is an immediate query.

`try_recv()` takes the oldest queued reply without blocking and returns `std::nullopt` when an
invalid or closed call has none. It never waits for a reply that has not arrived.

`wait_for(n)` blocks until `n` replies are collected or the call is closed or revoked, returning
fewer replies in the latter two cases. `wait_for(n, timeout)` collects up to `n` replies within one
deadline shared by the whole call, not a deadline per reply. It returns as soon as `n` replies are
collected, or earlier when the call is closed or the deadline expires (then fewer than `n`, with a
debug log). The queue is checked before the wait; already delivered replies are never lost to a
deadline.

SV uses output arguments. `recv(ok, msg, timeout_fs)` returns the oldest reply in `msg` with
`ok = 1`; on timeout or when the call is closed it sets `ok = 0` and leaves `msg` unassigned. `timeout_fs = 0`
waits forever; the queue is checked before the deadline, so an already-queued reply is never lost to
a timeout. `try_recv(msg)` takes the oldest queued reply and returns 1, or returns 0 without waiting
when the queue is empty or the call is closed. `wait_for(n, out, timeout_fs)` behaves like the C++
form; `timeout_fs = 0` waits without a deadline until `n` replies arrive or the call closes. `out`
is always a new queue whose previous contents are deleted first. C++ invalid calls return
`std::nullopt` / an empty vector without blocking; SV failures are `null` handles rather than a
`valid()` check, and task cancellation propagates as an in-weave cancellation rather than a returned
status.

### Closing and revoking

`close()` is nonblocking and idempotent. It sets the closed flag, discards queued replies (unlike
`Mailbox::close()`, whose queue stays readable), wakes any parked `recv` or wait (which return
empty / `ok == 0`) and erases the call slot from the requester table; replies arriving later count
`stale_responses()`. It does not revoke the request frame.

`revoke()` is the composition `publication().revoke()` + `close()`: it tries to revoke the request
frame (returning the frame’s `revoke()` answer: true / 1 on the first call that moves an active
frame into revoking; false / 0 if already terminal or revoking, or if there is no publication), then
closes the call regardless. It is nonblocking and idempotent. Calling `close()` first and `revoke()` later
still attempts frame revocation in C++ (it does not short-circuit on the call’s closed flag); SV
returns 0 immediately when the call is already closed, without touching the frame. A revoked
request is settled by the broker and its later replies, if any, are discarded or counted stale.

### Call queries and publication

C++ `valid()` is false for a default-constructed call; `corr_id()` is 0, `publication()` is invalid,
`queued()` is 0 and `closed()` is true for an invalid call. `queued()` is the number of unread
replies queued for this call. `closed()` is the sticky closed flag. `publication()` returns
the request frame’s `Publication`; use it for `failures()`, `subscriber_count()` and
`revoke_requested()`. Once the request frame is done, `done()` is true.

SV `corr_id()` returns this request’s correlation id, never 0. `publication()` returns the request
frame’s `shuttle_publication` or `null` until the publish succeeded; it exposes `subscriber_count()`
(every target subscriber, not the reply count), `done()`, `wait_done()` and `first_error()`.

## Responding

### Registering the responder

::: code-group

```cpp [C++]
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   F&& handler, R&& on_cleanup);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler, R&& on_cleanup) = delete;
```

```systemverilog [SystemVerilog]
// A responder is an ordinary subscription callback plus a publisher:
//   shuttle_subscribe / shuttle_subscribe_nb / shuttle_subscribe_with_cleanup
//   shuttle_publisher #(TResp, CResp)::reply(resp, meta)
```

:::

In C++, `serve<TReq, TResp, CReq, CResp>(req_pattern, resp_topic, handler)` requires
`handler(const TReq&, const Meta&) -> TResp`, a blocking handler that may suspend. `CReq` and
`CResp` default to `Codec<TReq>` and `Codec<TResp>`: a type with an available codec crosses an SV
or byte boundary automatically, while a type without one still works inside C++; pass another
codec type to select a different byte layout. The
nonblocking
overload takes `nb(handler)` and invokes it synchronously on the publisher’s stack; that handler
must not block. The four-argument `serve` overload requires both
`handler(const TReq&, const Meta&) -> TResp` and `on_cleanup(const TReq&, const Meta&) -> void`; it
registers the blocking entry plus the cleanup hook, mirroring the three-argument `subscribe`
overload. Passing `nb(handler)` with `on_cleanup` is rejected by a deleted overload. The returned
`Subscription` is the request registration;
the response publisher is created for `TResp` with codec `CResp` on `resp_topic`, validating the
concrete name and binding the response tag (throwing `TopicPatternError` / `TypeMismatchError` on
failure).

In SystemVerilog there is no responder interface class or `serve` factory. A responder is an
ordinary subscription callback: register a `shuttle_sink`, `shuttle_sink_nb` or
`shuttle_cleanup_sink` on the request topic with `shuttle_subscribe`, `shuttle_subscribe_nb` or
`shuttle_subscribe_with_cleanup`, decode the request with
`shuttle_packer #(TReq, CReq)::unpack(payload)`, and answer with
`shuttle_publisher #(TResp, CResp)::reply(resp, meta)`. Both codec parameters default to
their value types, so a reflected message class needs neither written out. The subscription filter
is the request type tag: `shuttle_type_tag #(TReq)::get()`, or `TReq::type_tag` for a
cross-language responder. The sink owns the response publisher; the callback
implements no responder interface. `shuttle_subscribe` registers the blocking entry (`task
invoke`), which may consume simulation time and runs on the background chain. `shuttle_subscribe_nb`
registers the nonblocking entry (`function void invoke_nb`), invoked inline on the caller’s stack,
including inside `send_now`; it must not reach a blocking point. One registration is one entry;
register the same object twice if it needs both blocking and nonblocking entries.

### Topics and reply

The request `req_pattern` may be a subscription pattern (wildcards allowed); the response
`resp_topic` is a concrete topic. Both must be non-empty and must differ as strings; otherwise C++
`serve` throws `std::invalid_argument` before any subscription or publisher is created. A response
topic equal to the request pattern would deadlock the serial chain, hence the rejection. In SV the
subscription validates the request pattern and the response publisher validates the response topic,
both through the ordinary paths; `shuttle_requester` rejects an equal pair at construction, and a
hand-written responder chooses distinct names itself.

Each request invokes the handler (C++) or sink (SV) with the unpacked `TReq` and metadata. The
answer is published on `resp_topic` through `publish_now` with `NowPolicy::skip` /
`SHUTTLE_NOW_SKIP` and the request’s `corr_id`; C++ `serve` publishes the returned `TResp`
directly through `CResp`, SV calls `shuttle_publisher #(TResp, CResp)::reply(resp, meta)`. Blocking subscribers on the
response topic are never reply targets (`skipped()`). A nonblocking responder answers on the
requester’s stack before `send_now` returns; a blocking responder answers from the background
chain. C++ reply frames are internal and do not expose their `Publication`; SV `reply` returns the
response’s `shuttle_publication`. A null SV return with a debug line means the request frame was
revoked and the answer was withheld, with no error; a failed publish logs an error and returns
null.

Responses to a revoked request follow the revocation rules: the broker settles the request target,
and a response computed after revocation is not delivered as a reply because the request frame’s
terminal state is authoritative. Handler exceptions follow normal delivery failure rules: in C++
they become that request target’s `Failure` and are not thrown to the requester; SV has no
exceptions, and callback or publish failures are reported through the ordinary subscription and
publisher paths. `serve` / `shuttle_subscribe` never waits for request completion or manages `Call`
objects; requesters own their calls. Failures of response delivery are logged or recorded on the
internal response frame, while the request target settles normally unless the handler throws (C++)
or is revoked.

### Cleanup hook

C++ `serve` with an `on_cleanup` argument and SV `shuttle_subscribe_with_cleanup` attach a cleanup hook to the
blocking registration. C++ receives `on_cleanup(const TReq&, const Meta&)`; SV
`shuttle_cleanup_sink::cleanup(payload, meta)` receives the raw request payload and metadata and
decodes it itself when it needs the typed request. The hook runs in the revoking process before the
handler task is cancelled at its next in-weave blocking point, must not block, must be idempotent,
and releases what the handler acquired. There is no nonblocking cleanup variant. A hook exception (C++) or a nonzero SV return is
recorded as that target’s `Failure`, and the target settles `failed`.

## Failures

C++ reports these errors with exceptions; SV leaves a requester or call invalid (`valid() == false`,
`last_error()`, or `null`) and logs through the ordinary paths.

| Operation | Condition | C++ | SystemVerilog |
|---|---|---|---|
| Requester construction | empty or identical request/response topics | `std::invalid_argument` | `valid() == false`, `last_error()`, debug log |
| Requester construction | malformed request topic / response pattern; type binding conflict | `TopicPatternError` / `TypeMismatchError` | `valid() == false`, `last_error()`, DPI log |
| `send_now` | blocking target with `NowPolicy::reject`, callback exception, encode error | `CapabilityError` / original exception / `PublishError` propagates | returns `null` with `last_error()`; request may have reached targets |
| `send_serial` / `send_ordered` / `send_unordered` | publish failure | exception propagates | returns `null` with `last_error()` |
| `Call::recv`, `recv(d)`, `wait_for` / SV `recv`, `wait_for` | owning task cancelled while parked | `weave::CancelledError` | cancellation propagates |
| `Call::try_recv` / `shuttle_call::try_recv` | queue empty, invalid or closed call | `std::nullopt` | returns 0 |
| `Call::recv(d)` / `wait_for(n, d)` | deadline expires first | `std::nullopt` / fewer replies (no exception) | `ok == 0` / fewer replies |
| `Call::revoke` / `shuttle_call::revoke` | frame terminal or already revoking | returns `false`; call is still closed | returns `0`; call is still closed |
| `shuttle_call::revoke` | call already closed | C++ still attempts frame revocation | returns `0` without touching the frame |
| `serve` | empty or identical topics | `std::invalid_argument` | hand-written responder chooses distinct names |
| `serve` | malformed pattern/topic; type conflict | `TopicPatternError` / `TypeMismatchError` | subscription/publisher path logs |
| `serve` / responder callback | handler throws | request target `failed`, recorded on the requester’s call publication; no throw to requester | SV has no exceptions; failures recorded through publisher/subscription paths |
| `serve` cleanup overload / `shuttle_subscribe_with_cleanup` | hook fails on revocation (C++ throws; SV returns nonzero) | target `failed`; recorded as `Failure` | target `failed`; recorded as `Failure` |

## Example

::: code-group

```cpp [C++]
// Responder: blocking entry (may suspend), optional cleanup hook
auto svc = shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op * 2}; });
auto svc_nb = shuttle::serve<Req, Resp>("dev.rq2", "dev.rs2",
    shuttle::nb([](const Req& r, const shuttle::Meta&) { return Resp{r.op}; }));
auto svc_clean = shuttle::serve<Req, Resp>("dev.rq3", "dev.rs3",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op}; },
    [](const Req&, const shuttle::Meta&) { /* cleanup: no blocking */ });

// Requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});       // or send_now / send_ordered / send_unordered
auto first = call.wait_for(1, 1_ms);           // explicit expected count
auto one = call.recv(1_ms);                    // optional
auto queued = call.try_recv();                 // nonblocking: queued reply or nullopt
auto two = call.wait_for(2);                   // no deadline: wait for two or close
auto by_deadline = call.wait_for(2, 1_ms);     // the whole wait shares one deadline
call.close();                                  // stop accepting replies
call.revoke();                                 // close + revoke the request frame
call.corr_id(); call.publication(); call.queued(); call.closed();
client.inflight(); client.stale_responses();
```

```systemverilog [SystemVerilog]
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    XRqReq  req  = shuttle_packer #(XRqReq)::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription svc = shuttle_subscribe("sv.rq.req", new Doubler("sv.rq.resp"),
                                             XRqReq::type_tag);
if (svc == null) $fatal(1, "shuttle_subscribe failed");

shuttle_requester #(XRqReq, XRqResp) rq =
    new("sv.rq.req", "sv.rq.resp");
if (!rq.valid()) $fatal(1, "%s", rq.last_error());
shuttle_call #(XRqResp) call = rq.send_now(req);
if (call != null) begin
  bit ok;
  XRqResp reply;
  call.recv(ok, reply, weave_us(1));
  if (!ok) $fatal(1, "no reply");
end

// A nonblocking responder implements shuttle_sink_nb and registers with
// shuttle_subscribe_nb; a cleanup responder implements shuttle_cleanup_sink and
// registers with shuttle_subscribe_with_cleanup.
shuttle_subscription svc_nb = shuttle_subscribe_nb(
    "sv.rq2.req", new FastDoubler("sv.rq2.resp"), XRqReq::type_tag);
shuttle_subscription svc_clean = shuttle_subscribe_with_cleanup(
    "sv.rq3.req", new CleanDoubler("sv.rq3.resp"), XRqReq::type_tag);
```

:::

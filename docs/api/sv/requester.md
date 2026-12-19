# Request and response

## Answering a request

There is no responder interface class or `serve` factory. A responder is an ordinary subscription
callback: register a `shuttle_sink`, `shuttle_sink_nb` or `shuttle_cleanup_sink` on the request
topic with `shuttle_subscribe`, `shuttle_subscribe_nb` or `shuttle_subscribe_with_cleanup`, decode
the request with `TReq::unpack(payload)`, and answer with
`shuttle_publisher #(TResp)::reply(resp, meta)`. The sink owns the response publisher; the callback
implements no responder interface.

```systemverilog
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    XRqReq  req  = XRqReq::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription sub = shuttle_subscribe(
    "sv.rq.req", new Doubler("sv.rq.resp"), XRqReq::type_tag);
if (sub == null) $fatal(1, "%s", shuttle_c_last_error_());
```

- **Entry shape.** `shuttle_subscribe` registers the blocking entry (`task invoke`), which may
  consume simulation time and runs on the background chain. `shuttle_subscribe_nb` registers the
  nonblocking entry (`function void invoke_nb`), invoked inline on the caller's stack (including
  inside `send_now`), which must not reach a blocking point. `shuttle_subscribe_with_cleanup`
  registers a blocking entry with a cleanup hook. One registration is one entry; register the same
  object twice if it needs both blocking and nonblocking entries.
- **Answering.** `shuttle_publisher #(TResp)::reply(resp, meta)` publishes on the response topic
  with `publish_now` + `SHUTTLE_NOW_SKIP`, echoes `meta.corr_id` into the response frame's
  `shuttle_meta::corr_id`, and returns the response's `shuttle_publication`. A nonblocking callback
  therefore answers on the requester's stack before `send_now` returns; a blocking callback answers
  from the background chain. Blocking entries subscribed on the response topic are never reply
  targets and are counted `skipped()`. A null return with a debug line (no error) means the request
  frame was revoked and the answer was withheld; a failed publish logs an error and returns null.
- **Validation.** The subscription validates the request pattern and the response publisher
  validates the response topic through the ordinary paths. Request and response topics must differ:
  publishing a reply from inside the request callback on the same topic would deadlock the serial
  chain. A `shuttle_requester` rejects an equal pair at construction; a hand-written responder
  chooses distinct names itself.
- **Cleanup hook.** Register a `shuttle_cleanup_sink` through
  `shuttle_subscribe_with_cleanup`. Its `cleanup(payload, meta)` receives the raw request payload and
  metadata, runs in the revoking process before the callback is cancelled at its next in-weave
  blocking point, and must not block and must be idempotent; it decodes the payload itself when it
  needs the typed request. No nonblocking cleanup hook exists.
- **Failures.** SV has no exceptions. Registration and publish failures are reported through the
  ordinary subscription and publisher paths; the callback returns no status to the framework.

## Requester and call

```systemverilog
class shuttle_requester #(type TReq, type TResp) extends shuttle_reply_target_;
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
  function bit cancelled();

  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);
  task automatic wait_all(output TResp out[$], input longint timeout_fs = 0);

  function bit revoke();
  function void cancel();
endclass
```

| Requester member | Suspends | Contract |
|---|---|---|
| `new(req_topic, resp_topic)` | no | Validates non-empty and distinct topics; on error leaves `valid() == false`, `last_error()` set, logs debug. Subscribes the response topic as a nonblocking typed entry with `TResp::type_tag`; successful construction leaves `valid() == true`. |
| `valid()` / `last_error()` | no | Whether construction fully succeeded, and its reason. `req_topic()` / `resp_topic()` return the stored names (even after failure). |
| `inflight()` | no | Number of live slots in the requester's call table; cancelled calls are pruned on the next `send_*`, so a cancelled call can still be counted until then. |
| `stale_responses()` | no | Replies whose `corr_id` matched no live call: cancelled/timed-out/dropped calls. Counted, never reported as errors. |
| `send_now(req, policy)` | no (synchronous section) | Publishes through `publish_now` with default `SHUTTLE_NOW_DEFER`; returns a call or `null` on failure (reason in `last_error()`). A nonblocking responder's reply is already queued when this returns. |
| `send_serial(req, trig)` | no | Background serial publish; returns the call immediately; replies arrive later and are routed by `corr_id`. |
| `send_ordered(req, trig)` | no | Background publish, FIFO per subscriber; returns the call immediately. |
| `send_unordered(req, trig)` | no | Background publish, one independent task per target, no ordering; returns the call immediately. |

- **Correlation.** `corr_id` comes from `shuttle_c_take_corr_id_()`, the same broker-level sequence
  C++ requesters use. The value is never 0 (0 is reserved for uncorrelated frames). The call slot
  is registered in the requester's table before publishing, so a synchronous responder's reply
  finds it; if publishing fails, the slot is removed and `send_*` returns `null` with
  `last_error()` set (the request may already have reached targets; the failure concerns the
  completion handle).
- **Response routing.** The response subscription is nonblocking and delivers on the responder's
  stack (or inline in `publish_now`), so accepting a response is pure bookkeeping: unpack
  `TResp`, route by `corr_id`, queue on the call or count stale. Frames for an unknown or
  cancelled call are discarded and counted in `stale_responses()`. A response with the wrong type
  never reaches the requester (type-disjoint target).
- **Call lifetime.** A call stays in the requester table until cancelled/pruned; `publication()`
  is the request frame handle (null until publish succeeds) and exposes `subscriber_count()` (the
  expected reply count for `wait_all()`), `done()`, `wait_done()` and `first_error()`. SV has no
  weak references, so a call merely forgotten by the caller is not detectable: call `cancel()` or
  `revoke()` when done; cancelled calls are removed from the table on the next send.

### Call methods

| Member | Suspends | Contract |
|---|---|---|
| `corr_id()` | no | Correlation id of this request (never 0). |
| `publication()` | no | Request frame's `shuttle_publication`, or `null` until the publish succeeded. |
| `queued()` | no | Unread replies currently queued for this call. |
| `cancelled()` | no | Sticky cancellation flag. |
| `recv(ok, msg, timeout_fs)` | queued, at most bound | Returns the oldest reply in `msg` with `ok = 1`; on timeout or cancellation `ok = 0` and `msg` is left unassigned. `timeout_fs = 0` waits forever. Queue is checked before the deadline so an already-queued reply is never lost to a timeout. |
| `wait_for(n, out, timeout_fs)` | bounded | Collects up to `n` replies within one deadline for the whole wait (not per reply). Returns fewer than `n` if the deadline expires or the call is cancelled; `out` is always a new queue (deleted first). |
| `wait_all(out, timeout_fs)` | bounded | `wait_for(publication().subscriber_count(), out, timeout_fs)`; `n = 0` if `publication()` is null. Assumes each target answers exactly once; use `wait_for`/`recv` for a responder that may not answer. |
| `revoke()` | no | If already cancelled, returns 0 without touching the frame. Otherwise calls `publication().revoke()` (if valid), then `cancel()`; returns what the frame's `revoke()` answered (`1` newly accepted, `0` already terminal/revoking). Idempotent on the call. |
| `cancel()` | no | Stops accepting replies: sets cancelled, deletes queued replies, closes the wake notification (never suspends), wakes a blocked `recv`/wait to return `ok == 0`. Later replies count stale. Idempotent. |

## Request/response example

```systemverilog
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    XRqReq  req  = XRqReq::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription svc = shuttle_subscribe("sv.rq.req", new Doubler("sv.rq.resp"),
                                             XRqReq::type_tag);
if (svc == null) $fatal(1, "%s", shuttle_c_last_error_());

shuttle_requester #(XRqReq, XRqResp) rq = new("sv.rq.req", "sv.rq.resp");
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

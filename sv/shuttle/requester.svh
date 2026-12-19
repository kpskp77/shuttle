`ifndef SHUTTLE_REQUESTER_SVH
`define SHUTTLE_REQUESTER_SVH

// ── Requester: the requester's half of request/response ────────────────
// Counterpart of shuttle::Requester in include/shuttle/requester.hpp. A request
// goes out with a correlation id allocated by shuttle_c_take_corr_id_() — the
// same sequence the C++ side draws from — every reply carries that id back in
// shuttle_meta::corr_id, and the requester routes replies to the call that
// asked for them.
//
// The one DPI entry this leans on is the reason the class is not pure SV: the
// id counter is broker-level state, and an SV requester must not mint ids of
// its own or the two languages could hand the same one to two calls on a
// shared response topic.
//
// Usage:
//   shuttle_requester #(XRqReq, XRqResp) rq = new ("sv.rq.req", "sv.rq.resp");
//   if (!rq.valid()) $fatal(1, "%s", rq.last_error());
//   shuttle_call #(XRqResp) call = rq.send_now(req);
//   XRqResp reply;
//   bit ok;
//   if (call != null) call.recv(ok, reply, 1_000_000);  // 1us, package ticks
//
// Concurrency model: exactly one process runs at a time and suspends only at
// in-weave blocking points, so a reply published by a nonblocking responder is
// delivered inside the send_* call itself (queued() is already 1 when send_* returns).
// recv / wait_for / wait_all never suspend when a reply is already queued, and a
// reply already delivered is never lost to a deadline.

// ── Demux target base ──────────────────────────────────────────────────
// A subscription callback has to be a handlable object, but the reply queue
// belongs to the parameterized call, so the requester exposes one virtual hook
// that its own subclass overrides: the sink (non-parameterized) forwards into it.
class shuttle_reply_target_;
  virtual function void accept_response_(input byte payload[], input int unsigned corr_id);
    // Intentionally empty: shuttle_requester overrides it.
  endfunction
endclass

// Nonblocking response subscription callback: route the frame by corr_id.
// It runs on the responder's stack, so accepting is pure bookkeeping — a frame
// whose id matches no call is an expected event (cancelled or timed-out call),
// counted by the requester, never reported.
class shuttle_response_sink_ implements shuttle_sink_nb;
  local shuttle_reply_target_ link_;
  function new(shuttle_reply_target_ link);
    link_ = link;
  endfunction
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    if (link_ != null) link_.accept_response_(payload, meta.corr_id);
  endfunction
endclass

// ── Serve: the responder's half of request/response ────────────────────
// Counterpart of shuttle::serve() in include/shuttle/requester.hpp. The reply's
// payload is the answer the handler produces — the same thing C++ spells
// `TResp resp = fn(req, meta)`. SV has no overloading and no value-returning
// task, so the handler shape is named by the interface instead of by the
// argument's type:
//
//   shuttle_responder      -> ::blocking     task respond(req, meta, output resp)
//   shuttle_responder_nb   -> ::nonblocking  function TResp respond_nb(req, meta)
//
//   class Doubler implements shuttle_responder #(Rq, Rsp);
//     virtual task respond(input Rq req, input shuttle_meta meta, output Rsp resp);
//       #(10ns);                       // a blocking responder may wait to answer
//       resp      = new();
//       resp.data = req.op * 2;
//     endtask
//   endclass
//   svc = shuttle_serve #(Rq, Rsp)::blocking("sv.rq.req", "sv.rq.resp", new Doubler());
//   if (!svc.valid()) $fatal(1, "%s", svc.last_error());
//
//   ::with_cleanup takes the same handler plus a cleanup() method (see
//   shuttle_cleanup_responder), the SV twin of C++ serve_with_cleanup.
//
// Everything else stays the service's: the response publisher, unpacking, and
// the corr_id echo through shuttle_publisher::reply, so a responder never sees
// bytes or correlation ids. The entry is chosen by which factory is called —
// ::blocking(...) answers from the background chain (the export task, so it may
// consume simulation time), ::nonblocking(...) inline on the caller's stack —
// one-to-one with C++ serve(handler) vs serve(nb(handler)) and with
// shuttle_subscribe vs shuttle_subscribe_nb.
interface class shuttle_responder #(type TReq, type TResp);
  pure virtual task respond(input TReq req, input shuttle_meta meta, output TResp resp);
endclass

interface class shuttle_responder_nb #(type TReq, type TResp);
  pure virtual function TResp respond_nb(input TReq req, input shuttle_meta meta);
endclass

// A blocking responder whose registration also carries a cleanup hook
// (`::with_cleanup`). Same contract as shuttle_cleanup_sink — `cleanup` runs in
// the revoking process, before the delivery unit is cancelled, must not block
// and must be idempotent — but its argument is the *decoded* request, exactly
// what `respond` was handed: the adapter that owns this interface is
// parameterized, so decoding it there is what C++ does too (`const Req&`). The
// raw `byte payload[]` of shuttle_cleanup_sink is not a choice, only what an
// untyped registry object can receive. No nonblocking twin — an nb entry never
// reaches a blocking point to cancel at, so a hook there could never serve its purpose.
interface class shuttle_cleanup_responder #(type TReq, type TResp)
    extends shuttle_responder #(TReq, TResp);
  pure virtual function void cleanup(input TReq req, input shuttle_meta meta);
endclass

// Delivery adapters: one registration = one entry, so each adapter implements
// exactly the interface its factory registers and accepts exactly the handler
// shape that entry allows. The adapter only unpacks, calls the handler, and asks
// shuttle_publisher::reply for the corr_id echo.
class shuttle_serve_sink_ #(type TReq, type TResp) implements shuttle_sink;
  local shuttle_responder #(TReq, TResp) handler_;
  local shuttle_publisher #(TResp)       pub_;
  function new(shuttle_responder #(TReq, TResp) handler, shuttle_publisher #(TResp) pub);
    handler_ = handler;
    pub_     = pub;
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    TReq  req;
    TResp resp;
    req = TReq::unpack(payload);
    handler_.respond(req, meta, resp);
    // A revoked request is settled by the broker and never answered. Whether this delivery's
    // frame was revoked is the framework's fact, not the responder's: it is true both when a
    // revocation cancelled the responder's own wait (SHUTTLE_WAIT_CANCELLED) and when the
    // callback could not be interrupted at all, so the answer it computed afterwards is dropped
    // here instead of published to a requester that already gave up.
    if (shuttle_c_frame_revoked_() == 0) void'(pub_.reply(resp, meta));
  endtask
endclass

// The blocking adapter with a hook: registered through
// shuttle_subscribe_with_cleanup, which is what makes the registry route
// shuttle_sv_revoke_ into `cleanup` for this id.
class shuttle_serve_cleanup_sink_ #(type TReq, type TResp) extends shuttle_serve_sink_ #(TReq, TResp)
    implements shuttle_cleanup_sink;
  local shuttle_cleanup_responder #(TReq, TResp) handler_c_;
  function new(shuttle_cleanup_responder #(TReq, TResp) handler, shuttle_publisher #(TResp) pub);
    super.new(handler, pub);
    handler_c_ = handler;
  endfunction
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    handler_c_.cleanup(TReq::unpack(payload), meta);  // the typed layer decodes, as invoke does
  endfunction
endclass

class shuttle_serve_sink_nb_ #(type TReq, type TResp) implements shuttle_sink_nb;
  local shuttle_responder_nb #(TReq, TResp) handler_;
  local shuttle_publisher #(TResp)          pub_;
  function new(shuttle_responder_nb #(TReq, TResp) handler, shuttle_publisher #(TResp) pub);
    handler_ = handler;
    pub_     = pub;
  endfunction
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    TReq  req;
    TResp resp;
    req  = TReq::unpack(payload);
    resp = handler_.respond_nb(req, meta);
    void'(pub_.reply(resp, meta));
  endfunction
endclass

// ── shuttle_serve ──────────────────────────────────────────────────────
// Owns the responder plumbing for one service: validates the two topic names,
// subscribes on the request pattern, and answers every request through
// shuttle_publisher::reply, which echoes the request's corr_id into the
// response frame. Failures are reported through valid()/last_error() — never
// silently, never by an error-level line from here.
// Three factories, one per registration shape: ::blocking (a task that may
// suspend, no hook), ::nonblocking (a function, answers on the caller's stack),
// and ::with_cleanup (the blocking shape plus the hook `subscribe_with_cleanup`
// takes — mirror of C++ serve_with_cleanup). What the target counts as is never
// the service's decision: the broker settles it from its own state.
class shuttle_serve #(type TReq, type TResp);
  local shuttle_subscription sub_;
  local string               error_;

  static function shuttle_serve #(TReq, TResp) blocking(string req_pattern, string resp_topic,
                                                        shuttle_responder #(TReq, TResp) handler);
    shuttle_serve #(TReq, TResp)      svc = new();
    shuttle_publisher #(TResp)        pub;
    shuttle_serve_sink_ #(TReq, TResp) sink;
    if (!svc.prepare_(req_pattern, resp_topic, pub)) return svc;
    sink     = new (handler, pub);
    svc.sub_ = shuttle_subscribe(req_pattern, sink, TReq::type_tag);
    svc.report_(req_pattern, resp_topic, 1'b1);
    return svc;
  endfunction

  static function shuttle_serve #(TReq, TResp) with_cleanup(
      string req_pattern, string resp_topic, shuttle_cleanup_responder #(TReq, TResp) handler);
    shuttle_serve #(TReq, TResp)              svc = new();
    shuttle_publisher #(TResp)                pub;
    shuttle_serve_cleanup_sink_ #(TReq, TResp) sink;
    if (!svc.prepare_(req_pattern, resp_topic, pub)) return svc;
    sink     = new (handler, pub);
    svc.sub_ = shuttle_subscribe_with_cleanup(req_pattern, sink, TReq::type_tag);
    svc.report_(req_pattern, resp_topic, 1'b1);
    return svc;
  endfunction

  static function shuttle_serve #(TReq, TResp) nonblocking(string req_pattern, string resp_topic,
                                                           shuttle_responder_nb #(TReq, TResp) handler);
    shuttle_serve #(TReq, TResp)         svc = new();
    shuttle_publisher #(TResp)           pub;
    shuttle_serve_sink_nb_ #(TReq, TResp) sink;
    if (!svc.prepare_(req_pattern, resp_topic, pub)) return svc;
    sink     = new (handler, pub);
    svc.sub_ = shuttle_subscribe_nb(req_pattern, sink, TReq::type_tag);
    svc.report_(req_pattern, resp_topic, 1'b0);
    return svc;
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function string last_error();
    return error_;
  endfunction

  function shuttle_subscription subscription();
    return sub_;
  endfunction

  // Topic validation shared by both factories: on failure the handle stays
  // invalid with the reason in error_ and no publisher is created. A response
  // topic is an ordinary topic to the broker: replies go out with
  // NowPolicy::skip, so a blocking entry there is simply never a reply target.
  local function bit prepare_(string req_pattern, string resp_topic,
                             output shuttle_publisher #(TResp) pub);
    pub    = null;
    error_ = "";
    if (req_pattern.len() == 0 || resp_topic.len() == 0) begin
      error_ = "shuttle: serve needs two non-empty topic names";
      trace_requester_().debug(error_);
      return 0;
    end
    if (req_pattern == resp_topic) begin
      error_ = "shuttle: request and response topics must differ";
      trace_requester_().debug($sformatf("serve rejected: request and response topic are both '%s'",
                                        req_pattern));
      return 0;
    end
    pub = new (resp_topic);
    return 1;
  endfunction

  // Registration outcome: the registry logs the registration itself
  // (shuttle.sub), so this reports only the service's own reason on failure.
  local function void report_(string req_pattern, string resp_topic, bit blocking_entry);
    if (sub_ == null) begin
      error_ = shuttle_c_last_error_();
      trace_requester_().debug($sformatf("serve failed (request pattern '%s'): %s", req_pattern,
                                        error_));
    end else
      trace_requester_().debug($sformatf("responder registered on '%s' -> '%s' (%s entry)",
                                        req_pattern, resp_topic,
                                        shuttle_entry_name_(blocking_entry)));
  endfunction
endclass

// ── Call: one outstanding request and the replies belonging to it ──────
class shuttle_call #(type TResp);
  local int unsigned   corr_id_;
  local weave_notify   notify_;  // wakeup carrier: a reply arrived / the call was cancelled
  local TResp          items[$]; // replies not taken yet
  local bit            cancelled_;
  local shuttle_publication pub_;

  function new(int unsigned corr_id);
    corr_id_   = corr_id;
    notify_    = new ();
    cancelled_ = 0;
  endfunction

  function int unsigned corr_id();
    return corr_id_;
  endfunction

  // The request frame: subscriber_count() (what wait_all() asks), done() and
  // wait_done() live here. Null until the request publish succeeded.
  function shuttle_publication publication();
    return pub_;
  endfunction

  function int queued();
    return items.size();
  endfunction

  function bit cancelled();
    return cancelled_;
  endfunction

  // ── internal: called by shuttle_requester ─────────────────────────────
  // Attached after the publish call: the call slot has to exist before the
  // frame goes out, because a nonblocking responder answers inside it.
  function void attach_(shuttle_publication h);
    pub_ = h;
  endfunction

  // Delivery path — already routed here by corr_id.
  function void push_(input byte payload[]);
    items.push_back(TResp::unpack(payload));
    notify_.notify();
  endfunction

  function TResp take_();
    return items.pop_front();
  endfunction

  // Blocks until a reply is queued, the call is cancelled, or the deadline
  // (femtoseconds, 0 = wait forever) passes. The queue is checked first, so a
  // reply that is already there never turns into a timeout.
  local task automatic wait_nonempty_(output bit ok, input bit has_deadline,
                                     input longint deadline);
    bit hit;
    ok = 0;
    forever begin
      if (items.size() > 0) begin
        ok = 1;
        return;
      end
      if (cancelled_) return;
      // The deadline is checked here, not from the wait's `hit`: a notification
      // latches nothing, so the queue above is the only state, and a reply and
      // the timeout may land in the same time slot.
      if (has_deadline) begin
        if (weave_now() >= deadline) return;
        notify_.wait_notify_for(deadline - weave_now(), hit);
      end else begin
        notify_.wait_notify();
      end
    end
  endtask

  // Next reply. ok == 0 means the deadline passed or the call was cancelled
  // (SV has no TimeoutError to throw); timeout_fs == 0 waits forever.
  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
    bit     has_deadline;
    longint deadline;
    has_deadline = (timeout_fs > 0);
    deadline     = has_deadline ? (weave_now() + timeout_fs) : 0;
    wait_nonempty_(ok, has_deadline, deadline);
    if (!ok) return;
    msg = take_();
  endtask

  // Up to n replies before one deadline: the whole wait is bounded, not each
  // reply — same contract as Call::wait_for on the C++ side.
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);
    bit     ok;
    bit     has_deadline;
    longint deadline;
    out.delete();
    has_deadline = (timeout_fs > 0);
    deadline     = has_deadline ? (weave_now() + timeout_fs) : 0;
    while (out.size() < n) begin
      wait_nonempty_(ok, has_deadline, deadline);
      if (!ok) break;
      out.push_back(take_());
    end
  endtask

  // Every target is expected to answer exactly once (the request/response
  // convention), so the count is the request frame's target set, fixed when it
  // was published — a responder that never answers shows up as a timeout here,
  // not as an endless wait.
  task automatic wait_all(output TResp out[$], input longint timeout_fs = 0);
    int expected;
    expected = (pub_ != null) ? pub_.subscriber_count() : 0;
    wait_for(expected, out, timeout_fs);
  endtask

  // Revoke the request frame and stop accepting replies: the composition a
  // caller would otherwise write by hand (`publication().revoke()` then
  // `cancel()`). The return value is what the frame's revoke() answered — 0 when
  // it was already terminal or already revoking; the call is cancelled either
  // way, and a reply computed after the revocation is never published by the
  // serve adapters.
  function bit revoke();
    bit accepted = 0;
    if (cancelled_) return 0;
    if (pub_ != null) accepted = pub_.revoke();
    cancel();
    return accepted;
  endfunction

  // Stop accepting replies: queued ones are dropped, a parked recv / wait_*
  // returns ok == 0, and whatever still arrives is counted as stale by the
  // requester. Deterministic on purpose — a call nobody waits for any more is
  // finished explicitly, not by luck.
  function void cancel();
    if (cancelled_) return;
    trace_requester_().debug($sformatf("call corr=%0d cancelled (%0d unread replies discarded)",
                                      corr_id_, items.size()));
    cancelled_ = 1;
    items.delete();
    // Closed, not notified: weave_notify::close() never suspends, so cancel() stays a
    // nonblocking function (revoke() calls it) while the event goes away with the call.
    // A reply that still arrives queues as before: notify() on a closed notification
    // is a no-op, and the queue the requester reads is the state.
    notify_.close();
  endfunction
endclass

// ── Requester ──────────────────────────────────────────────────────────
class shuttle_requester #(type TReq, type TResp) extends shuttle_reply_target_;
  local string                    req_topic_;
  local string                    resp_topic_;
  local shuttle_publisher #(TReq) pub_;
  local shuttle_response_sink_     sink_;
  local shuttle_subscription      sub_;
  local shuttle_call #(TResp)     calls_[int unsigned];
  local longint                   stale_;
  local string                    error_;

  // Both topic names are required and must differ (a responder publishes the
  // reply from inside the request callback, so one shared topic would deadlock
  // the serial chain). Failures leave the handle invalid with the reason in
  // last_error(): SV has no exception to throw at the caller, so this is the
  // loudest quiet failure available — valid() is the one check that matters.
  function new(string req_topic, string resp_topic);
    req_topic_  = req_topic;
    resp_topic_ = resp_topic;
    stale_      = 0;
    error_      = "";
    if (req_topic.len() == 0 || resp_topic.len() == 0) begin
      error_ = "shuttle: request/response needs two non-empty topic names";
      trace_requester_().debug(error_);
      return;
    end
    if (req_topic == resp_topic) begin
      error_ = "shuttle: request and response topics must differ";
      trace_requester_().debug($sformatf("requester rejected: request and response topic are both '%s'",
                                        req_topic));
      return;
    end
    sink_ = new (this);
    sub_  = shuttle_subscribe_nb(resp_topic_, sink_, TResp::type_tag);
    if (sub_ == null) begin
      error_ = shuttle_c_last_error_();
      trace_requester_().debug($sformatf("requester failed (response topic '%s'): %s", resp_topic_,
                                        error_));
      return;
    end
    pub_ = new (req_topic_);
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function string last_error();
    return error_;
  endfunction

  function string req_topic();
    return req_topic_;
  endfunction

  function string resp_topic();
    return resp_topic_;
  endfunction

  function int inflight();
    return calls_.num();
  endfunction

  // Replies that arrived for a call nobody waits for any more (cancelled before
  // the answer, or published after the call was pruned): counted, never silently
  // dropped.
  function longint stale_responses();
    return stale_;
  endfunction

  // ── Demux (delivery path) ─────────────────────────────────────────────
  virtual function void accept_response_(input byte payload[], input int unsigned corr_id);
    shuttle_call #(TResp) call;
    if (!calls_.exists(corr_id)) begin
      stale_++;
      trace_requester_().trace($sformatf("reply corr=%0d has no live call, discarding (stale %0d)",
                                        corr_id, stale_));
      return;
    end
    call = calls_[corr_id];
    if (call.cancelled()) begin
      stale_++;
      trace_requester_().trace($sformatf("reply corr=%0d belongs to a cancelled call, discarding (stale %0d)",
                                        corr_id, stale_));
      return;
    end
    call.push_(payload);
  endfunction

  // Cancelled calls leave the table on the next send, so it stays bounded by the
  // calls still in flight. (SV has no weak references: a call the caller merely
  // forgot is not detectable, so cancel it.)
  local function void prune_();
    foreach (calls_[id])
      if (calls_[id].cancelled()) calls_.delete(id);
  endfunction

  local function void pack_req_(TReq req, output byte payload[]);
    byte q[$];
    TReq::pack_obj(q, req);
    shuttle_q2a_(q, payload);
  endfunction

  // Shared front half of send_*: validate, prune, allocate the id, and register
  // the slot before the frame goes out — a nonblocking responder replies inside
  // the publish call and that reply has to find its call.
  local function shuttle_call #(TResp) begin_call_(output int unsigned corr_id);
    shuttle_call #(TResp) call;
    corr_id = 0;
    if (!valid()) begin
      error_ = "shuttle: empty requester handle";
      trace_requester_().debug(error_);
      return null;
    end
    prune_();
    corr_id         = int'(shuttle_c_take_corr_id_());
    call            = new (corr_id);
    calls_[corr_id] = call;
    trace_requester_().trace($sformatf("request corr=%0d on '%s' -> '%s'", corr_id, req_topic_,
                                      resp_topic_));
    return call;
  endfunction

  // Shared back half: attach the request frame, or fail the call (null return,
  // reason in last_error()). The request may well have reached its targets
  // already — the failure is about the completion handle, not the delivery.
  local function shuttle_call #(TResp) finish_(shuttle_call #(TResp) call, int pid);
    shuttle_publication h;
    if (pid <= 0) begin
      error_ = shuttle_c_last_error_();
      trace_requester_().debug($sformatf("request corr=%0d was not published: %s", call.corr_id(),
                                        error_));
      calls_.delete(call.corr_id());
      return null;
    end
    h = new (pid);
    call.attach_(h);
    trace_requester_().trace($sformatf("call corr=%0d accepted (pub %0d)", call.corr_id(), pid));
    return call;
  endfunction

  // Send through publish_now: nonblocking responders answer on this stack, so
  // the reply is already queued when this returns.
  function shuttle_call #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
    int unsigned          corr_id;
    shuttle_call #(TResp) call;
    byte                  payload[];
    call = begin_call_(corr_id);
    if (call == null) return null;
    pack_req_(req, payload);
    return finish_(call, shuttle_c_publish_now_(req_topic_, TReq::type_tag, payload, policy, corr_id));
  endfunction

  // Send through publish_serial: background chain, replies arrive later (recv /
  // wait_* parks at a blocking point on the call's own event, never on the request frame).
  function shuttle_call #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_call #(TResp) call;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    call = begin_call_(corr_id);
    if (call == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(call, shuttle_c_publish_serial_(req_topic_, TReq::type_tag, payload, kind, arg, name,
                                                corr_id));
  endfunction

  // Send through publish_ordered: one task per target, replies interleave.
  function shuttle_call #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_call #(TResp) call;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    call = begin_call_(corr_id);
    if (call == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(
        call, shuttle_c_publish_ordered_(req_topic_, TReq::type_tag, payload, kind, arg, name,
                                           corr_id));
  endfunction

  // Send through publish_unordered: one task per target, no chain and no order
  // guarantee; replies may interleave with other requests for the same target.
  function shuttle_call #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_call #(TResp) call;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    call = begin_call_(corr_id);
    if (call == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(
        call, shuttle_c_publish_unordered_(req_topic_, TReq::type_tag, payload, kind, arg, name,
                                             corr_id));
  endfunction
endclass

`endif  // SHUTTLE_REQUESTER_SVH

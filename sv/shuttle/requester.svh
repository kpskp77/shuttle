`ifndef SHUTTLE_REQUESTER_SVH
`define SHUTTLE_REQUESTER_SVH

// ── Requester: the requester's half of request/response ────────────────
// Counterpart of shuttle::Requester in include/shuttle/requester.hpp. A request
// goes out with a correlation id allocated by shuttle_c_take_corr_id_() — the
// same sequence the C++ side draws from — every reply carries that id back in
// shuttle_meta::corr_id, and the requester routes replies to the request handle that
// asked for them.
//
// The one DPI entry this leans on is the reason the class is not pure SV: the
// id counter is broker-level state, and an SV requester must not mint ids of
// its own or the two languages could hand the same one to two requests on a
// shared response topic.
//
// Usage:
//   shuttle_requester #(XRqReq, XRqResp) rq = new ("sv.rq.req", "sv.rq.resp");
//   if (!rq.valid()) $fatal(1, "%s", rq.last_error());
//   shuttle_request_handle #(XRqResp) handle = rq.send_now(req);
//   XRqResp reply;
//   bit ok;
//   if (handle != null) handle.recv(ok, reply, 1_000_000);  // 1us, package ticks
//
// Concurrency model: exactly one process runs at a time and suspends only at
// in-weave blocking points, so a reply published by a nonblocking responder is
// delivered inside the send_* call itself (queued() is already 1 when send_* returns).
// recv / wait_for never suspend when a reply is already queued, try_recv never
// waits, and a reply already delivered is never lost to a deadline.
//
// Responder side: there is no responder interface class or serve factory. Register a
// plain shuttle_sink / shuttle_sink_nb / shuttle_cleanup_sink on the request topic and
// answer inside the callback with shuttle_publisher #(TResp)::reply(resp, meta), which
// unpacks the request type on the user's side and echoes meta.corr_id into the reply.

// ── Demux target base ──────────────────────────────────────────────────
// A subscription callback has to be a handlable object, but the reply queue
// belongs to the parameterized request handle, so the requester exposes one virtual hook
// that its own subclass overrides: the sink (non-parameterized) forwards into it.
class shuttle_reply_target_;
  virtual function void accept_response_(const ref byte payload[], input int unsigned corr_id);
    // Intentionally empty: shuttle_requester overrides it.
  endfunction
endclass

// Nonblocking response subscription callback: route the frame by corr_id.
// It runs on the responder's stack, so accepting is pure bookkeeping — a frame
// whose id matches no request is an expected event (closed or timed-out request),
// counted by the requester, never reported.
class shuttle_response_sink_ implements shuttle_sink_nb;
  local shuttle_reply_target_ link_;
  function new(shuttle_reply_target_ link);
    link_ = link;
  endfunction
  virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
    if (link_ != null) link_.accept_response_(payload, meta.corr_id);
  endfunction
endclass

// ── RequestHandle: one outstanding request and the replies belonging to it ──
class shuttle_request_handle #(type TResp);
  local int unsigned   corr_id_;
  local weave_notify   notify_;  // wakeup carrier: a reply arrived / the handle was closed
  local TResp          items[$]; // replies not taken yet
  local bit            closed_;
  local shuttle_publication pub_;

  function new(int unsigned corr_id);
    corr_id_   = corr_id;
    notify_    = new ();
    closed_ = 0;
  endfunction

  function int unsigned corr_id();
    return corr_id_;
  endfunction

  // The request frame: subscriber_count() (every target subscriber, not the
  // reply count), done() and wait_done() live here. Null until the request
  // publish succeeded.
  function shuttle_publication publication();
    return pub_;
  endfunction

  function int queued();
    return items.size();
  endfunction

  function bit closed();
    return closed_;
  endfunction

  // ── internal: called by shuttle_requester ─────────────────────────────
  // Attached after the publish call: the slot has to exist before the
  // frame goes out, because a nonblocking responder answers inside it.
  function void attach_(shuttle_publication h);
    pub_ = h;
  endfunction

  // Delivery path — already routed here by corr_id.
  function void push_(input TResp reply);
    items.push_back(reply);
    notify_.notify();
  endfunction

  function TResp take_();
    return items.pop_front();
  endfunction

  // Blocks until a reply is queued, the handle is closed, or the deadline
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
      if (closed_) return;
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

  // Non-blocking form: take the oldest queued reply; 0 when none is queued
  // or the handle is closed.
  function bit try_recv(output TResp msg);
    if (items.size() == 0) return 0;
    msg = take_();
    return 1;
  endfunction

  // Next reply. ok == 0 means the deadline passed or the handle was closed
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
  // reply — same contract as RequestHandle::wait_for on the C++ side; timeout_fs == 0
  // waits forever.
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

  // Revoke the request frame and stop accepting replies: the composition a
  // caller would otherwise write by hand (`publication().revoke()` then
  // `close()`). The return value is what the frame's revoke() answered — 0 when
  // it was already terminal or already revoking; the handle is closed either
  // way, and a reply computed after the revocation is withheld by
  // shuttle_publisher::reply.
  function bit revoke();
    bit accepted = 0;
    if (closed_) return 0;
    if (pub_ != null) accepted = pub_.revoke();
    close();
    return accepted;
  endfunction

  // Stop accepting replies: queued ones are dropped, a parked recv / wait_*
  // returns ok == 0, and whatever still arrives is counted as stale by the
  // requester. Deterministic on purpose — a handle nobody waits for any more is
  // finished explicitly, not by luck.
  function void close();
    if (closed_) return;
    trace_requester_().debug($sformatf("request corr=%0d closed (%0d unread replies discarded)",
                                      corr_id_, items.size()));
    closed_ = 1;
    items.delete();
    // Closed, not notified: weave_notify::close() never suspends, so close() stays a
    // nonblocking function (revoke() calls it) while the event goes away with the handle.
    // A reply that still arrives queues as before: notify() on a closed notification
    // is a no-op, and the queue the requester reads is the state.
    notify_.close();
  endfunction
endclass

// ── Requester ──────────────────────────────────────────────────────────
class shuttle_requester #(type TReq, type TResp, type CReq = TReq, type CResp = TResp)
    extends shuttle_reply_target_;
  local string                    req_topic_;
  local string                    resp_topic_;
  local string                    treq_tag_;
  local string                    tresp_tag_;
  local shuttle_publisher #(TReq, CReq) pub_;
  local shuttle_request_handle #(TResp)     handles_[int unsigned];
  local longint                   stale_;
  local string                    error_;

  // Both topic names are required and must differ (a responder publishes the
  // reply from inside the request callback, so one shared topic would deadlock
  // the serial chain). Failures leave the handle invalid with the reason in
  // last_error(): SV has no exception to throw at the caller, so this is the
  // loudest quiet failure available — valid() is the one check that matters.
  function new(string req_topic, string resp_topic);
    shuttle_response_sink_ sink;
    shuttle_subscription  sub;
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
    treq_tag_   = shuttle_type_tag #(TReq)::get();
    tresp_tag_  = shuttle_type_tag #(TResp)::get();
    sink = new (this);
    sub  = shuttle_subscriber #(TResp)::sub_nb(resp_topic_, sink);
    if (sub == null) begin
      error_ = shuttle_c_last_error_();
      trace_requester_().debug($sformatf("requester failed (response topic '%s'): %s", resp_topic_,
                                        error_));
      return;
    end
    pub_ = new (req_topic_);
    if (pub_ == null || !pub_.valid()) begin
      error_ = (pub_ != null) ? pub_.last_error() : shuttle_c_last_error_();
      sub.unsubscribe();
      pub_ = null;
      trace_requester_().debug($sformatf("requester failed (request topic '%s'): %s",
                                        req_topic_, error_));
      return;
    end
  endfunction

  function bit valid();
    return pub_ != null && pub_.valid();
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
    return handles_.num();
  endfunction

  // Replies that arrived for a request nobody waits for any more (closed before
  // the answer, or published after the request was pruned): counted, never silently
  // dropped.
  function longint stale_responses();
    return stale_;
  endfunction

  // ── Demux (delivery path) ─────────────────────────────────────────────
  virtual function void accept_response_(const ref byte payload[], input int unsigned corr_id);
    shuttle_request_handle #(TResp) handle;
    if (!handles_.exists(corr_id)) begin
      stale_++;
      trace_requester_().trace($sformatf("reply corr=%0d has no live request, discarding (stale %0d)",
                                        corr_id, stale_));
      return;
    end
    handle = handles_[corr_id];
    if (handle.closed()) begin
      stale_++;
      trace_requester_().trace($sformatf("reply corr=%0d belongs to a closed request, discarding (stale %0d)",
                                        corr_id, stale_));
      return;
    end
    handle.push_(shuttle_packer #(TResp, CResp)::unpack(payload));
  endfunction

  // Closed handles leave the table on the next send, so it stays bounded by the
  // requests still in flight. (SV has no weak references: a handle the caller merely
  // forgot is not detectable, so close it.)
  local function void prune_();
    foreach (handles_[id])
      if (handles_[id].closed()) handles_.delete(id);
  endfunction

  local function void pack_req_(TReq req, output byte payload[]);
    byte q[$];
    CReq::encode(q, req);
    shuttle_q2a_(q, payload);
  endfunction

  // Shared front half of send_*: validate, prune, allocate the id, and register
  // the slot before the frame goes out — a nonblocking responder replies inside
  // the publish call and that reply has to find its request handle.
  local function shuttle_request_handle #(TResp) begin_request_(output int unsigned corr_id);
    shuttle_request_handle #(TResp) handle;
    corr_id = 0;
    if (!valid()) begin
      error_ = "shuttle: empty requester handle";
      trace_requester_().debug(error_);
      return null;
    end
    prune_();
    corr_id         = int'(shuttle_c_take_corr_id_());
    handle          = new (corr_id);
    handles_[corr_id] = handle;
    trace_requester_().trace($sformatf("request corr=%0d on '%s' -> '%s'", corr_id, req_topic_,
                                      resp_topic_));
    return handle;
  endfunction

  // Shared back half: attach the request frame, or fail the request (null return,
  // reason in last_error()). The request may well have reached its targets
  // already — the failure is about the completion handle, not the delivery.
  local function shuttle_request_handle #(TResp) finish_(shuttle_request_handle #(TResp) handle, int pid);
    shuttle_publication h;
    if (pid <= 0) begin
      error_ = shuttle_c_last_error_();
      trace_requester_().debug($sformatf("request corr=%0d was not published: %s", handle.corr_id(),
                                        error_));
      handles_.delete(handle.corr_id());
      return null;
    end
    h = new (pid);
    handle.attach_(h);
    trace_requester_().trace($sformatf("request corr=%0d accepted (pub %0d)", handle.corr_id(), pid));
    return handle;
  endfunction

  // Send through publish_now: nonblocking responders answer on this stack, so
  // the reply is already queued when this returns.
  function shuttle_request_handle #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
    int unsigned          corr_id;
    shuttle_request_handle #(TResp) handle;
    byte                  payload[];
    handle = begin_request_(corr_id);
    if (handle == null) return null;
    pack_req_(req, payload);
    return finish_(handle, shuttle_c_publish_now_(req_topic_, treq_tag_, payload, policy, corr_id));
  endfunction

  // Send through publish_serial: background chain, replies arrive later (recv /
  // wait_* parks at a blocking point on the handle's own event, never on the request frame).
  function shuttle_request_handle #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_request_handle #(TResp) handle;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    handle = begin_request_(corr_id);
    if (handle == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(handle, shuttle_c_publish_serial_(req_topic_, treq_tag_, payload, kind, arg, name,
                                                corr_id));
  endfunction

  // Send through publish_ordered: one task per target, replies interleave.
  function shuttle_request_handle #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_request_handle #(TResp) handle;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    handle = begin_request_(corr_id);
    if (handle == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(
        handle, shuttle_c_publish_ordered_(req_topic_, treq_tag_, payload, kind, arg, name,
                                           corr_id));
  endfunction

  // Send through publish_unordered: one task per target, no chain and no order
  // guarantee; replies may interleave with other requests for the same target.
  function shuttle_request_handle #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
    int unsigned          corr_id;
    shuttle_request_handle #(TResp) handle;
    byte                  payload[];
    int                   kind;
    longint               arg;
    string                name;
    handle = begin_request_(corr_id);
    if (handle == null) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_req_(req, payload);
    return finish_(
        handle, shuttle_c_publish_unordered_(req_topic_, treq_tag_, payload, kind, arg, name,
                                             corr_id));
  endfunction
endclass

`endif  // SHUTTLE_REQUESTER_SVH

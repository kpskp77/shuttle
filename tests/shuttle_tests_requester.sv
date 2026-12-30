// ============================================================================
// shuttle_tests_requester.sv — SV requester against SV and C++ responders, and the SV responder side the C++
// requester test (tests/shuttle_tests_requester.cpp case11) calls
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_requester;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // ── Responder side: a plain sink owns the response publisher and answers with pub.reply —
  //    reply echoes meta.corr_id, so the answer never mentions the id. A blocking sink may
  //    wait before answering, which is why its entry is a task.
  class SvRqPlusOne implements shuttle_sink;
    local shuttle_publisher #(XRqResp) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req       = shuttle_packer #(XRqReq)::unpack(payload);
      resp      = new();
      resp.data = req.op * 2 + 1;
      void'(pub_.reply(resp, meta));
    endtask
  endclass

  // ── The same doubling used by the SV-local cases, in the nonblocking shape ──
  class SvRqDouble implements shuttle_sink_nb;
    local shuttle_publisher #(XRqResp) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req       = shuttle_packer #(XRqReq)::unpack(payload);
      resp      = new();
      resp.data = req.op * 2;
      void'(pub_.reply(resp, meta));
    endfunction
  endclass

  // ── A blocking sink that consumes simulation time before answering: the reply cannot be
  //    produced on the requester's stack ──────────────────────────────────────────────────────
  class SvRqDelay implements shuttle_sink;
    local shuttle_publisher #(XRqResp) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      #(1ns);
      resp      = new();
      resp.data = req.op + 1000;
      void'(pub_.reply(resp, meta));
    endtask
  endclass

  // ── A blocking sink that waits with out-of-weave blocking for a while: the revocation case needs a callback
  //    still in out-of-weave blocking in its own SV delay when the frame is revoked ──────
  class SvRqSlow implements shuttle_sink;
    local shuttle_publisher #(XRqResp) pub_;
    int entered = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      entered++;
      #(10ns);
      resp      = new();
      resp.data = req.op + 2000;
      void'(pub_.reply(resp, meta));  // withheld by reply() if the request was revoked meanwhile
    endtask
  endclass

  // ── A blocking sink parked at an in-weave blocking point instead of an SV delay: the revocation is
  //    injected at that wait, so the callback returns before the frame it waits for completes ───
  class SvRqGate implements shuttle_sink;
    local shuttle_publisher #(XRqResp) pub_;
    shuttle_publication gate;     // a frame that is still in flight when the request is revoked
    int                 entered = 0;
    longint             left_at = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      entered++;
      gate.wait_done();           // an in-weave blocking point: cancellable, unlike #(N)
      left_at   = weave_now();
      resp      = new();
      resp.data = req.op;
      void'(pub_.reply(resp, meta));
    endtask
  endclass

  // A blocking sink that holds its frame, so the case owns a publication that stays in flight.
  class SvHold implements shuttle_sink;
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      #(10us);
    endtask
  endclass

  // ── Revoking a request: the target is counted revoked and no reply is published, and the SV side
  //    declares nothing — a callback in out-of-weave blocking (an SV delay) runs on, one parked at a
  //    C++ blocking point is released early (SHUTTLE_WAIT_CANCELLED) and the framework withholds its answer ─────────
  task automatic case_sv_responder_revoked();
    automatic SvRqSlow                             slow  = new ("sv.rq.rev.slow.resp");
    automatic shuttle_subscription                 slow_sub = shuttle_subscriber #(XRqReq)::sub("sv.rq.rev.slow.req", slow);
    automatic shuttle_requester #(XRqReq, XRqResp) slow_rq = new ("sv.rq.rev.slow.req",
                                                                  "sv.rq.rev.slow.resp");
    automatic SvRqGate                             gt    = new ("sv.rq.rev.gate.resp");
    automatic shuttle_subscription                 gt_sub = shuttle_subscriber #(XRqReq)::sub("sv.rq.rev.gate.req", gt);
    automatic shuttle_requester #(XRqReq, XRqResp) gt_rq = new ("sv.rq.rev.gate.req",
                                                                "sv.rq.rev.gate.resp");
    automatic SvHold                               hold = new ();
    automatic shuttle_subscription                 hsub = shuttle_subscriber #(XMsg)::sub("sv.rq.rev.hold", hold);
    automatic shuttle_publisher #(XMsg)            hpub = new ("sv.rq.rev.hold");
    automatic XMsg                                 hm   = new ();
    automatic XRqReq                               req  = new ();
    automatic shuttle_request_handle #(XRqResp)              call;
    automatic XRqResp                              all[$];
    automatic longint                              t0;

    check(slow_sub != null && slow_rq.valid(), "svrq.rev_slow_valid");
    check(gt_sub != null && gt_rq.valid() && hsub != null, "svrq.rev_gate_valid");
    req.op = 5;

    // (1) in out-of-weave blocking (an SV delay): the callback finishes its wait and returns as if nothing had
    //     happened, and the target is still settled revoked
    call = slow_rq.send_serial(req);
    check(call != null, "svrq.rev_slow_call");
    for (int i = 0; i < 1_000 && slow.entered == 0; i++) #(1ns);
    check(slow.entered == 1, "svrq.rev_slow_entered");
    check(call.publication().revoke() != 0, "svrq.rev_slow_accepted");
    call.publication().wait_done();
    check(call.publication().revoked() == 1, "svrq.rev_slow_counted");
    check(call.publication().finished() == 1 && call.publication().subscriber_count() == 1,
          "svrq.rev_slow_finished");
    check(call.publication().first_error() == "", "svrq.rev_slow_no_failure");
    call.wait_for(1, all, weave_us(1));
    check(all.size() == 0, "svrq.rev_slow_no_reply");

    // (2) parked at a C++ blocking point: that wait is cancelled, so the responder returns long before the
    //     frame it waits for (held for 10us) completes — and still no reply goes out
    hm.addr     = 1;
    gt.gate     = hpub.publish_serial(hm);
    check(gt.gate != null && gt.gate.done() == 0, "svrq.rev_gate_in_flight");
    call = gt_rq.send_serial(req);
    check(call != null, "svrq.rev_gate_call");
    for (int i = 0; i < 1_000 && gt.entered == 0; i++) #(1ns);
    check(gt.entered == 1, "svrq.rev_gate_entered");
    t0 = weave_now();
    check(call.publication().revoke() != 0, "svrq.rev_gate_accepted");
    call.publication().wait_done();
    check(gt.left_at < t0 + weave_us(1), "svrq.rev_gate_wait_cancelled");
    check(gt.gate.done() == 0, "svrq.rev_gate_still_in_flight");
    check(call.publication().revoked() == 1, "svrq.rev_gate_counted");
    check(call.publication().first_error() == "", "svrq.rev_gate_no_failure");
    call.wait_for(1, all, weave_us(1));
    check(all.size() == 0, "svrq.rev_gate_no_reply");
    gt.gate.wait_done();            // the held frame still completes normally
    check(gt.gate.revoked() == 0, "svrq.rev_gate_not_revoked");
  endtask

  // ── Closing a request handle stops delivery of later replies, but revoking afterwards still
  //    revokes the in-flight request frame ──────────────────────────────────────────────────────
  task automatic case_sv_close_then_revoke();
    automatic SvRqDelay                            svc = new ("sv.rq.closerev.resp");
    automatic shuttle_subscription                 sub = shuttle_subscriber #(XRqReq)::sub("sv.rq.closerev.req", svc);
    automatic shuttle_requester #(XRqReq, XRqResp) rq  = new ("sv.rq.closerev.req", "sv.rq.closerev.resp");
    automatic XRqReq                               req = new ();
    automatic XRqResp                              all[$];
    automatic shuttle_request_handle #(XRqResp)    call;

    req.op = 6;
    call   = rq.send_serial(req);
    check(call != null && call.publication() != null, "svrq.closerev_call");
    if (call != null) begin
      call.close();
      check(call.closed(), "svrq.closerev_closed");
      check(call.revoke(), "svrq.closerev_revoke_accepted_after_close");
      check(call.publication().revoked() == 1, "svrq.closerev_frame_revoked");
      call.publication().wait_done();
      check(call.publication().done() != 0, "svrq.closerev_done");
      call.wait_for(1, all, weave_us(1));
      check(all.size() == 0, "svrq.closerev_no_reply");
      check(rq.stale_responses() == 0, "svrq.closerev_reply_withheld");
    end

    // Without revoke, closing alone leaves the frame alive and the late answer is stale.
    call = rq.send_serial(req);
    check(call != null, "svrq.closerev_second_call");
    if (call != null) begin
      call.close();
      call.publication().wait_done();
      check(rq.stale_responses() == 1, "svrq.closerev_close_only_is_stale");
    end
  endtask

  // ── A cleanup sink: the registration carries a cleanup hook (`shuttle_subscriber #(T)::sub_with_cleanup`).
  //    The hook runs in the revoking process with the raw payload before the callback's own wait is
  //    cancelled, so cleanup decodes the request again — the SV twin of C++ serve(..., on_cleanup)
  class SvRqClean implements shuttle_sink_with_cleanup;
    local shuttle_publisher #(XRqResp) pub_;
    shuttle_publication gate;
    int                 entered    = 0;
    int                 hook_count = 0;
    int unsigned        hook_op    = 0;
    longint             hook_seq   = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      entered++;
      gate.wait_done();          // cancelled by the revocation, so the answer below is dropped
      resp      = new();
      resp.data = req.op;
      void'(pub_.reply(resp, meta));
    endtask
    virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
      XRqReq req;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      hook_count++;
      hook_op  = req.op;
      hook_seq = meta.topic_seq;
      return 0;
    endfunction
  endclass

  // ── The same hook behind an SV delay: the callback cannot be interrupted at all, and the hook
  //    still runs — it is a pre-cancel side effect, not a report the callback makes ─────────────
  class SvRqCleanSlow implements shuttle_sink_with_cleanup;
    local shuttle_publisher #(XRqResp) pub_;
    int entered    = 0;
    int hook_count = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XRqReq  req;
      XRqResp resp;
      req = shuttle_packer #(XRqReq)::unpack(payload);
      entered++;
      #(10ns);
      resp      = new();
      resp.data = req.op + 3000;
      void'(pub_.reply(resp, meta));  // withheld: the request was revoked during the delay
    endtask
    virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
      hook_count++;
      return 0;
    endfunction
  endclass

  // ── Revoking through the handle: `shuttle_request_handle::revoke()` is the one verb a requester needs (the
  //    frame is revoked, so the responder is released and its answer withheld, and the handle stops
  //    accepting replies), and `::with_cleanup` gives the service its release hook ───────────────
  task automatic case_sv_call_revoke();
    automatic SvRqClean cl = new ("sv.rq.call.rev.resp");

    automatic shuttle_subscription cl_sub = shuttle_subscriber #(XRqReq)::sub_with_cleanup("sv.rq.call.rev.req", cl);
    automatic shuttle_requester #(XRqReq, XRqResp) cl_rq = new ("sv.rq.call.rev.req",
                                                                "sv.rq.call.rev.resp");
    automatic SvRqCleanSlow slow = new ("sv.rq.call.slow.resp");
    automatic shuttle_subscription slow_sub = shuttle_subscriber #(XRqReq)::sub_with_cleanup("sv.rq.call.slow.req", slow);
    automatic shuttle_requester #(XRqReq, XRqResp) slow_rq = new ("sv.rq.call.slow.req",
                                                                  "sv.rq.call.slow.resp");
    automatic SvHold               hold = new ();
    automatic shuttle_subscription hsub = shuttle_subscriber #(XMsg)::sub("sv.rq.call.rev.hold", hold);
    automatic shuttle_publisher #(XMsg) hpub = new ("sv.rq.call.rev.hold");
    automatic XMsg                  hm   = new ();
    automatic XRqReq                req  = new ();
    automatic shuttle_request_handle #(XRqResp) call;
    automatic XRqResp               all[$];

    check(cl_sub != null && cl_rq.valid(), "svrq.crev_valid");
    check(slow_sub != null && slow_rq.valid(), "svrq.crev_slow_valid");
    check(hsub != null, "svrq.crev_hold_valid");
    req.op  = 11;
    hm.addr = 3;
    cl.gate = hpub.publish_serial(hm);
    check(cl.gate != null && cl.gate.done() == 0, "svrq.crev_gate_in_flight");

    // (1) responder parked at a C++ blocking point: revoke() releases it and the hook runs before that
    call = cl_rq.send_serial(req);
    check(call != null && !call.closed(), "svrq.crev_call");
    for (int i = 0; i < 1_000 && cl.entered == 0; i++) #(1ns);
    check(cl.entered == 1, "svrq.crev_entered");
    check(cl.hook_count == 0, "svrq.crev_no_hook_before");
    check(call.revoke() != 0, "svrq.crev_accepted");
    check(call.closed() == 1, "svrq.crev_call_closed");
    check(cl.hook_count == 1, "svrq.crev_hook_ran");
    check(cl.hook_op == 11, "svrq.crev_hook_request");
    check(cl.hook_seq != 0, "svrq.crev_hook_meta");
    call.publication().wait_done();
    check(call.publication().revoked() == 1, "svrq.crev_counted");
    check(call.publication().first_error() == "", "svrq.crev_no_failure");
    call.wait_for(1, all, weave_us(1));
    check(all.size() == 0, "svrq.crev_no_reply");
    check(call.revoke() == 0, "svrq.crev_idempotent");
    check(cl.hook_count == 1, "svrq.crev_hook_once");
    cl.gate.wait_done();  // the held frame still completes normally
    check(cl.gate.revoked() == 0, "svrq.crev_gate_not_revoked");

    // (2) responder in out-of-weave blocking (an SV delay): nothing can interrupt it, the hook still runs and the
    //     answer it computes afterwards is withheld
    call = slow_rq.send_serial(req);
    check(call != null, "svrq.crev_slow_call");
    for (int i = 0; i < 1_000 && slow.entered == 0; i++) #(1ns);
    check(slow.entered == 1, "svrq.crev_slow_entered");
    check(call.revoke() != 0, "svrq.crev_slow_accepted");
    check(slow.hook_count == 1, "svrq.crev_slow_hook_ran");
    call.publication().wait_done();
    check(call.publication().revoked() == 1, "svrq.crev_slow_counted");
    check(call.publication().first_error() == "", "svrq.crev_slow_no_failure");
    call.wait_for(1, all, weave_us(1));
    check(all.size() == 0, "svrq.crev_slow_no_reply");
  endtask

  // ── Cross-language request/response: the responder service the C++ requester case (case5 in
  //    tests/shuttle_tests_xlang.cpp) calls ─────────
  // Subscribe, rendezvous with the C++ case through xlang_barrier, then announce readiness: the
  // C++ side created its ready mailbox before the barrier, so the ready frame cannot miss it. The
  // task runs in the forked cross-language group (see shuttle_tests.sv), so its position in the
  // SV case list carries no timing meaning.
  task automatic case_rq_xlang();
    automatic SvRqPlusOne                    hdl = new ("rq.xlang.resp");
    automatic shuttle_subscription           svc = shuttle_subscriber #(XRqReq)::sub("rq.xlang.req", hdl);
    automatic shuttle_publisher #(XMsg) ready = new("rq.xlang.ready");
    automatic XMsg                note  = new();
    automatic shuttle_publication hready;
    note.addr = 32'h1;
    note.data = 32'h0;
    check(svc != null, "rq_xlang.responder_registered");
    xlang_barrier("case5");
    hready = ready.publish_serial(note);
    hready.wait_done();
    g_xlang_done++;
  endtask

  // ── SV-side request/response with both ends in SV: the requester allocates its corr_id through
  //    shuttle_c_take_corr_id_ (the counter C++ shares), an nb responder answers inside the publish
  //    handle, and the reply is routed back by that id ────────────────────────────────
  task automatic case_sv_requester();
    automatic SvRqDouble                           hdl = new ("sv.rq.resp");
    automatic shuttle_subscription                 svc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.req", hdl);
    automatic shuttle_requester #(XRqReq, XRqResp) rq   = new ("sv.rq.req", "sv.rq.resp");
    automatic XRqReq                               req  = new();
    automatic XRqResp                              resp;
    automatic XRqResp                              all[$];
    automatic shuttle_request_handle #(XRqResp)              call;
    automatic shuttle_requester #(XRqReq, XRqResp) same;
    automatic shuttle_requester #(XRqReq, XRqResp) nameless;
    automatic SvRqDelay                            slow = new ("sv.rq.block.resp");
    automatic shuttle_subscription                 slow_sub;
    automatic shuttle_requester #(XRqReq, XRqResp) brq = new ("sv.rq.block.req",
                                                              "sv.rq.block.resp");
    automatic bit                                  ok;
    automatic longint                              t0;

    check(rq.valid(), "svrq.valid");
    check(svc != null, "svrq.responder_registered");
    check(rq.req_topic() == "sv.rq.req" && rq.resp_topic() == "sv.rq.resp", "svrq.topics");
    req.op = 21;

    // send_now + an nb responder: the round trip happens on this stack, no simulation time spent
    t0   = weave_now();
    call = rq.send_now(req);
    check(call != null, "svrq.send_now_call");
    if (call != null) begin
      check(call.corr_id() != 0, "svrq.corr_id_allocated");
      check(call.queued() == 1, "svrq.inline_reply");
      check(weave_now() == t0, "svrq.no_sim_time");
      check(call.publication().subscriber_count() == 1 && call.publication().done() != 0,
            "svrq.request_done");
      call.recv(ok, resp, weave_us(1));
      check(ok == 1, "svrq.recv_ok");
      if (resp != null) check(resp.data == 42, "svrq.reply_value");
      check(call.queued() == 0, "svrq.reply_taken");
    end

    // serial flavor: the request travels the background chain, so the reply arrives later and the
    // requester parks at a blocking point on the handle's own event
    call = rq.send_serial(req);
    check(call != null, "svrq.send_serial_call");
    if (call != null) begin
      check(call.queued() == 0, "svrq.serial_not_inline");
      call.wait_for(1, all, weave_us(1));
      check(all.size() == 1, "svrq.serial_reply_count");
      if (all.size() == 1) check(all[0].data == 42, "svrq.serial_reply_value");
    end

    // blocking entry: the responder waits 1ns before answering, so the reply is produced on the
    // background chain, not on this stack, and the handle parks at a blocking point on its own event
    slow_sub = shuttle_subscriber #(XRqReq)::sub("sv.rq.block.req", slow);
    check(slow_sub != null && brq.valid(), "svrq.block_valid");
    t0   = weave_now();
    call = brq.send_serial(req);
    check(call != null, "svrq.block_call");
    if (call != null) begin
      check(call.queued() == 0, "svrq.block_not_inline");
      call.wait_for(1, all, weave_us(1));
      check(all.size() == 1, "svrq.block_reply_count");
      if (all.size() == 1) check(all[0].data == 21 + 1000, "svrq.block_reply_value");
      check(weave_now() == t0 + weave_ns(1), "svrq.block_suspended");  // the responder slept 1ns
    end

    // a closed handle stops accepting replies: the answer that still arrives is counted as stale,
    // and a pending recv returns ok == 0 instead of waiting for its deadline
    call = rq.send_serial(req);
    check(call != null, "svrq.close_call");
    if (call != null) begin
      call.close();
      call.publication().wait_done();  // every target has been served by now
      check(call.closed() != 0, "svrq.closed");
      check(rq.stale_responses() == 1, "svrq.stale_counted");
      check(call.queued() == 0, "svrq.closed_queue_dropped");
      call.recv(ok, resp, weave_us(1));
      check(ok == 0, "svrq.closed_recv_not_ok");
    end

    // the next send prunes the closed slot: the table stays bounded by the calls still in flight
    call = rq.send_now(req);
    check(call != null && rq.inflight() == 3, "svrq.pruned_table");

    // both failure modes are reported through valid()/last_error(), never by $error (which would
    // fail the run) and never silently
    same     = new ("sv.rq.same", "sv.rq.same");
    nameless = new ("", "sv.rq.nameless.resp");
    check(!same.valid() && same.last_error() != "", "svrq.same_topic_invalid");
    check(!nameless.valid() && nameless.last_error() != "", "svrq.empty_topic_invalid");
  endtask

  // ── Cross-language request/response, SV requester side: the C++ responder is case10 of
  //    tests/shuttle_tests_xlang.cpp (serve() with an nb handler plus a ready frame) ─────────────
  task automatic case_rq_sv_requester();
    automatic shuttle_mailbox #(XMsg)               ready = new ("xlang.rqsv.ready");
    automatic shuttle_requester #(XRqReq, XRqResp) rq = new ("xlang.rqsv.req", "xlang.rqsv.resp");
    automatic XRqReq                  req = new();
    automatic XRqResp                 all[$];
    automatic shuttle_request_handle #(XRqResp) call;

    check(rq.valid(), "rqsv.valid");

    // Rendezvous with C++ case10: its serve() responder is registered and this mailbox exists
    // before both sides pass, so once both sides pass, the request below always has its target.
    xlang_barrier("case10");

    // The C++ responder announces itself with a ready frame after the barrier; the wait stays
    // bounded so a broken handshake fails loudly instead of hanging.
    for (int i = 0; i < 100_000 && ready.size() == 0; i++) #(10us);  // up to 1s
    check(ready.size() == 1, "rqsv.ready_seen");

    req.op = 21;
    call   = rq.send_serial(req);
    check(call != null, "rqsv.send_call");
    if (call != null) begin
      call.wait_for(1, all, 10_000_000);  // 10ms
      check(all.size() == 1, "rqsv.reply_count");
      if (all.size() == 1) check(all[0].data == 42, "rqsv.reply_value");
      check(rq.stale_responses() == 0, "rqsv.no_stale");
    end
    g_xlang_done++;
  endtask

  // ── send_ordered: the SV twin of RequestHandle via publish_ordered ──────────
  task automatic case_sv_send_ordered();
    automatic SvRqDouble                           hdl = new ("sv.rq.conc.resp");
    automatic shuttle_subscription                 svc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.conc.req", hdl);
    automatic shuttle_requester #(XRqReq, XRqResp) rq  = new ("sv.rq.conc.req", "sv.rq.conc.resp");
    automatic XRqReq                               req = new();
    automatic XRqResp                              all[$];
    automatic shuttle_request_handle #(XRqResp)              call;

    check(rq.valid() && svc != null, "svrq.conc_valid");
    req.op = 21;
    call   = rq.send_ordered(req);
    check(call != null, "svrq.conc_call");
    if (call != null) begin
      call.wait_for(1, all, weave_us(1));
      check(all.size() == 1, "svrq.conc_reply_count");
      if (all.size() == 1) check(all[0].data == 42, "svrq.conc_reply_value");
    end
  endtask

  // ── send_unordered: one independent task per responder, no chain ──
  task automatic case_sv_send_unordered();
    automatic SvRqDouble                           hdl = new ("sv.rq.unord.resp");
    automatic shuttle_subscription                 svc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.unord.req", hdl);
    automatic shuttle_requester #(XRqReq, XRqResp) rq  = new ("sv.rq.unord.req", "sv.rq.unord.resp");
    automatic XRqReq                               req = new();
    automatic XRqResp                              all[$];
    automatic shuttle_request_handle #(XRqResp)              call;

    check(rq.valid() && svc != null, "svrq.unord_valid");
    req.op = 21;
    call   = rq.send_unordered(req);
    check(call != null, "svrq.unord_call");
    if (call != null) begin
      call.wait_for(1, all, weave_us(1));
      check(all.size() == 1, "svrq.unord_reply_count");
      if (all.size() == 1) check(all[0].data == 42, "svrq.unord_reply_value");
    end
  endtask

  // ── wait_for(n): collect up to n replies, the whole wait bounded by one deadline ───
  task automatic case_sv_wait_for();
    automatic SvRqDouble                           hdl = new ("sv.rq.wf.resp");
    automatic shuttle_subscription                 svc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.wf.req", hdl);
    automatic shuttle_requester #(XRqReq, XRqResp) rq  = new ("sv.rq.wf.req", "sv.rq.wf.resp");
    automatic XRqReq                               req = new();
    automatic XRqResp                              out1[$];
    automatic XRqResp                              out2[$];
    automatic shuttle_request_handle #(XRqResp)              call;

    req.op = 21;
    call   = rq.send_serial(req);
    check(call != null, "svrq.wf_call");
    if (call != null) begin
      // one reply is all the single responder produces: wait_for(1) returns it
      call.wait_for(1, out1, weave_us(1));
      check(out1.size() == 1, "svrq.wf_first");
      if (out1.size() == 1) check(out1[0].data == 42, "svrq.wf_first_value");
      // asking for a second reply times out (the deadline bounds the whole wait) without hanging
      call.wait_for(1, out2, weave_us(1));
      check(out2.size() == 0, "svrq.wf_second_timeout");
    end
  endtask

  // ── try_recv(): nonblocking take of the oldest queued reply; empty and closed handles have none ──
  task automatic case_sv_try_recv();
    automatic SvRqDouble                           hdl = new ("sv.rq.try.resp");
    automatic shuttle_subscription                 svc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.try.req", hdl);
    automatic shuttle_requester #(XRqReq, XRqResp) rq  = new ("sv.rq.try.req", "sv.rq.try.resp");
    automatic XRqReq                               req = new ();
    automatic XRqResp                              reply;
    automatic shuttle_request_handle #(XRqResp)              call;

    check(rq.valid() && svc != null, "svrq.try_valid");
    req.op = 21;
    call   = rq.send_now(req);
    check(call != null && call.queued() == 1, "svrq.try_inline_reply");
    if (call != null) begin
      check(call.try_recv(reply) == 1, "svrq.try_taken");
      if (reply != null) check(reply.data == 42, "svrq.try_value");
      check(call.try_recv(reply) == 0, "svrq.try_empty");
    end

    call = rq.send_now(req);
    check(call != null && call.queued() == 1, "svrq.try_second_queued");
    if (call != null) begin
      call.close();
      check(call.try_recv(reply) == 0, "svrq.try_closed_empty");
    end
  endtask

  // ── untimed wait_for(n): waits until n replies arrive or close returns what was collected ──
  task automatic case_sv_wait_for_untimed();
    automatic SvRqDelay                            delay = new ("sv.rq.wfu.resp");
    automatic shuttle_subscription                 dsvc = shuttle_subscriber #(XRqReq)::sub("sv.rq.wfu.req", delay);
    automatic shuttle_requester #(XRqReq, XRqResp) rq = new ("sv.rq.wfu.req", "sv.rq.wfu.resp");
    automatic SvRqDouble                           nb = new ("sv.rq.wfu.nb.resp");
    automatic shuttle_subscription                 nsvc = shuttle_subscriber #(XRqReq)::sub_nb("sv.rq.wfu.nb.req", nb);
    automatic shuttle_requester #(XRqReq, XRqResp) nrq = new ("sv.rq.wfu.nb.req",
                                                            "sv.rq.wfu.nb.resp");
    automatic XRqReq                               req = new ();
    automatic XRqResp                              all[$];
    automatic XRqResp                              partial[$];
    automatic shuttle_request_handle #(XRqResp)              call;
    automatic shuttle_request_handle #(XRqResp)              pending;
    automatic bit                                  waiter_done = 0;

    check(rq.valid() && dsvc != null, "svrq.wfu_valid");
    check(nrq.valid() && nsvc != null, "svrq.wfu_nb_valid");
    req.op = 21;
    call   = rq.send_serial(req);
    check(call != null, "svrq.wfu_call");
    if (call != null) begin
      call.wait_for(1, all);
      check(all.size() == 1, "svrq.wfu_reply_count");
      if (all.size() == 1) check(all[0].data == 21 + 1000, "svrq.wfu_reply_value");
    end

    pending = nrq.send_now(req);
    check(pending != null && pending.queued() == 1, "svrq.wfu_nb_queued");
    if (pending != null) begin
      fork
        begin
          pending.wait_for(2, partial);
          waiter_done = 1;
        end
      join_none
      #(1ns);
      check(waiter_done == 0, "svrq.wfu_blocked_for_second");
      pending.close();
      for (int i = 0; i < 100 && !waiter_done; i++) #(1ns);
      check(waiter_done == 1, "svrq.wfu_close_woke");
      check(partial.size() == 1, "svrq.wfu_partial_collected");
      if (partial.size() == 1) check(partial[0].data == 42, "svrq.wfu_partial_value");
    end
  endtask

  // ── Native request/response with explicit codecs: both codec parameters are independent of
  //    the payload types on the requester and responder sides ───────────────────────────────
  class SvNativeIntResp implements shuttle_sink_nb;
    local shuttle_publisher #(int, shuttle_codec_i32) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      int req = shuttle_packer #(int, shuttle_codec_i32)::unpack(payload);
      int resp = req * 2;
      void'(pub_.reply(resp, meta));
    endfunction
  endclass

  task automatic case_sv_requester_native();
    automatic SvNativeIntResp resp = new ("sv.rq.native.resp");
    automatic shuttle_subscription svc = shuttle_subscriber #(int)::sub_nb("sv.rq.native.req", resp);
    automatic shuttle_requester #(int, int, shuttle_codec_i32, shuttle_codec_i32) rq = new (
        "sv.rq.native.req", "sv.rq.native.resp");
    automatic shuttle_request_handle #(int) call;
    automatic int reply;
    automatic bit ok;

    check(rq.valid() && svc != null, "svrq.native_valid");
    call = rq.send_now(21);
    check(call != null, "svrq.native_call");
    if (call != null) begin
      check(call.queued() == 1, "svrq.native_inline_reply");
      call.recv(ok, reply, weave_us(1));
      check(ok == 1 && reply == 42, "svrq.native_reply_value");
    end
  endtask
endmodule

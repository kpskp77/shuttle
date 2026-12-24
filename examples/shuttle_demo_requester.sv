// ============================================================================
// shuttle_demo_requester.sv — request/response with a correlation id
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_demo_msgs.sv → this file.
// Counterpart of the C++ shuttle::Requester in shuttle_demo_requester.cpp. The id comes from
// shuttle_c_take_corr_id_() — the same counter C++ draws from — and every reply is routed back by
// it, so two in-flight calls cannot mix up their answers. Replies go out with `skip`, so a
// blocking observer on the response topic never sees them; watch replies with a nonblocking
// entry and tell them apart from hand-published frames by meta.corr_id (nonzero means a reply).
// ============================================================================

module shuttle_demo_requester;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_us / weave_now: durations and stamps in femtoseconds
  import shuttle_demo_msgs::*;

  // ── Responder: a plain sink owns the response publisher and answers inside the callback with
  //    pub.reply, which echoes meta.corr_id — the answer never mentions the id. A nonblocking
  //    sink answers on the requester's stack, so send_now already has the reply queued.
  class UartEcho implements shuttle_sink_nb;
    local shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      UartTx req;
      UartTx resp;
      req       = shuttle_packer #(UartTx)::unpack(payload);
      resp      = new();
      resp.addr = req.addr;
      resp.data = req.data + 1;
      void'(pub_.reply(resp, meta));
    endfunction
  endclass

  // ── Blocking sink: the entry is a task, so the answer may take simulation time. It cannot answer
  //    on the requester's stack (send_serial/send_ordered/send_unordered), and the requester waits.
  class UartSlowEcho implements shuttle_sink;
    local shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      UartTx req;
      UartTx resp;
      req = shuttle_packer #(UartTx)::unpack(payload);
      #(5ns);  // stand-in for a responder that must wait (a device model, a bus handshake)
      resp      = new();
      resp.addr = req.addr;
      resp.data = req.data + 2;
      void'(pub_.reply(resp, meta));
    endtask
  endclass

  // ── Stuck sink: blocks far longer than any wait here — the target of Call::revoke() ──
  class UartStuck implements shuttle_sink;
    local shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pub_;
    int entered = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      UartTx resp;
      entered++;
      #(10ms);  // never reached: the call is revoked first
      resp = new();
      void'(pub_.reply(resp, meta));  // reply() withholds the answer because the request is revoked
    endtask
  endclass

  // ── Cleanup sink: like the blocking echo, plus a cleanup hook the broker runs synchronously
  //    inside the revoking process, before the handler is cancelled ──
  class UartClean implements shuttle_cleanup_sink;
    local shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pub_;
    int entered = 0;
    int cleaned = 0;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      UartTx resp;
      entered++;
      #(10ms);  // way past the revoke below
      resp = new();
      void'(pub_.reply(resp, meta));
    endtask
    virtual function void cleanup(input byte payload[], input shuttle_meta meta);
      cleaned++;
    endfunction
  endclass

  task automatic run();
    automatic UartEcho                             hdl = new ("uart0.rpc.resp");
    automatic shuttle_subscription                 svc = shuttle_subscribe_nb("uart0.rpc.req", hdl,
                                                                              UartTx::type_tag);
    automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) rq   = new ("uart0.rpc.req", "uart0.rpc.resp");
    automatic UartTx                              each[$];
    automatic shuttle_call #(UartTx)              call;
    automatic UartTx                              answer;
    automatic bit                                 got_ok;
    automatic UartTx                              tx = new();

    if (!rq.valid()) $error("requester: %0s", rq.last_error());
    if (svc == null) $error("responder: subscription failed");
    tx.addr = 32'h40;
    tx.data = 32'h1000;

    // send_now + a nonblocking responder: the whole round trip runs on this stack, so the answer is
    // already queued when send_now returns
    call = rq.send_now(tx);
    if (call == null || call.queued() != 1)
      $error("requester: the nonblocking responder must answer inside send_now");
    call.recv(got_ok, answer, weave_us(1));
    if (got_ok != 1 || answer == null || answer.data != 32'h1001)
      $error("requester: wrong answer");

    // serial flavor: the request travels the background chain, so the call waits on its own event;
    // wait_all expects one answer per target of the request frame
    call = rq.send_serial(tx);
    call.wait_all(each, weave_us(1));  // 1us
    if (each.size() != 1 || each[0].data != 32'h1001) $error("requester: serial answer");
    $display("[rpc] corr_id=%0d answer=0x%08h", call.corr_id(), each[0].data);

    // blocking flavor: the responder suspends, so the answer arrives on the background chain and
    // the call waits for it instead of finding it queued
    begin
      automatic UartSlowEcho                        slow_h = new ("uart0.rpc.slow.resp");
      automatic shuttle_subscription                slow = shuttle_subscribe("uart0.rpc.slow.req",
                                                                                 slow_h,
                                                                                 UartTx::type_tag);
      automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) srq = new ("uart0.rpc.slow.req",
                                                              "uart0.rpc.slow.resp");
      if (slow == null) $error("responder: slow subscription failed");
      if (!srq.valid()) $error("requester: %0s", srq.last_error());
      call = srq.send_serial(tx);
      if (call == null) $error("requester: the slow request was not published");
      call.wait_all(each, weave_us(1));  // 1us
      if (each.size() != 1 || each[0].data != 32'h1002) $error("requester: slow answer");
      $display("[rpc] blocking answer=0x%08h after the responder's wait", each[0].data);
      slow.unsubscribe();
    end

    // ── send_ordered: one request fans out to every responder on the topic ──
    // Two responders register on the same request pattern; the ordered flavor gives each its
    // own delivery unit, so the single request reaches both and wait_all collects two replies.
    begin
      automatic UartEcho             hdl2 = new ("uart0.rpc.conc.resp");
      automatic UartEcho             hdl3 = new ("uart0.rpc.conc.resp");
      automatic shuttle_subscription svc2 = shuttle_subscribe_nb("uart0.rpc.conc.req", hdl2,
                                                                 UartTx::type_tag);
      automatic shuttle_subscription svc3 = shuttle_subscribe_nb("uart0.rpc.conc.req", hdl3,
                                                                 UartTx::type_tag);
      automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) crq = new ("uart0.rpc.conc.req",
                                                              "uart0.rpc.conc.resp");
      call = crq.send_ordered(tx);
      call.wait_all(each, weave_us(1));
      if (each.size() != 2) $error("requester: send_ordered must reach both responders");
      $display("[rpc] send_ordered: %0d replies", each.size());
      svc2.unsubscribe();
      svc3.unsubscribe();
    end

    // ── send_unordered: one independent task per responder, no chain ──
    begin
      automatic UartEcho             hdl2 = new ("uart0.rpc.unord.resp");
      automatic UartEcho             hdl3 = new ("uart0.rpc.unord.resp");
      automatic shuttle_subscription svc2 = shuttle_subscribe_nb("uart0.rpc.unord.req", hdl2,
                                                                 UartTx::type_tag);
      automatic shuttle_subscription svc3 = shuttle_subscribe_nb("uart0.rpc.unord.req", hdl3,
                                                                 UartTx::type_tag);
      automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) urq = new ("uart0.rpc.unord.req",
                                                              "uart0.rpc.unord.resp");
      call = urq.send_unordered(tx);
      call.wait_all(each, weave_us(1));
      if (each.size() != 2) $error("requester: send_unordered must reach both responders");
      $display("[rpc] send_unordered: %0d replies", each.size());
      svc2.unsubscribe();
      svc3.unsubscribe();
    end

    // ── wait_for(n): collect a prefix of replies, then observe a timeout ──
    begin
      automatic UartTx some[$];
      call = rq.send_serial(tx);
      call.wait_for(1, some, weave_us(1));
      if (some.size() != 1 || some[0].data != 32'h1001)
        $error("requester: wait_for must return the first reply");
      call.wait_for(1, some, weave_us(1));  // already drained → times out
      if (some.size() != 0) $error("requester: wait_for must time out once drained");
      $display("[rpc] wait_for returned 1 reply, then timed out");
    end

    // ── Call::revoke() / cancel(): stop an in-flight request ──
    // The stuck responder blocks for 10ms; revoke() settles the target revoked and cancels the
    // call in one verb. A plain SV #delay cannot be interrupted, but the target is already revoked
    // and shuttle_publisher::reply withholds the answer it computes afterwards.
    begin
      automatic UartStuck            stk = new ("uart0.rpc.stuck.resp");
      automatic shuttle_subscription stk_svc = shuttle_subscribe("uart0.rpc.stuck.req", stk,
                                                                 UartTx::type_tag);
      automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) stk_rq = new ("uart0.rpc.stuck.req",
                                                                 "uart0.rpc.stuck.resp");
      call = stk_rq.send_serial(tx);
      for (int i = 0; i < 1_000 && stk.entered == 0; i++) #(1ns);
      if (stk.entered != 1) $error("requester: the stuck responder did not enter");
      if (call.revoke() != 1) $error("requester: revoke() must accept an in-flight call");
      if (call.cancelled() != 1) $error("requester: revoke() must also cancel the call");
      call.publication().wait_done();
      if (call.publication().revoked() != 1) $error("requester: the target must settle revoked");
      call.wait_all(each, weave_us(1));
      if (each.size() != 0) $error("requester: a revoked call must not receive replies");
      $display("[rpc] Call::revoke() cancelled the call and revoked the frame");
      stk_svc.unsubscribe();
    end

    // ── shuttle_subscribe_with_cleanup: release resources when the request is revoked ──
    // The cleanup hook runs synchronously in the revoking process, before the handler's
    // cancellation; the cleanup sink decodes the request payload again.
    begin
      automatic UartClean            cln = new ("uart0.rpc.clean.resp");
      automatic shuttle_subscription cln_svc = shuttle_subscribe_with_cleanup(
          "uart0.rpc.clean.req", cln, UartTx::type_tag);
      automatic shuttle_requester #(UartTx, UartTx, UartTx, UartTx, UartTx::type_tag, UartTx::type_tag) cln_rq = new ("uart0.rpc.clean.req",
                                                                 "uart0.rpc.clean.resp");
      call = cln_rq.send_serial(tx);
      for (int i = 0; i < 1_000 && cln.entered == 0; i++) #(1ns);
      if (cln.entered != 1) $error("requester: the cleanup responder did not enter");
      if (call.revoke() != 1) $error("requester: the cleanup responder must be revocable");
      if (cln.cleaned != 1) $error("requester: with_cleanup must run the hook");
      call.publication().wait_done();
      if (call.publication().revoked() != 1)
        $error("requester: the cleaned target must settle revoked");
      $display("[rpc] cleanup hook: ran once, handler was cancelled");
      cln_svc.unsubscribe();
    end

    svc.unsubscribe();
  endtask

endmodule

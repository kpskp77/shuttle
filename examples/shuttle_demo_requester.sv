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

  // ── Responder: answers in a nonblocking entry; shuttle_serve owns the response publisher and
  //    echoes meta.corr_id through pub.reply — the answer never mentions the id ──
  class UartEcho implements shuttle_responder_nb #(UartTx, UartTx);
    virtual function UartTx respond_nb(input UartTx req, input shuttle_meta meta);
      UartTx resp = new();
      resp.addr = req.addr;
      resp.data = req.data + 1;
      return resp;
    endfunction
  endclass

  // ── Blocking responder: the entry is a task, so the answer may take simulation time. The
  //    service still owns everything else, and the reply's payload is still the handler's value —
  //    it just cannot be produced on the requester's stack (::blocking + send_serial/send_ordered/send_unordered)
  class UartSlowEcho implements shuttle_responder #(UartTx, UartTx);
    virtual task respond(input UartTx req, input shuttle_meta meta, output UartTx resp);
      #(5ns);  // stand-in for a responder that must wait (a device model, a bus handshake)
      resp      = new();
      resp.addr = req.addr;
      resp.data = req.data + 2;
    endtask
  endclass

  // ── Stuck responder: blocks far longer than any wait here — the target of Call::revoke() ──
  class UartStuck implements shuttle_responder #(UartTx, UartTx);
    int entered = 0;
    virtual task respond(input UartTx req, input shuttle_meta meta, output UartTx resp);
      entered++;
      #(10ms);  // never reached: the call is revoked first
      resp = new();
    endtask
  endclass

  // ── Cleanup responder: like the blocking echo, plus a cleanup hook the broker runs
  //    synchronously inside the revoking process, before the handler is cancelled ──
  class UartClean implements shuttle_cleanup_responder #(UartTx, UartTx);
    int entered = 0;
    int cleaned = 0;
    virtual task respond(input UartTx req, input shuttle_meta meta, output UartTx resp);
      entered++;
      #(10ms);  // way past the revoke below
      resp = new();
    endtask
    virtual function void cleanup(input UartTx req, input shuttle_meta meta);
      cleaned++;
    endfunction
  endclass

  task automatic run();
    automatic UartEcho                            hdl = new();
    automatic shuttle_serve #(UartTx, UartTx)     svc = shuttle_serve #(UartTx, UartTx)::nonblocking(
        "uart0.rpc.req", "uart0.rpc.resp", hdl);
    automatic shuttle_requester #(UartTx, UartTx) rq   = new ("uart0.rpc.req", "uart0.rpc.resp");
    automatic UartTx                              each[$];
    automatic shuttle_call #(UartTx)              call;
    automatic UartTx                              answer;
    automatic bit                                 got_ok;
    automatic UartTx                              tx = new();

    if (!rq.valid()) $error("requester: %0s", rq.last_error());
    if (!svc.valid()) $error("responder: %0s", svc.last_error());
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
      automatic UartSlowEcho                        slow_h = new();
      automatic shuttle_serve #(UartTx, UartTx)     slow = shuttle_serve #(UartTx, UartTx)::blocking(
          "uart0.rpc.slow.req", "uart0.rpc.slow.resp", slow_h);
      automatic shuttle_requester #(UartTx, UartTx) srq = new ("uart0.rpc.slow.req",
                                                              "uart0.rpc.slow.resp");
      if (!slow.valid()) $error("responder: %0s", slow.last_error());
      if (!srq.valid()) $error("requester: %0s", srq.last_error());
      call = srq.send_serial(tx);
      if (call == null) $error("requester: the slow request was not published");
      call.wait_all(each, weave_us(1));  // 1us
      if (each.size() != 1 || each[0].data != 32'h1002) $error("requester: slow answer");
      $display("[rpc] blocking answer=0x%08h after the responder's wait", each[0].data);
      slow.subscription().unsubscribe();
    end

    // ── send_ordered: one request fans out to every responder on the topic ──
    // Two responders register on the same request pattern; the ordered flavor gives each its
    // own delivery unit, so the single request reaches both and wait_all collects two replies.
    begin
      automatic UartEcho                        hdl2 = new();
      automatic UartEcho                        hdl3 = new();
      automatic shuttle_serve #(UartTx, UartTx) svc2 = shuttle_serve #(UartTx, UartTx)::nonblocking(
          "uart0.rpc.conc.req", "uart0.rpc.conc.resp", hdl2);
      automatic shuttle_serve #(UartTx, UartTx) svc3 = shuttle_serve #(UartTx, UartTx)::nonblocking(
          "uart0.rpc.conc.req", "uart0.rpc.conc.resp", hdl3);
      automatic shuttle_requester #(UartTx, UartTx) crq = new ("uart0.rpc.conc.req",
                                                              "uart0.rpc.conc.resp");
      call = crq.send_ordered(tx);
      call.wait_all(each, weave_us(1));
      if (each.size() != 2) $error("requester: send_ordered must reach both responders");
      $display("[rpc] send_ordered: %0d replies", each.size());
      svc2.subscription().unsubscribe();
      svc3.subscription().unsubscribe();
    end

    // ── send_unordered: one independent task per responder, no chain ──
    begin
      automatic UartEcho                        hdl2 = new();
      automatic UartEcho                        hdl3 = new();
      automatic shuttle_serve #(UartTx, UartTx) svc2 = shuttle_serve #(UartTx, UartTx)::nonblocking(
          "uart0.rpc.unord.req", "uart0.rpc.unord.resp", hdl2);
      automatic shuttle_serve #(UartTx, UartTx) svc3 = shuttle_serve #(UartTx, UartTx)::nonblocking(
          "uart0.rpc.unord.req", "uart0.rpc.unord.resp", hdl3);
      automatic shuttle_requester #(UartTx, UartTx) urq = new ("uart0.rpc.unord.req",
                                                              "uart0.rpc.unord.resp");
      call = urq.send_unordered(tx);
      call.wait_all(each, weave_us(1));
      if (each.size() != 2) $error("requester: send_unordered must reach both responders");
      $display("[rpc] send_unordered: %0d replies", each.size());
      svc2.subscription().unsubscribe();
      svc3.subscription().unsubscribe();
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
    // and the answer it computes afterwards is withheld.
    begin
      automatic UartStuck                        stk = new();
      automatic shuttle_serve #(UartTx, UartTx)  stk_svc =
          shuttle_serve #(UartTx, UartTx)::blocking("uart0.rpc.stuck.req",
                                                     "uart0.rpc.stuck.resp", stk);
      automatic shuttle_requester #(UartTx, UartTx) stk_rq = new ("uart0.rpc.stuck.req",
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
      stk_svc.subscription().unsubscribe();
    end

    // ── shuttle_serve::with_cleanup: release resources when the request is revoked ──
    // The cleanup hook runs synchronously in the revoking process, before the handler's
    // cancellation — the request/response twin of shuttle_subscribe_with_cleanup.
    begin
      automatic UartClean                        cln = new();
      automatic shuttle_serve #(UartTx, UartTx)  cln_svc =
          shuttle_serve #(UartTx, UartTx)::with_cleanup("uart0.rpc.clean.req",
                                                         "uart0.rpc.clean.resp", cln);
      automatic shuttle_requester #(UartTx, UartTx) cln_rq = new ("uart0.rpc.clean.req",
                                                                 "uart0.rpc.clean.resp");
      call = cln_rq.send_serial(tx);
      for (int i = 0; i < 1_000 && cln.entered == 0; i++) #(1ns);
      if (cln.entered != 1) $error("requester: the cleanup responder did not enter");
      if (call.revoke() != 1) $error("requester: the cleanup responder must be revocable");
      if (cln.cleaned != 1) $error("requester: with_cleanup must run the hook");
      call.publication().wait_done();
      if (call.publication().revoked() != 1)
        $error("requester: the cleaned target must settle revoked");
      $display("[rpc] serve::with_cleanup: hook ran once, handler was cancelled");
      cln_svc.subscription().unsubscribe();
    end

    svc.subscription().unsubscribe();
  endtask

endmodule

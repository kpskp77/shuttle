// ============================================================================
// shuttle_demo_revoke.sv — revoke a frame in flight, run a cleanup hook, sweep
//                           whole sets by pattern or globally
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_demo_msgs.sv → this file.
// Counterpart of the C++ revocation surface in shuttle_demo_revoke.cpp. The verbs are the same:
//   · shuttle_publication::revoke()      — one frame, from the handle publish_serial returned;
//   · shuttle_subscribe_with_cleanup()   — a blocking entry plus a cleanup hook the broker runs
//                                          synchronously inside the revoking process;
//   · shuttle_revoke_topic(pattern) / shuttle_revoke_all()
//                                        — batch forms over the in-flight set, returning how many
//                                          frames this call newly revoked (0 on a repeat).
// SV declares no terminal state: a revocation reaches a running callback as a cancelled wait
// (shuttle_c_wait_pub_ → SHUTTLE_WAIT_CANCELLED), and the broker settles the target revoked from its
// own state. The sink's cleanup() runs before any cancel and must not block.
// ============================================================================

module shuttle_demo_revoke;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import shuttle_demo_msgs::*;

  // ── Sink with a cleanup hook: invoke() holds the frame, cleanup() releases what it acquired ──
  // invoke() blocks on a plain SV delay (out-of-weave blocking, where cancellation cannot reach it): the callback returns as if
  // nothing happened, and the target is still counted revoked — nothing is declared from the sink.
  class CleanupWatch implements shuttle_cleanup_sink;
    int     blk_count  = 0;
    int     hook_count = 0;
    UartTx  last;
    UartTx  hook_last;
    longint hook_seq = -1;

    virtual task invoke(input byte payload[], input shuttle_meta meta);
      UartTx m = shuttle_packer #(UartTx)::unpack(payload);
      blk_count++;
      last = m;
      #(10ns);  // stand-in for a device handler that cannot be interrupted mid-operation
    endtask

    virtual function void cleanup(input byte payload[], input shuttle_meta meta);
      UartTx m = shuttle_packer #(UartTx)::unpack(payload);
      hook_count++;
      hook_last = m;
      hook_seq  = meta.topic_seq;
    endfunction
  endclass

  // ── Plain blocking sink: a target with no hook is equally revocable ──
  class Watch implements shuttle_sink;
    int blk_count = 0;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      blk_count++;
      #(10ns);
    endtask
  endclass

  task automatic run();
    automatic UartTx       m = new();

    // ── One frame: revoke() + cleanup hook ───────────────────────────────────────────────
    begin
      automatic CleanupWatch             rec = new();
      automatic shuttle_subscription     sub = shuttle_subscribe_with_cleanup("rev.demo.active",
                                                                               rec, "UartTx");
      automatic shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pub = new("rev.demo.active");
      automatic shuttle_publication      h;
      m.addr = 32'hABC; m.data = 32'hDEF;
      h = pub.publish_serial(m);
      for (int i = 0; i < 10_000 && rec.blk_count == 0; i++) #(1ns);  // let the callback enter
      if (rec.blk_count != 1) $error("revoke: callback did not enter");
      if (h.done() != 0)      $error("revoke: the frame must still be in flight");
      if (h.revoke() != 1)    $error("revoke: an in-flight frame must be revocable");
      if (rec.hook_count != 1 || rec.hook_last.addr != 32'hABC || rec.hook_seq <= 0)
        $error("revoke: cleanup must run synchronously with the frame's payload and metadata");
      h.wait_done();
      if (h.revoked() != 1 || h.revoke_requested() != 1) $error("revoke: target must settle revoked");
      if (h.finished() != 1 || h.subscriber_count() != 1) $error("revoke: finished == target count");
      if (h.first_error() != "") $error("revoke: revocation leaves no failure behind");
      if (h.revoke() != 0)       $error("revoke: a revoked frame cannot be revoked again");
      $display("[revoke] one frame: hook ran, target settled revoked, no failure");
      sub.unsubscribe();
    end

    // ── Batch forms: revoke_topic(pattern) then revoke_all() ────────────────────────────────
    begin
      automatic Watch             ra = new();
      automatic Watch             rb = new();
      automatic Watch             rc = new();
      automatic shuttle_subscription     sa = shuttle_subscribe("rev.demo.batch.a", ra, "UartTx");
      automatic shuttle_subscription     sb = shuttle_subscribe("rev.demo.batch.b", rb, "UartTx");
      automatic shuttle_subscription     sc = shuttle_subscribe("rev.demo.other",  rc, "UartTx");
      automatic shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pa = new("rev.demo.batch.a");
      automatic shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) pb = new("rev.demo.batch.b");
      automatic shuttle_publisher #(UartTx, UartTx, UartTx::type_tag) other = new("rev.demo.other");
      automatic shuttle_publication  ha, hb, hc;
      m.addr = 1; m.data = 1;
      ha = pa.publish_serial(m);
      hb = pb.publish_serial(m);
      hc = other.publish_serial(m);
      if (shuttle_revoke_topic("rev.demo.batch.*") != 2)
        $error("revoke: revoke_topic must revoke both matching frames");
      if (shuttle_revoke_topic("rev.demo.batch.*") != 0)
        $error("revoke: an already-revoked set revokes nothing new");
      if (shuttle_revoke_all() != 1)
        $error("revoke: revoke_all must revoke the one frame left");
      ha.wait_done();
      hb.wait_done();
      hc.wait_done();
      if (ha.revoked() != 1 || hb.revoked() != 1 || hc.revoked() != 1)
        $error("revoke: each revoked frame counts its target");
      if (ra.blk_count != 0 || rb.blk_count != 0)
        $error("revoke: callbacks swept by revoke_topic never ran");
      if (rc.blk_count != 0)
        $error("revoke: revoke_all swept the last frame before it ran");
      $display("[revoke] batch: revoke_topic swept 2, revoke_all swept the last 1");
      sa.unsubscribe();
      sb.unsubscribe();
      sc.unsubscribe();
    end
  endtask

endmodule

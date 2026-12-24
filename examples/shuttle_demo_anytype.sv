// ============================================================================
// shuttle_demo_anytype.sv — one subscription that matches every type
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_demo_msgs.sv → this file.
// Counterpart of examples/shuttle_demo_anytype.cpp. On the SV side the wildcard is a spelling, not
// an extra API: shuttle_subscribe_nb(pattern, sink, "*") registers with no type filter, so every
// frame under the pattern is a target whatever its tag. The tag is still delivered — meta.type_tag
// is the one place the type is known, so the sink dispatches on it (that is what makes "*" useful
// for a protocol-agnostic monitor).
// A registration carrying UartTx::type_tag on the same pattern is a target of UartTx frames only:
// the other type is not skipped and not counted as dropped, it is simply not in the target set.
// ============================================================================

module shuttle_demo_anytype;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import shuttle_demo_msgs::*;

  // ── Type-agnostic sink: decodes by meta.type_tag ──────────────────────────────────────────────
  class AnyWatch implements shuttle_sink_nb;
    int    count = 0;
    string tags[$];
    int    last_bytes = 0;
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      count++;
      tags.push_back(meta.type_tag);
      last_bytes = payload.size();
    endfunction
  endclass

  // ── Typed sink: registered with UartTx::type_tag, so UartBurst never reaches it ───────────────
  class TxWatch implements shuttle_sink_nb;
    int count = 0;
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      count++;
    endfunction
  endclass

  task automatic run();
    automatic AnyWatch     any   = new();
    automatic TxWatch      typed = new();
    automatic UartTx       tx    = new();
    automatic UartBurst    b     = new();
    automatic shuttle_publication h;

    // One pattern, no type filter: both publishers below are targets of this registration.
    automatic shuttle_subscription any_sub =
        shuttle_subscribe_nb("any.sv.*", any, "*");
    // The contrast: the same pattern with a concrete tag is a target of UartTx frames only.
    automatic shuttle_subscription typed_sub =
        shuttle_subscribe_nb("any.sv.*", typed, UartTx::type_tag);

    automatic shuttle_publisher #(UartTx, UartTx, UartTx::type_tag)    txp = new ("any.sv.tx");
    automatic shuttle_publisher #(UartBurst, UartBurst, UartBurst::type_tag) bp  = new ("any.sv.burst");

    // Two types on two topics: one topic binds one type, so "any type" spans the pattern.
    tx.addr = 32'h11;
    tx.data = 32'h5a;
    h = txp.publish_serial(tx);
    h.wait_done();

    b.count     = 2;
    b.first.addr = 32'h21;
    b.first.data = 32'h01;
    b.last.addr  = 32'h22;
    b.last.data  = 32'h02;
    h = bp.publish_serial(b);
    h.wait_done();

    $display("[anytype] sv wildcard saw %0d frame(s): %0s, %0s; typed UartTx saw %0d", any.count,
             any.tags[0], any.tags[1], typed.count);
    if (any.count != 2) $error("anytype: the type-agnostic subscriber must see both frames");
    if (any.tags[0] != "UartTx" || any.tags[1] != "UartBurst")
      $error("anytype: meta.type_tag must name the frame's own type");
    // UartTx = 8 bytes; UartBurst = count(1) + first(8) + last(8) = 17.
    if (any.last_bytes != 17) $error("anytype: the sink must receive the encoded payload unchanged");
    if (typed.count != 1) $error("anytype: a typed subscriber must not receive the other type");

    any_sub.unsubscribe();
    typed_sub.unsubscribe();
  endtask

endmodule

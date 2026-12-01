// ============================================================================
// shuttle_demo_trigger.sv — the deferred trigger: decide *when* a frame's
//                            background callback process starts
//
// Compile order: weave_pkg.sv → shuttle_pkg.sv → shuttle_demo_msgs.sv → this file.
// Counterpart of the C++ Trigger in shuttle_demo_trigger.cpp. All three publish flavors snapshot
// the subscriber set and the payload at the call; a shuttle_trigger only decides when the callback
// process of `serial`/`concurrent` starts:
//   · after_delay(fs)   — start after a simulation delay;
//   · after_pub(h)      — start once another publication reaches a terminal state
//                          (success, failure and revocation all count as done);
//   · after_edge(e)     — start when a weave edge (clock / reset / handshake) fires. Only the edge
//                          *name* crosses into C++, and an edge is not a latch: a fire() with no
//                          armed waiter is lost (exactly like `-> ev`).
// ============================================================================

module shuttle_demo_trigger;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge
  import shuttle_demo_msgs::*;

  class AlarmWatch implements shuttle_sink;
    int     count = 0;
    UartTx  last;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      UartTx m = UartTx::unpack(payload);
      count++;
      last = m;
    endtask
  endclass

  task automatic run();
    automatic shuttle_publisher #(UartTx) pub = new("soc.alarm.sv");
    automatic AlarmWatch                  rec = new();
    automatic shuttle_subscription         sub = shuttle_subscribe("soc.alarm.sv", rec, "UartTx");
    automatic UartTx                       m   = new();
    automatic shuttle_publication          h;

    // ── after_delay: nothing before the deadline ──────────────────────────────────────────────
    m.addr = 1; m.data = 10;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(100_000_000));  // 100ns = 1e8 fs
    if (rec.count != 0 || h.done() != 0)
      $error("trigger: after_delay must hold the frame before the deadline");
    h.wait_done();
    if (rec.count != 1 || rec.last.data != 10)
      $error("trigger: after_delay delivered the wrong frame");

    // ── after_pub: start only once the first publication has completed ────────────────────────
    begin
      automatic shuttle_publication first, second;
      m.addr = 2; m.data = 20;
      first  = pub.publish_serial(m, shuttle_trigger::after_delay(100_000_000));  // due at 100ns
      m.addr = 3; m.data = 30;
      second = pub.publish_serial(m, shuttle_trigger::after_pub(first));          // follows `first`
      if (rec.count != 1 || second.done() != 0)
        $error("trigger: after_pub must not start before its predecessor completes");
      #(50ns);  // halfway: `first` is still pending
      if (rec.count != 1)
        $error("trigger: after_pub fired before the first frame completed");
      first.wait_done();
      second.wait_done();
      if (rec.count != 3 || rec.last.data != 30)
        $error("trigger: after_pub must deliver only after the first frame finished");
      $display("[trigger] after_pub: second frame followed the first to completion");
    end

    // ── after_edge: snapshot at publish, callback starts on the edge fire ─────────────────────
    begin
      automatic weave_edge ev = new("soc.alarm.sv.edge");
      automatic shuttle_publication hh;
      m.addr = 4; m.data = 40;
      hh = pub.publish_serial(m, shuttle_trigger::after_edge(ev));  // snapshot locked in now
      #(10ns);
      if (rec.count != 3 || hh.done() != 0)
        $error("trigger: after_edge must hold the frame before the edge fires");
      ev.fire();
      hh.wait_done();
      if (rec.count != 4 || rec.last.data != 40)
        $error("trigger: after_edge delivered the wrong frame");
      $display("[trigger] after_edge: callback started when the edge fired");
    end

    sub.unsubscribe();
  endtask

endmodule

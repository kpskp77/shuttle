// ============================================================================
// shuttle_demo_waits.sv — snapshot waits and quiescence on the SV side
//
// Counterpart of examples/shuttle_demo_waits.cpp. shuttle_wait_topic /
// shuttle_wait_all wait the active snapshot at the call; shuttle_quiesce_topic /
// shuttle_quiesce_all loop over fresh snapshots until no matching frame remains.
// All four log a timeout at error level, so this demo uses generous deadlines
// and checks the observable publication state afterwards.
// ============================================================================

module shuttle_demo_waits;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import weave_pkg::*;
  import shuttle_demo_msgs::*;

  class SlowWaitSink implements shuttle_sink;
    int count = 0;
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      #(50ns);
      count++;
    endtask
  endclass

  task automatic run();
    automatic shuttle_publisher #(UartTx) pub = new("wait.sv");
    automatic SlowWaitSink               sink = new();
    automatic shuttle_subscription        sub = shuttle_subscriber #(UartTx)::sub("wait.sv", sink);
    automatic UartTx                      msg = new();
    automatic shuttle_publication         h;

    msg.addr = 1;
    msg.data = 10;

    // A snapshot wait returns only after the active frame's callback has finished.
    h = pub.publish_serial(msg);
    shuttle_wait_topic("wait.sv");
    if (h.done() == 0 || sink.count != 1)
      $error("waits: wait_topic did not wait for the active frame");

    // No matching frame: the wait returns immediately.
    shuttle_wait_topic("wait.sv.none");

    // Timed wait with a delayed trigger: the 1ms deadline covers the 10us delay
    // plus the 50ns callback.
    h = pub.publish_serial(msg, shuttle_trigger::after_delay(weave_us(10)));
    shuttle_wait_topic("wait.sv", weave_ms(1));
    if (h.done() == 0 || sink.count != 2)
      $error("waits: timed wait_topic did not observe the delayed frame");

    // Process-wide snapshot wait.
    h = pub.publish_serial(msg);
    shuttle_wait_all();
    if (h.done() == 0 || sink.count != 3)
      $error("waits: wait_all did not wait for the active frame");

    // Quiescence waits until a fresh snapshot is empty.
    h = pub.publish_serial(msg);
    shuttle_quiesce_topic("wait.sv");
    if (h.done() == 0 || sink.count != 4)
      $error("waits: quiesce_topic returned before the frame completed");
    shuttle_quiesce_all();

    sub.unsubscribe();
  endtask
endmodule

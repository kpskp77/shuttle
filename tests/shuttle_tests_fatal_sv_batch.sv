// ============================================================================
// shuttle_tests_fatal_sv_batch.sv — VCS top for the SV half of the batch-wait
// fatal path
//
// The callback calls shuttle_wait_all() while its own frame is being delivered.
// The snapshot necessarily contains that frame, so the batch self-wait check
// ends the simulation through weave::fatal → $fatal. Judged with inverted
// expectation by tests/run-eda.sh --expect-fatal: returning at all is failure.
// ============================================================================

module shuttle_tests_fatal_sv_batch;
  timeunit 1ns;
  timeprecision 1ps;

  import shuttle_pkg::*;
  import shuttle_tests_fixtures::*;

  class BatchWaitSink implements shuttle_sink;
    shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) pub;

    virtual task invoke(input byte payload[], input shuttle_meta meta);
      shuttle_wait_all();
      $display("[fatal-sv-batch] wait_all returned: the diagnosis is catchable again");
      $fatal(1, "SHUTTLE FATAL SV BATCH PAYLOAD RETURNED");
    endtask
  endclass

  initial begin : run_fatal_sv_batch
    automatic BatchWaitSink               sink = new();
    automatic shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) pub = new("fatal.sv.batch");
    automatic XMsg                    m    = new();
    automatic shuttle_subscription    sub;
    sink.pub = pub;
    sub = shuttle_subscribe("fatal.sv.batch", sink, "XMsg");
    m.addr = 32'hB1;
    m.data = 32'h0;
    pub.publish_serial(m).wait_done();
    #(1us);
    $display("[fatal-sv-batch] the outer frame completed without the diagnosis");
    $fatal(1, "SHUTTLE FATAL SV BATCH PAYLOAD RETURNED");
  end
endmodule

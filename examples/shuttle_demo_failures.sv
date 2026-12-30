// ============================================================================
// shuttle_demo_failures.sv — handle validity checks after construction
//
// SystemVerilog has no exceptions. Invalid registrations log at error level and
// leave the publisher invalid or return a null subscription; those paths are
// exercised by the test suite, not here (the demo gate treats error-level logs
// as failures). This demo checks the status accessors on the valid path: a
// fresh binding has no error recorded and still yields a usable publisher.
// ============================================================================

module shuttle_demo_failures;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import shuttle_demo_msgs::*;

  task automatic run();
    automatic shuttle_publisher #(UartTx) good = new ("fail.sv.bind");
    automatic UartTx                      msg = new();

    if (!good.valid() || good.last_error() != "")
      $error("failures: a valid publisher must be valid and carry no error");
    if (good.publish_now(msg, SHUTTLE_NOW_SKIP) == null)
      $error("failures: a valid publisher must return a publication handle");
  endtask

endmodule

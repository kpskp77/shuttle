// ============================================================================
// shuttle_tests_mailbox.sv — mailbox: queue, deadline, bounded overflow, close
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_mailbox;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // ── Mailbox: subscription + queue, pure SV (weave's weave_notify only) ────────────────
  task automatic case_mailbox();
    automatic shuttle_mailbox #(XMsg)   box    = new("sv.t.mbox");
    automatic shuttle_publisher #(XMsg) pub    = new("sv.t.mbox");
    automatic XMsg                m      = new();
    automatic shuttle_mailbox_item #(XMsg) item;
    automatic bit                 ok;
    automatic XMsg                got;
    automatic shuttle_publication      h;
    automatic shuttle_mailbox #(XMsg)   cap_box = new("sv.t.mboxcap", 2, SHUTTLE_OVERFLOW_DROP_NEWEST);
    automatic shuttle_publisher #(XMsg) pub2  = new("sv.t.mboxcap");

    // nonblocking fill: publish_now delivers to the nonblocking entry synchronously
    m.addr = 32'h701;
    m.data = 32'h702;
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h.subscriber_count() == 1, "mbox.is_target");  // a mailbox is an ordinary subscriber
    check(box.size() == 1, "mbox.now_fills_synchronously");

    check(box.try_recv(item) != 0, "mbox.try_recv_ok");
    got = item.value;
    check(got.addr == 32'h701 && got.data == 32'h702, "mbox.payload");
    check(item.meta.topic_name == "sv.t.mbox", "mbox.meta_topic");
    check(box.try_recv(item) == 0, "mbox.try_recv_empty");
    check(item == null, "mbox.try_recv_empty_item");
    check(box.received() == 1, "mbox.received_count");

    // blocking receive with a timeout: nothing published → ok == 0, and no frame is lost
    box.recv(ok, item, 10_000_000);  // 10ns
    check(ok == 0, "mbox.timeout");
    check(item == null, "mbox.timeout_item");
    h = pub.publish_serial(m);
    h.wait_done();
    box.recv(ok, item, weave_us(1));
    check(ok == 1, "mbox.serial_fills");

    // bounded mailbox: drop_newest keeps the queue at capacity and counts the losses
    for (int i = 1; i <= 4; ++i) begin
      m.addr = i;
      h = pub2.publish_now(m, SHUTTLE_NOW_SKIP);
    end
    check(cap_box.size() == 2, "mbox.capacity_bound");
    check(cap_box.received() == 2, "mbox.capacity_received");
    check(cap_box.overflowed() == 2, "mbox.capacity_overflowed");
    cap_box.close();

    // close: the queued frame is still readable, then recv reports ok == 0 without hanging
    box.close();
    check(box.closed() != 0, "mbox.closed_flag");
    box.recv(ok, item, 0);
    check(ok == 0, "mbox.recv_after_close");
    check(item == null, "mbox.recv_after_close_item");
    check(box.try_recv(item) == 0, "mbox.try_recv_after_close");

    // Raw bytes twin: wildcard subscription, undecoded payload bytes in item.value.
    begin
      automatic shuttle_mailbox_bytes raw_box = new("sv.t.mboxbytes");
      automatic shuttle_publisher #(XMsg) raw_pub = new("sv.t.mboxbytes");
      automatic shuttle_mailbox_item raw_item;
      automatic XMsg raw_msg = new();
      raw_msg.addr = 32'h801;
      raw_msg.data = 32'h802;
      h = raw_pub.publish_now(raw_msg, SHUTTLE_NOW_SKIP);
      check(raw_box.size() == 1, "mbox.bytes_now");
      check(raw_box.try_recv(raw_item), "mbox.bytes_recv");
      got = shuttle_packer #(XMsg)::unpack(raw_item.value);
      check(got.addr == 32'h801 && got.data == 32'h802, "mbox.bytes_payload");
      check(raw_item.meta.topic_name == "sv.t.mboxbytes", "mbox.bytes_meta");
      raw_box.close();
    end
  endtask

  // Bounded raw mailbox: overflow accounting, a frame queued before close stays readable,
  // and a closed mailbox accepts no further frame.
  task automatic case_mailbox_bounds();
    automatic shuttle_mailbox_bytes raw =
        new ("sv.t.mboxbytescap", 1, SHUTTLE_OVERFLOW_DROP_NEWEST);
    automatic shuttle_publisher #(XMsg) pub = new ("sv.t.mboxbytescap");
    automatic shuttle_mailbox_item item;
    automatic XMsg                m   = new ();
    automatic shuttle_publication h;
    automatic XMsg                got;
    automatic bit                 ok;

    for (int i = 1; i <= 3; ++i) begin
      m.addr = i;
      h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    end
    check(raw.size() == 1, "mbox.bytes_capacity");
    check(raw.received() == 1, "mbox.bytes_capacity_received");
    check(raw.overflowed() == 2, "mbox.bytes_capacity_overflowed");

    raw.close();
    check(raw.closed() != 0, "mbox.bytes_closed");
    m.addr = 99;
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(raw.size() == 1, "mbox.bytes_closed_accepts_none");
    check(raw.try_recv(item) != 0, "mbox.bytes_closed_queued_readable");
    if (item != null) begin
      got = shuttle_packer #(XMsg)::unpack(item.value);
      check(got.addr == 1, "mbox.bytes_queued_payload_intact");
    end
    raw.recv(ok, item, weave_us(1));
    check(ok == 0, "mbox.bytes_closed_timed_recv");
  endtask

  // Native scalar mailbox with an explicit codec type: the queue stores decoded int values.
  task automatic case_mailbox_native();
    automatic shuttle_mailbox #(int, shuttle_codec_i32) box = new("sv.t.mbxnative");
    automatic shuttle_publisher #(int, shuttle_codec_i32) pub = new("sv.t.mbxnative");
    automatic shuttle_mailbox_item #(int) item;
    automatic shuttle_publication h;
    check(pub.publish_now(-7, SHUTTLE_NOW_SKIP) != null, "mbx_native.published");
    check(box.try_recv(item) != 0, "mbx_native.try_recv");
    check(item != null && item.value == -7, "mbx_native.value");
    check(box.received() == 1, "mbx_native.received");
    box.close();
  endtask
endmodule

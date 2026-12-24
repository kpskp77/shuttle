// ============================================================================
// shuttle_tests_xlang.sv — cross-language round trips paired with tests/shuttle_tests_xlang.cpp
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_xlang;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // ── Inheritance sink: decodes the C++-side XChain (negative middle field included) ──
  class InhRec implements shuttle_sink;
    int    count = 0;
    XChain last;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XChain c = shuttle_packer #(XChain)::unpack(payload);
      count++;
      last = c;
    endtask
  endclass

  // ── Nested-type sink: decodes the C++-side XTrack (negative coordinates included) ──
  class NestRec implements shuttle_sink;
    int    count = 0;
    XTrack last;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XTrack t = shuttle_packer #(XTrack)::unpack(payload);
      count++;
      last = t;
    endtask
  endclass

  // ── Namespaced-type sink: decodes the C++-side XNsMsg and records its type tag ──
  class NsRec implements shuttle_sink;
    int     count = 0;
    string  tag = "";
    XNsMsg  last;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XNsMsg m = shuttle_packer #(XNsMsg)::unpack(payload);
      count++;
      tag = meta.type_tag;
      last = m;
    endtask
  endclass

  // ── Cross-language round trip: C++ side in tests/shuttle_tests_xlang.cpp ────────────────────
  task automatic case_xlang();
    automatic Rec                 rec       = new();
    automatic shuttle_subscription         sub       = shuttle_subscribe("xlang.cpp2sv", rec, "XMsg");
    automatic shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) ready_pub = new("xlang.sv_ready");
    automatic shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) to_cpp    = new("xlang.sv2cpp");
    automatic XMsg                m         = new();
    automatic shuttle_publication      h;
    automatic bit                 ok;

    // rendezvous with C++ case1 (its ready subscriber is registered and the service below exists)
    xlang_barrier("case1");

    // ready frame: C++ subscribed before the barrier, so the ready target is already registered
    m.addr = 32'h1;
    m.data = 32'h0;
    h = ready_pub.publish_serial(m);
    h.wait_done();

    // 2) wait until the C++ side has sent all 3 frames (10us steps, up to 50ms of simulation time)
    for (int i = 0; i < 5000 && rec.blk_count < 3; i++) #(10us);

    check(rec.blk_count == 3, "xlang.cpp2sv.count");
    check(rec.order.size() == 3 && rec.order[0] == 1 && rec.order[1] == 2 && rec.order[2] == 3,
          "xlang.cpp2sv.fifo");
    if (rec.last != null) check(rec.last.data == 32'h300, "xlang.cpp2sv.payload");
    check(rec.seqs.size() == 3 && rec.seqs[0] < rec.seqs[1] && rec.seqs[1] < rec.seqs[2],
          "xlang.cpp2sv.seq_monotonic");

    // 3) send 3 frames back; wait_done returning means the C++-side callbacks have finished
    for (int i = 0; i < 3; i++) begin
      m.addr = 32'h51 + i;
      m.data = 32'hA0 + i;
      h = to_cpp.publish_serial(m);
      h.wait_done();
      ok = (h.first_error() == "");
      check(ok, "xlang.sv2cpp.no_failure");
    end

    // case4 registers its mailbox before this barrier; publish the ready frame only after it passes.
    xlang_barrier("case4");
    m.addr = 32'h2;
    m.data = 32'h0;
    h = ready_pub.publish_serial(m);
    h.wait_done();
    g_xlang_done++;
  endtask

  // A sink that publishes from inside its own callback and then suspends. That nested publish
  // forces the simulator to run a C++ frame in the middle of the outer delivery; older weave builds
  // came back from it with no current task, so the next C++ subscriber that blocked threw
  // "weave: blocking primitive outside task context" (../weave/bugs.md; fixed by keying the task
  // identity per simulation process).
  class MixedSink implements shuttle_sink;
    int                 count = 0;
    XMsg                last;
    shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) nested;

    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      count++;
      last = m;
      if (nested != null) void'(nested.publish_serial(m));
      #(1ns);
    endtask
  endclass

  // Cross-language mixed target set (C++ side: case6 in tests/shuttle_tests_xlang.cpp). The SV sink
  // registers before the C++ subscriber does, so the frame's target list is
  // [SV blocking entry, C++ blocking subscriber] - the ordering that used to break the identity.
  task automatic case_xlang_mixed();
    automatic MixedSink           sink  = new();
    automatic shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) ready = new("xlang.mixed.ready");
    automatic XMsg                note  = new();
    automatic shuttle_publication      h;
    automatic shuttle_subscription         sub;

    sink.nested = new("xlang.mixed.mon");
    sub         = shuttle_subscribe("xlang.mixed.tx", sink, "XMsg");
    check(sub != null, "xlang.mixed.sink_registered");

    // rendezvous with C++ case6 (the sink and the nested publisher above are ready, and the C++
    // ready subscriber is registered)
    xlang_barrier("case6");

    // ready frame: the C++ subscriber now exists, so it is the second target of the frame it
    // publishes below
    note.addr = 32'h1;
    note.data = 32'h0;
    h = ready.publish_serial(note);
    h.wait_done();
    check(h.done() && h.first_error() == "", "xlang.mixed.ready_no_failure");

    // the frame itself comes from the C++ side (0xA1/0xB2); bounded so a broken handshake fails loudly
    for (int i = 0; i < 20000 && sink.count == 0; i++) #(10us);
    check(sink.count == 1, "xlang.mixed.sink_delivered");
    if (sink.last != null) begin
      check(sink.last.addr == 32'hA1, "xlang.mixed.sink_payload_addr");
      check(sink.last.data == 32'hB2, "xlang.mixed.sink_payload_data");
    end
    g_xlang_done++;
  endtask

  // ── Cross-language nested message types: C++ side in tests/shuttle_tests_xlang.cpp case7 ─────────
  // The C++ publisher sends one XTrack with negative coordinates; we decode it with the generated
  // nested codec, verify every field, and answer with another XTrack so the C++ side exercises
  // Codec<XTrack> recursing Codec<XPoint> on the way back. Handshake: the C++ ready subscriber
  // registers before the barrier and we announce readiness after ours passes, so the C++ publish
  // always has its target.
  task automatic case_xlang_nested();
    automatic NestRec               rec       = new();
    automatic shuttle_subscription           sub       = shuttle_subscribe("xlang.nest.cpp2sv", rec, "XTrack");
    automatic shuttle_publisher #(XTrack, XTrack, XTrack::type_tag) ready_pub = new("xlang.nest.ready");
    automatic shuttle_publisher #(XTrack, XTrack, XTrack::type_tag) to_cpp    = new("xlang.nest.sv2cpp");
    automatic XTrack                m         = new();
    automatic shuttle_publication        h;
    automatic bit                   ok;

    check(sub != null, "xlang.nest.subscribed");

    // rendezvous with C++ case7
    xlang_barrier("case7");

    // ready frame: the C++ subscriber registered before the barrier
    m.id = 1;
    h = ready_pub.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.nest.ready_no_failure");

    // wait for the C++-side nested frame; bounded so a broken handshake fails loudly
    for (int i = 0; i < 5000 && rec.count < 1; i++) #(10us);
    check(rec.count == 1, "xlang.nest.count");
    if (rec.last != null) begin
      check(rec.last.id == 32'hC0FFEE01, "xlang.nest.id");
      check(rec.last.origin.x == -100 && rec.last.origin.y == 200, "xlang.nest.origin");
      check(rec.last.dest.x == 300 && rec.last.dest.y == -400, "xlang.nest.dest");
    end

    // answer with another nested frame; wait_done returning means the C++ callback has finished
    m = new();
    m.id = 2;
    m.origin.x = 1;
    m.origin.y = -2;
    m.dest.x = -3;
    m.dest.y = 4;
    h = to_cpp.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.nest.no_failure");
    g_xlang_done++;
  endtask

  // ── Inheritance chain, both directions (mirror case8 of tests/shuttle_tests_xlang.cpp) ──
  // The C++ side registers XChain with SHUTTLE_REFLECT_DERIVED, so its encoded form is the base
  // encoding followed by the own fields; the SV classes reach the same layout through
  // `shuttle_base. Decoding here proves both delegations agree byte for byte, and the frame going
  // back proves the SV pack order is what Codec<XChain> expects.
  task automatic case_xlang_inherit();
    automatic InhRec               rec       = new();
    automatic shuttle_subscription          sub       = shuttle_subscribe("xlang.inherit.cpp2sv", rec, "XChain");
    automatic shuttle_publisher #(XChain, XChain, XChain::type_tag) ready_pub = new("xlang.inherit.ready");
    automatic shuttle_publisher #(XChain, XChain, XChain::type_tag) to_cpp    = new("xlang.inherit.sv2cpp");
    automatic XChain               m         = new();
    automatic shuttle_publication       h;
    automatic bit                  ok;

    check(sub != null, "xlang.inherit.subscribed");

    // rendezvous with C++ case8
    xlang_barrier("case8");

    // ready frame: the C++ subscriber registered before the barrier
    m.seq   = 1;
    m.level = 0;
    m.flag  = 0;
    h = ready_pub.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.inherit.ready_no_failure");

    // wait for the C++-side frame; bounded so a broken handshake fails loudly
    for (int i = 0; i < 5000 && rec.count < 1; i++) #(10us);
    check(rec.count == 1, "xlang.inherit.count");
    if (rec.last != null) begin
      check(rec.last.seq == 32'hC0FFEE02, "xlang.inherit.seq");
      check(rec.last.level == -7, "xlang.inherit.level");
      check(rec.last.flag == 8'h5A, "xlang.inherit.flag");
    end

    // answer with another chain; wait_done returning means the C++ callback has finished
    m = new();
    m.seq   = 2;
    m.level = -3;
    m.flag  = 8'hA5;
    h = to_cpp.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.inherit.no_failure");
    g_xlang_done++;
  endtask

  // ── Namespaced C++ message type (mirror case9 of tests/shuttle_tests_xlang.cpp) ──
  // The C++ struct is declared in namespace xlang_ns and reflected through a global unqualified
  // alias, so its type_tag is "XNsMsg" — the string shuttle_reflect_begin(XNsMsg) declares here.
  // Reflecting the qualified name on the C++ side would tag the frames "xlang_ns::XNsMsg", which
  // no SV class can declare; the subscriber would then simply never be a target.
  task automatic case_xlang_namespace();
    automatic NsRec                rec       = new();
    automatic shuttle_subscription          sub       = shuttle_subscribe("xlang.ns.cpp2sv", rec, "XNsMsg");
    automatic shuttle_publisher #(XNsMsg, XNsMsg, XNsMsg::type_tag) ready_pub = new("xlang.ns.ready");
    automatic shuttle_publisher #(XNsMsg, XNsMsg, XNsMsg::type_tag) to_cpp    = new("xlang.ns.sv2cpp");
    automatic XNsMsg               m         = new();
    automatic shuttle_publication       h;
    automatic bit                  ok;

    check(sub != null, "xlang.ns.subscribed");

    // rendezvous with C++ case9
    xlang_barrier("case9");

    // ready frame: the C++ subscriber registered before the barrier
    m.code  = 1;
    m.delta = 0;
    h = ready_pub.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.ns.ready_no_failure");

    // wait for the C++-side frame; bounded so a broken handshake fails loudly
    for (int i = 0; i < 5000 && rec.count < 1; i++) #(10us);
    check(rec.count == 1, "xlang.ns.count");
    check(rec.tag == "XNsMsg", "xlang.ns.tag_is_alias_spelling");
    if (rec.last != null) begin
      check(rec.last.code == 32'hC0FFEE03, "xlang.ns.code");
      check(rec.last.delta == -9, "xlang.ns.delta");
    end

    // answer with another namespaced frame; wait_done returning means the C++ callback finished
    m = new();
    m.code  = 7;
    m.delta = -11;
    h = to_cpp.publish_serial(m);
    h.wait_done();
    ok = (h.first_error() == "");
    check(ok, "xlang.ns.no_failure");
    g_xlang_done++;
  endtask

  // ── Raw frame reaching a typed subscriber (mirror case11 of tests/shuttle_tests_xlang.cpp) ──
  // The SV side publishes on "xlang.raw.tx" before any C++ typed subscriber exists, so the broker
  // binds the topic as a raw byte stream (raw_ops). The C++ side then registers a *wildcard* typed
  // subscriber (no topic_declare, so the binding stays raw), and the second publish makes that raw
  // frame hit a typed target it cannot materialize — a PublishError counted as a subscriber
  // failure. The SV side observes it through shuttle_c_wait_pub_ (SHUTTLE_WAIT_FAILED), never
  // through wait_done() (which would $error on a failed frame). ──
  class RawRec implements shuttle_sink;
    int     count = 0;
    XRawMsg last;
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XRawMsg m = shuttle_packer #(XRawMsg)::unpack(payload);
      count++;
      last = m;
    endtask
  endclass

  task automatic case_xlang_raw();
    automatic RawRec               rec  = new();
    automatic shuttle_subscription           sub  = shuttle_subscribe("xlang.raw.tx", rec, "XRawMsg");
    automatic shuttle_publisher #(XRawMsg, XRawMsg, XRawMsg::type_tag) pub  = new("xlang.raw.tx");
    automatic XRawMsg              m    = new();
    automatic shuttle_publication        first, second;
    automatic int                  st   = -1;

    check(sub != null, "raw.subscribed");

    // (1) first publish: no C++ typed sub exists yet, so the broker binds raw_ops; the external
    //     sink receives the frame normally
    m.v   = 32'h1;
    first = pub.publish_serial(m);
    first.wait_done();
    check(first.first_error() == "", "raw.first_no_failure");
    check(rec.count == 1, "raw.first_delivered");
    xlang_barrier("case11_bind");

    // (2) rendezvous: the C++ side has now registered its wildcard typed subscriber
    xlang_barrier("case11_pub");

    // (3) second publish: the raw frame also hits the C++ typed subscriber → PublishError
    m.v    = 32'h2;
    second = pub.publish_serial(m);
    shuttle_c_wait_pub_(second.id(), 0, st);
    check(st == SHUTTLE_WAIT_FAILED, "raw.second_failed");
    check(second.first_error() != "", "raw.second_has_error");
    g_xlang_done++;
  endtask

  // ── Concurrent revocations: the probe answers per delivery task (mirror case12 in
  // tests/shuttle_tests_xlang.cpp) ─────────────────────────────────────────────────────────────
  // Two blocking sinks are in out-of-weave blocking inside their callbacks at the same time; the C++
  // side revokes the frame of the *first* registered one while both are out of weave. Sink A (10ns)
  // resumes while sink B (50ns) is still in out-of-weave blocking, so a process-wide current-frame pointer would hand A the flag of
  // B — and A would answer a frame that had already been revoked.
  class RevSink implements shuttle_sink;
    int                       count        = 0;
    int                       answers      = 0;
    int                       revoked_seen = 0;
    int                       delay_ns     = 10;
    shuttle_publisher #(XMsg, XMsg, XMsg::type_tag) answer;

    virtual task invoke(input byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      count++;
      #(delay_ns * 1ns);
      if (shuttle_c_frame_revoked_() != 0) begin
        revoked_seen++;
        return;
      end
      if (answer != null) begin
        answers++;
        void'(answer.publish_serial(m));
      end
    endtask
  endclass

  task automatic case_xlang_revoke();
    automatic RevSink              sink_a = new();
    automatic RevSink              sink_b = new();
    automatic shuttle_subscription sub_a, sub_b;

    sink_a.delay_ns = 10;
    sink_b.delay_ns = 50;
    sink_a.answer   = new("xlang.rev.answer");
    sink_b.answer   = new("xlang.rev.answer");
    sub_a           = shuttle_subscribe("xlang.rev.a", sink_a, "XMsg");
    sub_b           = shuttle_subscribe("xlang.rev.b", sink_b, "XMsg");
    check(sub_a != null && sub_b != null, "xlang.revoke.subs_registered");

    xlang_barrier("case12");

    // bounded wait: both deliveries start at once, the revoked one resumes at 10ns, the live one at 50ns
    for (int i = 0; i < 20000 && (sink_a.count == 0 || sink_b.answers == 0); i++) #(10us);

    check(sink_a.count == 1, "xlang.revoke.revoked_sink_ran");
    check(sink_a.revoked_seen == 1, "xlang.revoke.revoked_sink_saw_its_own_flag");
    check(sink_a.answers == 0, "xlang.revoke.revoked_frame_not_answered");
    check(sink_b.answers == 1, "xlang.revoke.live_frame_answered");
    g_xlang_done++;
  endtask

endmodule

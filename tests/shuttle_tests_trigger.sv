// ============================================================================
// shuttle_tests_trigger.sv — deferred/concurrent triggers, timeouts, edges
//
// Compile order: weave_pkg.sv → shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_trigger;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // Driven by case_edge_watch: the signal the watcher sees through its virtual interface.
  shuttle_tests_edge_if edge_if();

  // ── SHUTTLE_TRIG_SV, user side: a condition that lives in the testbench ───────────────────────
  // wait_ready() is the override point. The base class waits for fire(); this one waits for a clock
  // edge and knows nothing about fire() — publish with after_custom(c) delivers on the next posedge,
  // and fire() still ends a wait the edge has not ended yet.
  class TestClkTrigger extends shuttle_trigger;
    virtual shuttle_tests_edge_if vif;
    function new(virtual shuttle_tests_edge_if v);
      vif = v;
    endfunction
    virtual task wait_ready();
      @(posedge vif.clk);
    endtask
  endclass

  // Owes two clock edges, so two frames published at different times finish at different edges —
  // that is what exposes a kill that leaks between activations of wait_release(). The counting is
  // the override's, not a parameter, and inheriting shuttle_edge_watch registers the object.
  class TwoEdgeTrigger extends shuttle_edge_watch;
    virtual shuttle_tests_edge_if vif;
    function new(virtual shuttle_tests_edge_if v);
      super.new();
      vif = v;
    endfunction
    virtual task wait_ready();
      repeat (2) @(posedge vif.clk);
    endtask
  endclass

  // ── Deferred trigger: no delivery before the condition holds, and the Publication stays incomplete ───────────────
  task automatic case_trigger();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscribe("sv.t.trig", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.trig");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 7;
    m.data = 8;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(200_000_000));  // 200ns
    check(rec.blk_count == 0, "trigger.not_before_delay");
    check(h.done() == 0, "trigger.not_done_before_delay");
    h.wait_done();
    check(rec.blk_count == 1, "trigger.delivered_after_delay");
    check(rec.last.addr == 7, "trigger.payload");
  endtask

  // A wait_pub deadline: the timeout leg fires, the frame stays pending and completes later.
  // Exercised through shuttle_c_wait_pub directly because shuttle_publication::wait_done() turns a
  // timeout into $error by design (this file never calls $error).
  task automatic case_wait_timeout();
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.timeout");
    automatic Rec                 rec = new();
    automatic XMsg                m   = new();
    automatic int                 st  = -1;
    automatic shuttle_subscription         sub;
    automatic shuttle_publication      h;

    sub = shuttle_subscribe("sv.t.timeout", rec, "XMsg");
    check(sub.id() != 0, "wait.timeout_subscribed");
    m.addr = 32'hA1;
    m.data = 32'hB2;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(10_000_000));  // the frame is due at 10 ns
    shuttle_c_wait_pub(h.id(), 1_000_000, st);                            // give up after 1 ns
    check(st == SHUTTLE_WAIT_TIMEOUT, "wait.timeout_fires");
    check(!h.done(), "wait.timeout_leaves_the_frame_pending");
    shuttle_c_wait_pub(h.id(), 0, st);                                    // no deadline: wait it out
    check(st == SHUTTLE_WAIT_OK && h.done(), "wait.completes_after_the_deadline");
    check(rec.blk_count == 1, "wait.deadline_delivered_once");
  endtask

  // ── Deferred publish on an external edge: arm a weave_edge and publish from its waiter ──────────
  // There is no event trigger any more, so this *is* the documented recipe: the edge stays on the
  // SV side (it never crosses the DPI boundary) and the frame is published when the edge fires.
  // Note the edge semantics it inherits from weave: a fire() with no waiter is lost, so the waiter
  // has to be armed before the fire.
  task automatic case_event();
    automatic weave_edge          ev  = new("sv.t.ev.edge");
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscribe("sv.t.ev", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.ev");
    automatic XMsg                m   = new();
    m.addr = 32'hE0;
    m.data = 32'h0;
    fork
      begin
        ev.wait_edge();
        pub.publish_serial(m);
      end
    join_none
    #(10ns);
    check(rec.blk_count == 0, "event.not_before_fire");
    ev.fire();
    for (int i = 0; i < 1000 && rec.blk_count == 0; i++) #(1ns);
    check(rec.blk_count == 1, "event.delivered_after_fire");
    check(rec.last.addr == 32'hE0, "event.payload");
    ev.fire();  // nobody is armed now: a fire with no waiter is lost, it does not latch
    #(100ns);
    check(rec.blk_count == 1, "event.fire_without_waiter_lost");
    sub.unsubscribe();
  endtask

  // after_edge: the same weave_edge the C++ side reaches through weave::sv::Edge, but with *trigger*
  // semantics — the snapshot (subscribers + payload) is taken at the publish call, not at fire time,
  // which is exactly what the fork recipe above cannot give. Only the edge *name* crosses the DPI
  // boundary (C++ finds it in weave's own table), and an edge is not a latch: a fire that lands
  // before the delivery process registered its wait is lost.
  task automatic case_edge_trigger();
    automatic weave_edge          ev    = new("sv.t.ev.trig");
    automatic Rec                 early = new();
    automatic Rec                 late  = new();
    automatic shuttle_subscription         sub   = shuttle_subscribe("sv.t.ev.trig", early, "XMsg");
    automatic shuttle_publisher #(XMsg) pub   = new("sv.t.ev.trig");
    automatic XMsg                m     = new();
    automatic XMsg                m2    = new();
    automatic shuttle_publication      h;
    automatic shuttle_publication      h2;
    automatic shuttle_subscription         later;
    m.addr  = 32'hA1;
    m2.addr = 32'hA2;
    h = pub.publish_serial(m, shuttle_trigger::after_edge(ev));
    // subscribed *after* the publish: the snapshot was already taken, so this is not a target
    later = shuttle_subscribe("sv.t.ev.trig", late, "XMsg");
    #(10ns);
    check(early.blk_count == 0, "edge_trigger.not_before_fire");
    check(!h.done(), "edge_trigger.pending_before_fire");
    ev.fire();
    h.wait_done();
    check(early.blk_count == 1, "edge_trigger.delivered_after_fire");
    check(early.last.addr == 32'hA1, "edge_trigger.payload");
    check(late.blk_count == 0, "edge_trigger.snapshot_at_publish");
    check(h.finished() == 1, "edge_trigger.target_count");
    check(h.first_error() == "", "edge_trigger.no_failure");

    // no suspension between the publish and the fire, so the delivery process has not registered
    // its wait yet: the edge is lost (unlike after_pub / a sticky event)
    h2 = pub.publish_serial(m2, shuttle_trigger::after_edge(ev));
    ev.fire();
    #(10ns);
    check(!h2.done(), "edge_trigger.lost_edge_does_not_latch");
    ev.fire();
    h2.wait_done();
    check(early.blk_count == 2, "edge_trigger.second_fire_delivers");
    check(early.last.addr == 32'hA2, "edge_trigger.second_payload");
    later.unsubscribe();
    sub.unsubscribe();
  endtask

  // ── after_pub: a frame starts only once another publication has completed ─────────────────
  task automatic case_after_pub();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscribe("sv.t.apub", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.apub");
    automatic XMsg                m   = new();
    automatic shuttle_publication      first, second;
    m.addr  = 1;
    first  = pub.publish_serial(m, shuttle_trigger::after_delay(100_000_000));  // due at 100ns
    m.addr  = 2;
    second = pub.publish_serial(m, shuttle_trigger::after_pub(first));
    check(rec.blk_count == 0, "after_pub.not_before_first");
    check(second.done() == 0, "after_pub.pending_before_first");
    #(50ns);
    check(rec.blk_count == 0, "after_pub.still_pending_midway");
    #(100ns);
    for (int i = 0; i < 1000 && rec.blk_count < 2; i++) #(1ns);
    check(rec.blk_count == 2, "after_pub.both_delivered");
    check(rec.order.size() == 2 && rec.order[0] == 1 && rec.order[1] == 2,
          "after_pub.first_then_second");
    first.wait_done();
    second.wait_done();
    check(first.done() && second.done(), "after_pub.both_done");
  endtask

  // ── shuttle_edge_watch: the edge expression as class code ──────────────────────────
  // The watcher *is* a trigger (`shuttle_edge_watch extends shuttle_trigger`): it is published with
  // directly, and the edge is waited on demand inside the frame's delivery process — no checker
  // process runs between frames. This is the posedge-only class `shuttle_posedge_watch_class`
  // generated in the fixtures package; case_edge_watch_polarity covers the other two macros.
  task automatic case_edge_watch();
    automatic TestPosClkWatch             w   = new(edge_if);
    automatic Rec                         rec = new();
    automatic shuttle_subscription             sub = shuttle_subscribe("sv.t.watch", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch");
    automatic XMsg                        m   = new();
    automatic shuttle_publication            h;
    check(w.kind == SHUTTLE_TRIG_SV, "edge_watch.is_a_trigger");
    m.addr = 32'hC1;
    h = pub.publish_serial(m, shuttle_trigger::after_custom(w));  // no-op: w is registered already
    check(h.subscriber_count() == 1 && !h.done(), "edge_watch.snapshot_and_deferred");
    #(10ns);
    check(rec.blk_count == 0, "edge_watch.not_before_edge");
    check(!h.done(), "edge_watch.pending_before_edge");
    edge_if.clk = 1;  // posedge -> the frame's own wait returns
    h.wait_done();
    check(rec.blk_count == 1, "edge_watch.delivered_on_posedge");
    check(rec.last.addr == 32'hC1, "edge_watch.payload");
    check(h.first_error() == "", "edge_watch.no_failure");

    m.addr = 32'hC2;
    h = pub.publish_serial(m, w);  // handed to publish as it is
    #(10ns);
    edge_if.clk = 0;  // negedge while waiting: this class does not wait for it
    #(10ns);
    check(rec.blk_count == 1, "edge_watch.negedge_ignored");
    edge_if.clk = 1;  // posedge -> released
    h.wait_done();
    check(rec.blk_count == 2, "edge_watch.second_posedge");
    check(rec.last.addr == 32'hC2, "edge_watch.second_payload");
    sub.unsubscribe();
  endtask

  // ── Polarity: one macro per edge expression, and the count belongs to the override ──
  // `shuttle_edge_watch_class` waits for any change of the signal, the posedge/negedge macros for
  // one direction. Two counted edges is a `repeat (2)` inside a subclass (TwoEdgeTrigger), not a
  // parameter — and two counts are two trigger objects.
  task automatic case_edge_watch_polarity();
    automatic TestAnyClkWatch             any_w = new(edge_if);
    automatic TestNegClkWatch             neg_w = new(edge_if);
    automatic Rec                         rec = new();
    automatic shuttle_subscription            sub = shuttle_subscribe("sv.t.watch.pol", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch.pol");
    automatic XMsg                            m = new();
    automatic shuttle_publication               h;

    edge_if.clk = 0;
    #(1ns);

    m.addr = 32'hE1;
    h = pub.publish_serial(m, any_w);
    #(10ns);
    edge_if.clk = 1;  // posedge is enough for the both-edge waiter
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'hE1, "edge_pol.both_on_posedge");

    m.addr = 32'hE2;
    h = pub.publish_serial(m, any_w);
    #(10ns);
    edge_if.clk = 0;  // and so is a negedge
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'hE2, "edge_pol.both_on_negedge");

    m.addr = 32'hE3;
    h = pub.publish_serial(m, neg_w);
    #(10ns);
    edge_if.clk = 1;  // a posedge is not this trigger's edge
    #(10ns);
    check(rec.blk_count == 2, "edge_pol.neg_ignores_posedge");
    edge_if.clk = 0;
    h.wait_done();
    check(rec.blk_count == 3 && rec.last.addr == 32'hE3, "edge_pol.neg_on_negedge");

    // Counted wait: `repeat (2) @(posedge vif.clk)` in the override (TwoEdgeTrigger).
    begin
      automatic TwoEdgeTrigger two = new(edge_if);
      m.addr = 32'hE4;
      h = pub.publish_serial(m, two);
      #(10ns);
      edge_if.clk = 1;  // posedge 1 of 2: swallowed
      #(10ns);
      check(rec.blk_count == 3, "edge_pol.count_swallows_first");
      edge_if.clk = 0;
      #(10ns);
      edge_if.clk = 1;  // posedge 2 of 2 -> released
      h.wait_done();
      check(rec.blk_count == 4 && rec.last.addr == 32'hE4, "edge_pol.count_fires");
    end
    sub.unsubscribe();
  endtask

  // ── The watcher's SV-side verbs: fire() releases a frame the edge has not released (sticky
  //    afterwards), and a revoked frame settles at once and is never delivered while the parked
  //    wait ends at the next edge without a failure. ──────────────
  task automatic case_edge_watch_release();
    automatic TestPosClkWatch             w   = new(edge_if);
    automatic Rec                         rec = new();
    automatic shuttle_subscription            sub = shuttle_subscribe("sv.t.watch.rel", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch.rel");
    automatic XMsg                        m   = new();
    automatic shuttle_publication             h;
    edge_if.clk = 0;
    #(1ns);

    m.addr = 32'hD1;
    h      = pub.publish_serial(m, w);
    #(10ns);
    check(!h.done() && rec.blk_count == 0, "watch_rel.waiting_on_edge");
    w.fire();
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'hD1, "watch_rel.fired_early");
    check(w.fired(), "watch_rel.sticky_after_fire");

    m.addr = 32'hD2;
    h      = pub.publish_serial(m, w);  // sticky: no wait at all
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'hD2, "watch_rel.sticky_second_frame");

    w = new(edge_if);  // a fresh watcher: a fresh, unfired condition
    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'hD3;
    h      = pub.publish_serial(m, w);
    #(10ns);
    check(h.revoke(), "watch_rel.revoke_accepted");
    check(h.done() && h.revoked() == 1 && h.finished() == 1, "watch_rel.revoked_is_done");
    #(10ns);
    check(rec.blk_count == 2, "watch_rel.revoked_not_delivered");
    edge_if.clk = 1;  // the abandoned wait returns here
    #(10ns);
    check(rec.blk_count == 2 && h.first_error() == "", "watch_rel.revoked_wait_is_clean");
    check(!w.fired(), "watch_rel.edge_is_not_a_fire");
    sub.unsubscribe();
  endtask

  // ── SHUTTLE_TRIG_SV: the condition lives in SV and runs only when a frame waits ─────────────
  // manual() is the base condition: nothing but fire() releases the wait, and nothing runs until a
  // frame is actually waiting (no background process, unlike a watcher). The wait is entered in the
  // frame's own delivery process, so the publish returns at once and the payload still travels the
  // serial chain only once the condition holds.
  task automatic case_custom_trigger();
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscribe("sv.t.svtrig", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svtrig");
    automatic XMsg                     m   = new();
    automatic shuttle_trigger          t   = shuttle_trigger::manual();
    automatic shuttle_publication      h;

    check(t.kind == SHUTTLE_TRIG_SV, "sv_trigger.kind");
    check(!t.fired(), "sv_trigger.not_fired_initially");
    m.addr = 32'h51;
    h      = pub.publish_serial(m, shuttle_trigger::after_custom(t));
    #(10ns);
    check(rec.blk_count == 0, "sv_trigger.not_before_fire");
    check(!h.done(), "sv_trigger.pending_before_fire");
    check(h.subscriber_count() == 1 && h.finished() == 0, "sv_trigger.snapshot_taken_at_publish");
    t.fire();
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'h51, "sv_trigger.delivered_on_fire");
    check(t.fired(), "sv_trigger.fired_flag");
    check(h.first_error() == "", "sv_trigger.no_failure");

    // Idempotent, and sticky for frames created afterwards: they never wait.
    t.fire();
    m.addr = 32'h52;
    h      = pub.publish_serial(m, shuttle_trigger::after_custom(t));
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'h52, "sv_trigger.sticky_for_later_frames");

    // A released id is data, not a hang: the frame is settled with a `<trigger>` failure and the
    // callback never runs. No suspension since the publish, so the delivery task cannot have looked
    // the id up yet. (Polled, not wait_done(): the handle's wait logs a failure at error level.)
    begin : drop_id
      automatic shuttle_trigger          dead = shuttle_trigger::manual();
      automatic shuttle_publication      hd;
      m.addr = 32'h53;
      hd     = pub.publish_serial(m, shuttle_trigger::after_custom(dead));
      dead.drop();
      for (int i = 0; i < 1000 && !hd.done(); i++) #(1ns);
      check(hd.done() && hd.finished() == 1, "sv_trigger.dropped_id_settles_the_frame");
      check(hd.first_error() != "", "sv_trigger.dropped_id_is_a_failure");
      check(rec.blk_count == 2, "sv_trigger.dropped_id_not_delivered");
    end
    sub.unsubscribe();
  endtask

  // One trigger, two frames: the condition belongs to the object, not to the frame — one fire
  // releases both. Revocation is a different state: it settles one frame without releasing the
  // other, and the shared trigger is left waiting.
  task automatic case_custom_trigger_shared();
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscribe("sv.t.svshare", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svshare");
    automatic XMsg                     a   = new();
    automatic XMsg                     b   = new();
    automatic shuttle_trigger          t   = shuttle_trigger::manual();
    automatic shuttle_publication      h1, h2;
    a.addr = 1;
    b.addr = 2;
    h1     = pub.publish_serial(a, shuttle_trigger::after_custom(t));
    h2     = pub.publish_serial(b, shuttle_trigger::after_custom(t));
    #(10ns);
    check(rec.blk_count == 0 && !h1.done() && !h2.done(), "sv_share.both_waiting");

    check(h2.revoke(), "sv_share.revoke_accepted");
    check(h2.done(), "sv_share.revoked_is_done");
    check(!h1.done(), "sv_share.revoke_does_not_fire");
    #(10ns);
    check(rec.blk_count == 0, "sv_share.revoked_not_delivered");
    check(h2.revoked() == 1 && h2.first_error() == "", "sv_share.revoked_is_not_a_failure");

    t.fire();
    h1.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 1, "sv_share.survivor_delivered");
    check(h1.finished() == 1, "sv_share.survivor_finished");
    sub.unsubscribe();
  endtask

  // Two frames on one SV-side condition, armed at different times: the kill that ends one frame's
  // wait must stay inside that invocation. A frame armed later still owes its own edges; a kill by
  // named block would reach into the sibling activation and deliver it early.
  task automatic case_custom_trigger_concurrent();
    automatic TwoEdgeTrigger           c   = new(edge_if);
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscribe("sv.t.svconc", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svconc");
    automatic XMsg                     a   = new();
    automatic XMsg                     b   = new();
    automatic shuttle_publication      h1, h2;
    edge_if.clk = 0;
    #(1ns);
    a.addr = 32'h71;
    h1     = pub.publish_serial(a, shuttle_trigger::after_custom(c));  // owes edges 1 and 2
    #(1ns);
    edge_if.clk = 1;  // edge 1: h1 is half way
    #(1ns);
    b.addr = 32'h72;
    h2     = pub.publish_serial(b, shuttle_trigger::after_custom(c));  // owes edges 2 and 3
    #(1ns);
    check(rec.blk_count == 0 && !h1.done() && !h2.done(), "sv_conc.both_waiting");

    edge_if.clk = 0;
    #(1ns);
    edge_if.clk = 1;  // edge 2: h1 releases; h2 still owes one edge
    h1.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'h71, "sv_conc.first_delivered");
    #(10ns);
    check(!h2.done() && rec.blk_count == 1, "sv_conc.sibling_still_waiting");

    edge_if.clk = 0;
    #(1ns);
    edge_if.clk = 1;  // edge 3: h2's own second edge
    h2.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'h72, "sv_conc.sibling_delivered");
    sub.unsubscribe();
  endtask

  // A design condition, evaluated on demand: publish with after_custom(c) and the frame delivers on
  // the next posedge — no watcher is armed, and nothing runs before the frame waits. fire() ends a
  // wait the edge has not ended (an early release), and the abandoned native @ leaves no waiter.
  task automatic case_custom_trigger_condition();
    automatic TestClkTrigger           c   = new(edge_if);
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscribe("sv.t.svcond", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svcond");
    automatic XMsg                     m   = new();
    automatic shuttle_publication      h;
    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'h61;
    h      = pub.publish_serial(m, shuttle_trigger::after_custom(c));
    #(10ns);
    check(rec.blk_count == 0, "sv_cond.not_before_posedge");
    edge_if.clk = 1;  // posedge → the overridden wait_ready() returns
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'h61, "sv_cond.delivered_on_posedge");
    check(!c.fired(), "sv_cond.condition_is_not_a_fire");  // released by the design, not by fire

    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'h62;
    h      = pub.publish_serial(m, shuttle_trigger::after_custom(c));
    #(10ns);
    check(!h.done() && rec.blk_count == 1, "sv_cond.waiting_on_design_again");
    c.fire();  // early release of a condition the design has not reached
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'h62, "sv_cond.fired_early");
    edge_if.clk = 1;  // the abandoned @ would have returned here: it must not deliver again
    #(10ns);
    check(rec.blk_count == 2, "sv_cond.fired_wait_was_abandoned");
    sub.unsubscribe();
  endtask

endmodule

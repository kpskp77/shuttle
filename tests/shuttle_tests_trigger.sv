// ============================================================================
// shuttle_tests_trigger.sv — deferred/ordered triggers, timeouts, edges
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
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

  // Driven by the edge-condition cases: the signal a generated watcher sees through its vif.
  shuttle_tests_edge_if edge_if();

  // ── Deferred trigger: no delivery before the condition holds, and the Publication stays incomplete ───────────────
  task automatic case_trigger();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.trig", rec);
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
  // Exercised through shuttle_c_wait_pub_ directly because shuttle_publication::wait_done() turns a
  // timeout into $error by design (this file never calls $error).
  task automatic case_wait_timeout();
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.timeout");
    automatic Rec                 rec = new();
    automatic XMsg                m   = new();
    automatic int                 st  = -1;
    automatic shuttle_subscription         sub;
    automatic shuttle_publication      h;

    sub = shuttle_subscriber #(XMsg)::sub("sv.t.timeout", rec);
    check(sub != null, "wait.timeout_subscribed");
    m.addr = 32'hA1;
    m.data = 32'hB2;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(10_000_000));  // the frame is due at 10 ns
    shuttle_c_wait_pub_(h.id(), 1_000_000, st);                            // give up after 1 ns
    check(st == SHUTTLE_WAIT_TIMEOUT, "wait.timeout_fires");
    check(!h.done(), "wait.timeout_leaves_the_frame_pending");
    shuttle_c_wait_pub_(h.id(), 0, st);                                    // no deadline: wait it out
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
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.ev", rec);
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
    automatic shuttle_subscription         sub   = shuttle_subscriber #(XMsg)::sub("sv.t.ev.trig", early);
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
    later = shuttle_subscriber #(XMsg)::sub("sv.t.ev.trig", late);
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

    // no blocking point between the publish and the fire, so the delivery process has not registered
    // its wait yet: the edge is lost (unlike a sticky event)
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

  // ── the edge watch macro: the edge expression as class code ──────────────────────────
  // The wrapper holds the vif and hands out triggers (`w.after(n)`); each trigger is a
  // shuttle_trigger, so the edge is waited on demand inside the frame's delivery process — no
  // checker process runs between frames. This is the posedge-only class
  // `shuttle_posedge_watch_class` generated in the fixtures package; case_edge_watch_polarity
  // covers the other two macros and the count.
  task automatic case_edge_watch();
    automatic TestPosClkWatch             w   = new(edge_if);
    automatic Rec                         rec = new();
    automatic shuttle_subscription             sub = shuttle_subscriber #(XMsg)::sub("sv.t.watch", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch");
    automatic XMsg                        m   = new();
    automatic shuttle_publication            h;
    m.addr = 32'hC1;
    h = pub.publish_serial(m, w.after());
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
    h = pub.publish_serial(m, w.after());  // a fresh trigger, one edge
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

  // ── Polarity: one macro per edge expression; the count is `after(n)` ───────────────────
  // `shuttle_edge_watch_class` waits for any change of the signal, the posedge/negedge macros for
  // one direction. How many edges a frame waits for is an argument of `after(n)`, so one wrapper
  // serves one-edge and two-edge frames.
  task automatic case_edge_watch_polarity();
    automatic TestAnyClkWatch             any_w = new(edge_if);
    automatic TestNegClkWatch             neg_w = new(edge_if);
    automatic Rec                         rec = new();
    automatic shuttle_subscription            sub = shuttle_subscriber #(XMsg)::sub("sv.t.watch.pol", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch.pol");
    automatic XMsg                            m = new();
    automatic shuttle_publication               h;

    edge_if.clk = 0;
    #(1ns);

    m.addr = 32'hE1;
    h = pub.publish_serial(m, any_w.after());
    #(10ns);
    edge_if.clk = 1;  // posedge is enough for the both-edge waiter
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'hE1, "edge_pol.both_on_posedge");

    m.addr = 32'hE2;
    h = pub.publish_serial(m, any_w.after());
    #(10ns);
    edge_if.clk = 0;  // and so is a negedge
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'hE2, "edge_pol.both_on_negedge");

    m.addr = 32'hE3;
    h = pub.publish_serial(m, neg_w.after());
    #(10ns);
    edge_if.clk = 1;  // a posedge is not this trigger's edge
    #(10ns);
    check(rec.blk_count == 2, "edge_pol.neg_ignores_posedge");
    edge_if.clk = 0;
    h.wait_done();
    check(rec.blk_count == 3 && rec.last.addr == 32'hE3, "edge_pol.neg_on_negedge");

    // Counted wait: the same class, constructed with a count of two.
    begin
      m.addr = 32'hE4;
      h      = pub.publish_serial(m, any_w.after(2));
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
    automatic shuttle_subscription            sub = shuttle_subscriber #(XMsg)::sub("sv.t.watch.rel", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.watch.rel");
    automatic XMsg                        m   = new();
    automatic shuttle_publication             h;
    automatic shuttle_trigger             t;
    edge_if.clk = 0;
    #(1ns);

    m.addr = 32'hD1;
    t      = w.after();  // the trigger the wrapper hands out
    h      = pub.publish_serial(m, t);
    #(10ns);
    check(!h.done() && rec.blk_count == 0, "watch_rel.waiting_on_edge");
    t.fire();
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'hD1, "watch_rel.fired_early");
    check(t.fired(), "watch_rel.sticky_after_fire");

    m.addr = 32'hD2;
    h      = pub.publish_serial(m, t);  // sticky: no wait at all
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'hD2, "watch_rel.sticky_second_frame");

    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'hD3;
    t      = w.after();  // a fresh trigger: a fresh, unfired condition
    h      = pub.publish_serial(m, t);
    #(10ns);
    check(h.revoke(), "watch_rel.revoke_accepted");
    check(h.done() && h.revoked() == 1 && h.finished() == 1, "watch_rel.revoked_is_done");
    #(10ns);
    check(rec.blk_count == 2, "watch_rel.revoked_not_delivered");
    edge_if.clk = 1;  // the abandoned wait returns here
    #(10ns);
    check(rec.blk_count == 2 && h.first_error() == "", "watch_rel.revoked_wait_is_clean");
    check(!t.fired(), "watch_rel.edge_is_not_a_fire");
    sub.unsubscribe();
  endtask

  // ── SHUTTLE_TRIG_SV: the condition lives in SV and runs only when a frame waits ─────────────
  // `new()` is the base condition: nothing but fire() releases the wait, and nothing runs until a
  // frame is actually waiting (no background process, unlike a watcher). The wait is entered in the
  // frame's own delivery process, so the publish returns at once and the payload still travels the
  // serial chain only once the condition holds.
  task automatic case_custom_trigger();
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub("sv.t.svtrig", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svtrig");
    automatic XMsg                     m   = new();
    automatic shuttle_trigger          t   = new();
    automatic shuttle_publication      h;

    check(t.kind_ == SHUTTLE_TRIG_SV, "sv_trigger.kind");
    check(!t.fired(), "sv_trigger.not_fired_initially");
    m.addr = 32'h51;
    h      = pub.publish_serial(m, t);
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
    h      = pub.publish_serial(m, t);
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'h52, "sv_trigger.sticky_for_later_frames");

    // A released id is data, not a hang: the frame is settled with a `<trigger>` failure and the
    // callback never runs. No blocking point since the publish, so the delivery task cannot have looked
    // the id up yet. (Polled, not wait_done(): the handle's wait logs a failure at error level.)
    begin : drop_id
      automatic shuttle_trigger          dead = new();
      automatic shuttle_publication      hd;
      m.addr = 32'h53;
      hd     = pub.publish_serial(m, dead);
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
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub("sv.t.svshare", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svshare");
    automatic XMsg                     a   = new();
    automatic XMsg                     b   = new();
    automatic shuttle_trigger          t   = new();
    automatic shuttle_publication      h1, h2;
    a.addr = 1;
    b.addr = 2;
    h1     = pub.publish_serial(a, t);
    h2     = pub.publish_serial(b, t);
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
  task automatic case_custom_trigger_ordered();
    automatic TestPosClkWatch          cw  = new(edge_if);
    automatic shuttle_trigger          c   = cw.after(2);
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub("sv.t.svconc", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svconc");
    automatic XMsg                     a   = new();
    automatic XMsg                     b   = new();
    automatic shuttle_publication      h1, h2;
    edge_if.clk = 0;
    #(1ns);
    a.addr = 32'h71;
    h1     = pub.publish_serial(a, c);  // owes edges 1 and 2
    #(1ns);
    edge_if.clk = 1;  // edge 1: h1 is half way
    #(1ns);
    b.addr = 32'h72;
    h2     = pub.publish_serial(b, c);  // owes edges 2 and 3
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

  // A design condition, evaluated on demand: the generated trigger is a plain shuttle_trigger, so
  // publishing it delivers on the next posedge — no watcher is armed, and nothing runs before the
  // frame waits. fire() ends a wait the edge has not ended (an early release), and the abandoned
  // native @ leaves no waiter.
  task automatic case_custom_trigger_condition();
    automatic TestPosClkWatch          w   = new(edge_if);
    automatic shuttle_trigger          c   = w.after();
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub("sv.t.svcond", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svcond");
    automatic XMsg                     m   = new();
    automatic shuttle_publication      h;
    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'h61;
    h      = pub.publish_serial(m, c);
    #(10ns);
    check(rec.blk_count == 0, "sv_cond.not_before_posedge");
    edge_if.clk = 1;  // posedge → the overridden wait_ready() returns
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'h61, "sv_cond.delivered_on_posedge");
    check(!c.fired(), "sv_cond.condition_is_not_a_fire");  // released by the design, not by fire

    edge_if.clk = 0;
    #(1ns);
    m.addr = 32'h62;
    h      = pub.publish_serial(m, c);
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

  // ── custom SV trigger clear(): re-arms a fired trigger so later frames wait again, and a
  //    cleared design condition still releases on its own wait_ready(). Built-in kinds have no
  //    release latch and clear() returns 0. ────────────────────────────────────────────────────
  task automatic case_custom_trigger_clear();
    automatic Rec                      rec = new();
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub("sv.t.svclear", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.svclear");
    automatic XMsg                     m   = new();
    automatic shuttle_trigger          t   = new();
    automatic shuttle_trigger          imm = shuttle_trigger::none();
    automatic shuttle_trigger          del = shuttle_trigger::after_delay(100_000_000);
    automatic shuttle_publication      h;
    automatic TestPosClkWatch          w   = new(edge_if);
    automatic shuttle_trigger          c;

    check(!t.clear(), "sv_clear.not_fired_returns_0");
    check(!imm.clear(), "sv_clear.none_returns_0");
    check(!del.clear(), "sv_clear.builtin_returns_0");
    m.addr = 32'h91;
    h      = pub.publish_serial(m, t);
    #(10ns);
    check(!h.done() && rec.blk_count == 0, "sv_clear.waits_before_fire");
    t.fire();
    h.wait_done();
    check(rec.blk_count == 1 && rec.last.addr == 32'h91, "sv_clear.delivered_on_fire");
    check(t.fired(), "sv_clear.fired_after_fire");
    check(t.clear(), "sv_clear.clear_returns_1_once");
    check(!t.fired(), "sv_clear.not_fired_after_clear");
    check(!t.clear(), "sv_clear.second_clear_returns_0");

    m.addr = 32'h92;
    h      = pub.publish_serial(m, t);
    #(10ns);
    check(!h.done() && rec.blk_count == 1, "sv_clear.waits_again_after_clear");
    t.fire();
    h.wait_done();
    check(rec.blk_count == 2 && rec.last.addr == 32'h92, "sv_clear.delivered_on_second_fire");

    // A cleared design-condition trigger still releases on its own wait_ready().
    edge_if.clk = 0;
    #(1ns);
    c = w.after();
    c.fire();
    check(c.clear(), "sv_clear.condition_clears");
    m.addr = 32'h93;
    h      = pub.publish_serial(m, c);
    #(10ns);
    check(!h.done() && rec.blk_count == 2, "sv_clear.condition_waits_after_clear");
    edge_if.clk = 1;
    h.wait_done();
    check(rec.blk_count == 3 && rec.last.addr == 32'h93, "sv_clear.condition_delivers_on_edge");
    sub.unsubscribe();
  endtask

endmodule

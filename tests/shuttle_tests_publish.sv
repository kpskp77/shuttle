// ============================================================================
// shuttle_tests_publish.sv — publish_now / serial / ordered / unordered, entry routing, snapshot
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_publish;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // ── Subscriber whose entry is blocking: `publish_now` should error or skip ─────────────────────
  class BlkRec implements shuttle_sink;
    int count = 0;
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      count++;
      #(1ns);
    endtask
  endclass

  // ── Blocking subscriber with a configurable delay, for quiescence tests ──
  class DelayRec implements shuttle_sink;
    int  count = 0;
    time delay_ns;
    function new(time d = 5ns);
      delay_ns = d;
    endfunction
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      count++;
      #(delay_ns);
    endtask
  endclass

  // ── Subscriber with only a nonblocking entry (shuttle_invoke_nb): `serial`/`ordered` must still deliver (via the nonblocking entry) ──
  class NbRec implements shuttle_sink_nb;
    int  count = 0;
    XMsg last;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      count++;
      last = m;
    endfunction
  endclass

  // ── `publish_now`: synchronous callback inside the publisher process, never suspends ───────────────────────────
  task automatic case_now_sync();
    automatic Rec                 rec = new();
    // `now` only delivers to nonblocking entries → register via shuttle_subscriber #(T)::sub_nb
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.now", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.now");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h101;
    m.data = 32'h202;
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null, "now_sync.handle");
    check(h.subscriber_count() == 1, "now_sync.count");
    check(h.done() != 0, "now_sync.done_on_return");  // the nonblocking part is done when it returns
    check(rec.nb_count == 1, "now_sync.nb_hit");
    check(rec.blk_count == 0, "now_sync.blocking_not_hit");
    check(rec.last.addr == 32'h101 && rec.last.data == 32'h202, "now_sync.payload");
  endtask

  // ── `publish_now`: blocking-entry subscribers → reject errors / skip skips (the default is defer) ─────
  task automatic case_now_blocking();
    automatic BlkRec              rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.nowblk", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.nowblk");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 1;
    m.data = 2;
    h = pub.publish_now(m, SHUTTLE_NOW_REJECT);
    check(h == null, "now_blk.reject_returns_null");
    check(rec.count == 0, "now_blk.no_partial_delivery");
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null, "now_blk.skip_ok");
    check(h.skipped() == 1 && h.deferred() == 0, "now_blk.skip_counted");
    check(h.done() != 0, "now_blk.skip_completes");
    check(rec.count == 0, "now_blk.skip_skips");
  endtask

  // ── `publish_now` with a mixed target set: the nonblocking entry runs inline while the
  //    blocking entry is skipped or deferred according to the policy ────────────────────────────
  task automatic case_now_mixed_policy();
    automatic NbRec               nb  = new ();
    automatic BlkRec              blk = new ();
    automatic shuttle_subscription         nsub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.now.mixed", nb);
    automatic shuttle_subscription         bsub = shuttle_subscriber #(XMsg)::sub("sv.t.now.mixed", blk);
    automatic shuttle_publisher #(XMsg)    pub  = new ("sv.t.now.mixed");
    automatic XMsg                         m    = new ();
    automatic shuttle_publication          h;
    m.addr = 1;

    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null && h.subscriber_count() == 1, "now_mixed.skip_targets");
    check(nb.count == 1 && blk.count == 0, "now_mixed.skip_only_nb_inline");
    check(h.skipped() == 1 && h.deferred() == 0, "now_mixed.skip_counts");
    check(h.done() != 0, "now_mixed.skip_done");

    h = pub.publish_now(m, SHUTTLE_NOW_DEFER);
    check(h != null && nb.count == 2, "now_mixed.defer_nb_inline");
    check(h.deferred() == 1 && h.skipped() == 0, "now_mixed.defer_counts");
    h.wait_done();
    check(blk.count == 1, "now_mixed.defer_blocking_delivered");
    check(h.done() != 0, "now_mixed.defer_done");
  endtask

  // ── `publish_serial`: background single-process, in-order callbacks, per-topic FIFO ──────────────────────────
  task automatic case_publish_serial();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.seq", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.seq");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    for (int i = 1; i <= 3; i++) begin
      m.addr = i;
      m.data = i * 16;
      h = pub.publish_serial(m);
      h.wait_done();
    end
    check(rec.blk_count == 3, "serial.all_arrived");
    // this registration declared only the blocking entry → only shuttle_invoke runs; shuttle_invoke_nb is never called
    check(rec.nb_count == 0, "serial.blocking_entry_only");
    check(rec.order.size() == 3 && rec.order[0] == 1 && rec.order[1] == 2 && rec.order[2] == 3,
          "serial.fifo");
    check(rec.seqs.size() == 3 && rec.seqs[0] < rec.seqs[1] && rec.seqs[1] < rec.seqs[2],
          "serial.seq_monotonic");
  endtask

  // ── `publish_ordered`: one process per subscriber, concurrent callbacks; complete only after all arrive ──────────────────
  task automatic case_publish_ordered();
    automatic Rec                 a   = new();
    automatic Rec                 b   = new();
    automatic shuttle_subscription         sa  = shuttle_subscriber #(XMsg)::sub("sv.t.par", a);
    automatic shuttle_subscription         sb  = shuttle_subscriber #(XMsg)::sub("sv.t.par", b);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.par");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h300;
    m.data = 32'h301;
    h = pub.publish_ordered(m);
    check(h.done() == 0, "ordered.immediate_return");  // returned immediately, not yet complete
    h.wait_done();
    check(a.blk_count == 1, "ordered.sub_a");
    check(b.blk_count == 1, "ordered.sub_b");
    check(h.done() != 0, "ordered.done_after_wait");
    check(h.first_error() == "", "ordered.no_failure");
    check(a.nb_count == 0 && b.nb_count == 0, "ordered.blocking_entry_only");
  endtask

  // ── Subscribers with a nonblocking entry: `serial`/`ordered` deliver to them in full as well (entry rule: that registration
  //    has only this one entry, and delivery uses it) ──
  task automatic case_nb_in_background();
    automatic NbRec               rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.nbbg", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.nbbg");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h55;
    m.data = 32'h66;
    h = pub.publish_serial(m);
    h.wait_done();
    check(rec.count == 1, "nb_bg.serial_hits_nonblocking_entry");
    check(h.subscriber_count() == 1, "nb_bg.counted_as_target");
    h = pub.publish_ordered(m);
    h.wait_done();
    check(rec.count == 2, "nb_bg.ordered_hits_nonblocking_entry");
  endtask

  // ── Multiple publishers on one topic: both deliver, seq is globally monotonic within the topic ─────────────
  task automatic case_multi_pub();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.multi", rec);
    automatic shuttle_publisher #(XMsg) pa  = new("sv.t.multi");
    automatic shuttle_publisher #(XMsg) pb  = new("sv.t.multi");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'hA;
    m.data = 0;
    h = pa.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null, "multi_pub.handle");
    m.addr = 32'hB;
    h = pb.publish_now(m, SHUTTLE_NOW_SKIP);
    check(rec.nb_count == 2, "multi_pub.both_delivered");
    check(rec.order.size() == 2 && rec.order[0] == 32'hA && rec.order[1] == 32'hB,
          "multi_pub.now_order");
    check(rec.seqs.size() == 2 && rec.seqs[0] < rec.seqs[1], "multi_pub.seq_global");
  endtask

  // ── Snapshot semantics of `publish_serial`: subscribers added after the publish call do not join this frame ───────────────────
  task automatic case_snapshot();
    automatic Rec                 first = new();
    automatic shuttle_subscription         s1    = shuttle_subscriber #(XMsg)::sub("sv.t.snap", first);
    automatic shuttle_publisher #(XMsg) pub   = new("sv.t.snap");
    automatic XMsg                m     = new();
    automatic shuttle_publication      h;
    automatic Rec                 late;
    automatic shuttle_subscription         s2;
    m.addr = 32'h401;
    m.data = 0;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(100_000_000));  // starts after 100ns
    late = new();
    s2   = shuttle_subscriber #(XMsg)::sub("sv.t.snap", late);  // a new subscriber registered before the trigger fires
    h.wait_done();
    check(first.blk_count == 1, "snapshot.first_received");
    check(late.blk_count == 0, "snapshot.late_sub_not_target");
  endtask

  // ── Sink with a cleanup hook: the hook releases, the callback is never consulted ─────────────
  // The hook runs in the revoking process. The callback itself may be in out-of-weave blocking — here
  // on a plain SV delay, where cancellation cannot reach it — and it returns as if nothing had happened.
  // The target is still counted revoked: the broker decides that from the frame's own state, so
  // nothing has to be declared from the sink.
  class CleanupRec implements shuttle_sink_with_cleanup;
    int     blk_count  = 0;
    int     hook_count = 0;
    XMsg    last;
    XMsg    hook_last;
    longint hook_seq = -1;

    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      blk_count++;
      last = m;
      #(10ns);  // no cooperation, no declaration: the callback simply keeps running
    endtask

    virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      hook_count++;
      hook_last = m;
      hook_seq  = meta.topic_seq;
      return 0;
    endfunction
  endclass

  // ── Revocation of a frame that has not started: no callback runs, the target is counted revoked ──
  task automatic case_revoke_queued();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.rev.queued", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.queued");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h1, h2, h3;
    m.addr = 32'h10;
    m.data = 1;
    h1 = pub.publish_serial(m);
    m.addr = 32'h20;
    h2 = pub.publish_serial(m);
    // Both frames are queued: the driver has not yielded, so no delivery process has run yet.
    check(h2.done() == 0, "rev_queued.not_started");
    check(h2.revoke() != 0, "rev_queued.accepted");
    check(h2.revoke_requested() != 0, "rev_queued.flag");
    check(h2.done() != 0, "rev_queued.terminal_at_once");
    check(h2.revoked() == 1, "rev_queued.counted_revoked");
    check(h2.first_error() == "", "rev_queued.no_failure");
    check(h2.revoke() == 0, "rev_queued.idempotent");
    h2.wait_done();
    check(h2.finished() == 1, "rev_queued.finished");
    h1.wait_done();
    check(rec.blk_count == 1 && rec.order.size() == 1 && rec.order[0] == 32'h10,
          "rev_queued.revoked_callback_never_ran");
    check(sub.received() == 1 && sub.dropped() == 1 && sub.revoked() == 1,
          "rev_queued.subscription_counters");
    // A frame announced after the revocation is delivered normally (the chain was released).
    m.addr = 32'h30;
    h3 = pub.publish_serial(m);
    h3.wait_done();
    check(rec.blk_count == 2, "rev_queued.chain_continues");
  endtask

  // ── Revocation of a frame parked at its trigger wait's blocking point: the wait is interrupted, the target is
  //    settled revoked at once, the callback never runs (not even when the delay elapses), and the
  //    pending trigger never held the topic chain ─────────────────────────────────────────
  task automatic case_revoke_trigger_pending();
    automatic Rec                 rec = new();
    automatic shuttle_subscription sub = shuttle_subscriber #(XMsg)::sub("sv.t.rev.trig", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.trig");
    automatic XMsg m = new();
    automatic shuttle_publication h, plain;
    m.addr = 32'h55;
    h = pub.publish_serial(m, shuttle_trigger::after_delay(100_000_000));  // due at 100 ns
    #(1ns);  // the delivery process has run and is parked at the trigger wait's blocking point
    check(h.done() == 0, "rev_trig.pending");
    check(h.subscriber_count() == 1, "rev_trig.counted_as_target");
    // A trigger-free frame overtakes it: the pending trigger never took the chain tail.
    m.addr = 32'h66;
    plain = pub.publish_serial(m);
    plain.wait_done();
    check(rec.blk_count == 1, "rev_trig.chain_not_held");
    check(h.revoke() != 0, "rev_trig.accepted");
    check(h.revoke_requested() != 0, "rev_trig.flag");
    check(h.done() != 0, "rev_trig.terminal_at_once");
    check(h.revoked() == 1, "rev_trig.counted_revoked");
    check(h.finished() == 1, "rev_trig.finished");
    check(h.first_error() == "", "rev_trig.no_failure");
    check(h.revoke() == 0, "rev_trig.idempotent");
    h.wait_done();
    check(rec.blk_count == 1, "rev_trig.callback_never_ran");
    // Time passes the trigger deadline: the cancelled delivery must not resurface.
    #(200ns);
    check(rec.blk_count == 1, "rev_trig.callback_never_ran_late");
    m.addr = 32'h77;
    plain = pub.publish_serial(m);
    plain.wait_done();
    check(rec.blk_count == 2, "rev_trig.chain_continues");
  endtask

  // ── Revocation of a finished frame is a no-op ─────────────────────────────────────────
  task automatic case_revoke_done();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.t.rev.done", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.done");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h77;
    h = pub.publish_serial(m);
    h.wait_done();
    check(h.done() != 0, "rev_done.completed");
    check(h.revoke() == 0, "rev_done.refused");
    check(h.revoke_requested() == 0, "rev_done.no_flag");
    check(h.revoked() == 0, "rev_done.no_revoked_count");
    check(rec.blk_count == 1, "rev_done.delivery_unchanged");
  endtask

  // ── Revocation of a running delivery: the hook runs with the same payload and metadata, the
  //    callback is not interrupted (it is in out-of-weave blocking in an SV delay) and the target is still
  //    counted revoked rather than delivered ──────────────────────────────────────────────────
  task automatic case_revoke_active();
    automatic CleanupRec              rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_with_cleanup("sv.t.rev.active", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.active");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h, later;
    m.addr = 32'hABC;
    m.data = 32'hDEF;
    h = pub.publish_serial(m);
    for (int i = 0; i < 10_000 && rec.blk_count == 0; i++) #(1ns);  // let the callback enter
    check(rec.blk_count == 1, "rev_active.callback_entered");
    check(h.done() == 0, "rev_active.still_running");
    check(h.revoke() != 0, "rev_active.accepted");
    check(rec.hook_count == 1, "rev_active.hook_ran");
    check(rec.hook_last.addr == 32'hABC && rec.hook_last.data == 32'hDEF,
          "rev_active.hook_payload");
    check(rec.hook_seq > 0, "rev_active.hook_meta");
    h.wait_done();
    check(h.revoked() == 1, "rev_active.counted_revoked");
    check(h.finished() == 1 && h.subscriber_count() == 1, "rev_active.finished");
    check(h.first_error() == "", "rev_active.no_failure");
    check(h.revoke() == 0, "rev_active.idempotent");
    // The chain was released, so a later frame still arrives.
    m.addr = 32'h123;
    later = pub.publish_serial(m);
    later.wait_done();
    check(rec.blk_count == 2, "rev_active.chain_continues");
    check(later.revoked() == 0, "rev_active.later_frame_delivered");
  endtask

  // ── a cleanup hook returning nonzero is a cleanup failure: the target settles failed,
  //    records a Failure, and is not counted revoked ─────────────────────────────────────
  class FailingCleanupRec implements shuttle_sink_with_cleanup;
    int entered    = 0;
    int hook_count = 0;
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      entered++;
      #(10ns);
    endtask
    virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
      hook_count++;
      return 7;
    endfunction
  endclass

  task automatic case_revoke_cleanup_failure();
    automatic FailingCleanupRec        rec = new();
    automatic shuttle_subscription     sub = shuttle_subscriber #(XMsg)::sub_with_cleanup("sv.t.rev.hookfail", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.hookfail");
    automatic XMsg                     m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h5;
    h = pub.publish_serial(m);
    for (int i = 0; i < 10_000 && rec.entered == 0; i++) #(1ns);
    check(rec.entered == 1, "rev_hookfail.callback_entered");
    check(h.done() == 0, "rev_hookfail.still_running");
    check(h.revoke() != 0, "rev_hookfail.accepted");
    check(rec.hook_count == 1, "rev_hookfail.hook_ran");
    for (int i = 0; i < 10_000 && h.finished() < h.subscriber_count(); i++) #(1ns);
    check(h.revoked() == 0, "rev_hookfail.not_counted_revoked");
    check(h.first_error() != "", "rev_hookfail.failure_recorded");
    check(h.finished() == h.subscriber_count(), "rev_hookfail.finished");
  endtask

  // ── revoke_topic matches the concrete topic of every in-flight frame ─────────────────────
  task automatic case_revoke_topic();
    automatic Rec                 ra = new();
    automatic Rec                 rb = new();
    automatic Rec                 rc = new();
    automatic shuttle_subscription         sa = shuttle_subscriber #(XMsg)::sub("sv.t.rev.batch.a", ra);
    automatic shuttle_subscription         sb = shuttle_subscriber #(XMsg)::sub("sv.t.rev.batch.b", rb);
    automatic shuttle_subscription         sc = shuttle_subscriber #(XMsg)::sub("sv.t.rev.other", rc);
    automatic shuttle_publisher #(XMsg) pa = new("sv.t.rev.batch.a");
    automatic shuttle_publisher #(XMsg) pb = new("sv.t.rev.batch.b");
    automatic shuttle_publisher #(XMsg) other = new("sv.t.rev.other");
    automatic XMsg                m   = new();
    automatic shuttle_publication      ha, hb, hc;
    automatic int                 n;
    m.addr = 1;
    ha = pa.publish_serial(m);
    hb = pb.publish_serial(m);
    hc = other.publish_serial(m);
    n = shuttle_revoke_topic("sv.t.rev.batch.*");
    check(n == 2, "rev_topic.both_matching");
    check(shuttle_revoke_topic("sv.t.rev.batch.*") == 0, "rev_topic.already_revoked");
    ha.wait_done();
    hb.wait_done();
    check(ha.revoked() == 1 && hb.revoked() == 1, "rev_topic.counted");
    check(ra.blk_count == 0 && rb.blk_count == 0, "rev_topic.callbacks_never_ran");
    hc.wait_done();
    check(rc.blk_count == 1 && hc.revoked() == 0, "rev_topic.other_topic_untouched");
  endtask

  // ── publish_now(defer): the handle covers both halves, so revoking it reaches the deferred
  //    background frame ─────────────────────────────────────────────────────────────────
  task automatic case_revoke_now_defer();
    automatic CleanupRec              rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_with_cleanup("sv.t.rev.now", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.now");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 32'h99;
    h = pub.publish_now(m);  // default: blocking targets deferred
    check(h != null, "rev_now.handle");
    check(h.subscriber_count() == 1, "rev_now.counted_as_target");
    check(h.deferred() == 1, "rev_now.deferred");
    check(h.revoke() != 0, "rev_now.accepted");
    h.wait_done();
    check(rec.blk_count == 0, "rev_now.deferred_callback_never_ran");
    check(rec.hook_count == 0, "rev_now.no_hook_for_a_target_that_never_started");
    check(h.revoked() == 1, "rev_now.deferred_half_merged_back");
    check(h.finished() == 1, "rev_now.finished");
  endtask

  // ── a nonblocking callback revokes the frame it is part of: publish_now tracks the frame in
  //    the broker's active set before its target loop, so a bulk revocation issued from inside a
  //    callback reaches its own frame — the revoking target settles revoked and the target
  //    behind it never runs ──────────────────────────────────────────────────────────────
  class SelfRevNbRec implements shuttle_sink_nb;
    int    count = 0;
    int    swept = -1;
    string topic;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      count++;
      swept = shuttle_revoke_topic(topic);
    endfunction
  endclass

  task automatic case_revoke_now_self();
    automatic SelfRevNbRec          ra = new();
    automatic Rec                   rb = new();
    automatic shuttle_subscription          sa, sb;
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.selfnow");
    automatic XMsg                  m   = new();
    automatic shuttle_publication       h;
    ra.topic = "sv.t.rev.selfnow";
    sa       = shuttle_subscriber #(XMsg)::sub_nb("sv.t.rev.selfnow", ra);
    sb       = shuttle_subscriber #(XMsg)::sub_nb("sv.t.rev.selfnow", rb);
    m.addr   = 32'h5A;
    h        = pub.publish_now(m);
    check(ra.swept == 1, "rev_now_self.own_frame_found");
    check(ra.count == 1, "rev_now_self.revoking_callback_ran");
    check(rb.nb_count == 0, "rev_now_self.later_target_never_ran");
    check(h.done() != 0, "rev_now_self.terminal_on_return");
    check(h.revoke_requested() != 0, "rev_now_self.flag");
    check(h.revoked() == 2, "rev_now_self.both_targets_revoked");
    check(h.finished() == h.subscriber_count(), "rev_now_self.finished");
    check(h.first_error() == "", "rev_now_self.no_failure");
    sa.unsubscribe();
    sb.unsubscribe();
  endtask

  // ── a blocking callback revokes the frame it is delivering: its own cleanup hook runs inside
  //    the revocation, the plain SV delay after it keeps running in out-of-weave blocking yet
  //    the target settles revoked all the same, and the target behind it never starts ──────
  class SelfRevCleanRec implements shuttle_sink_with_cleanup;
    int    count      = 0;
    int    hook_count = 0;
    int    swept      = -1;
    string topic;
    virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
      count++;
      swept = shuttle_revoke_topic(topic);  // the frame this callback is part of
      #(1ns);  // no cooperation needed: the target is settled revoked all the same
    endtask
    virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
      hook_count++;
      return 0;
    endfunction
  endclass

  task automatic case_revoke_self_in_callback();
    automatic SelfRevCleanRec       ra = new();
    automatic Rec                   rb = new();
    automatic shuttle_subscription          sa, sb;
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.rev.selfbg");
    automatic XMsg                  m   = new();
    automatic shuttle_publication       h, later;
    ra.topic = "sv.t.rev.selfbg";
    sa       = shuttle_subscriber #(XMsg)::sub_with_cleanup("sv.t.rev.selfbg", ra);
    sb       = shuttle_subscriber #(XMsg)::sub("sv.t.rev.selfbg", rb);
    m.addr   = 32'h33;
    h        = pub.publish_serial(m);
    h.wait_done();
    check(ra.swept == 1, "rev_selfbg.own_frame_found");
    check(ra.count == 1, "rev_selfbg.revoking_callback_ran");
    check(ra.hook_count == 1, "rev_selfbg.hook_on_its_own_target");
    check(rb.blk_count == 0, "rev_selfbg.target_behind_never_ran");
    check(h.revoke_requested() != 0, "rev_selfbg.flag");
    check(h.revoked() == 2, "rev_selfbg.both_targets_revoked");
    check(h.finished() == h.subscriber_count(), "rev_selfbg.finished");
    check(h.first_error() == "", "rev_selfbg.no_failure");
    // The cancelled delivery released the topic chain: the topic still serves later frames.
    sa.unsubscribe();
    m.addr  = 32'h44;
    later   = pub.publish_serial(m);
    later.wait_done();
    check(rb.blk_count == 1 && rb.last.addr == 32'h44, "rev_selfbg.chain_continues");
    sb.unsubscribe();
  endtask

  // ── revoke_all reaches every in-flight frame across topics ─────────────────────
  task automatic case_revoke_all();
    automatic Rec                 ra = new();
    automatic Rec                 rb = new();
    automatic shuttle_subscription         sa = shuttle_subscriber #(XMsg)::sub("sv.t.rev.all.a", ra);
    automatic shuttle_subscription         sb = shuttle_subscriber #(XMsg)::sub("sv.t.rev.all.b", rb);
    automatic shuttle_publisher #(XMsg) pa = new("sv.t.rev.all.a");
    automatic shuttle_publisher #(XMsg) pb = new("sv.t.rev.all.b");
    automatic XMsg                m   = new();
    automatic shuttle_publication      ha, hb;
    automatic int                 n;
    m.addr = 1;
    ha = pa.publish_serial(m);
    hb = pb.publish_serial(m);
    n = shuttle_revoke_all();
    check(n == 2, "rev_all.both");
    check(shuttle_revoke_all() == 0, "rev_all.already_revoked");
    ha.wait_done();
    hb.wait_done();
    check(ha.revoked() == 1 && hb.revoked() == 1, "rev_all.counted");
    check(ra.blk_count == 0 && rb.blk_count == 0, "rev_all.callbacks_never_ran");
  endtask

  // ── wait_topic: a completion barrier over the active snapshot ─────────────────
  task automatic case_wait_topic();
    automatic Rec                 ra = new();
    automatic Rec                 rb = new();
    automatic shuttle_subscription         sa = shuttle_subscriber #(XMsg)::sub("sv.t.wait.a", ra);
    automatic shuttle_subscription         sb = shuttle_subscriber #(XMsg)::sub("sv.t.wait.b", rb);
    automatic shuttle_publisher #(XMsg) pa = new("sv.t.wait.a");
    automatic shuttle_publisher #(XMsg) pb = new("sv.t.wait.b");
    automatic XMsg                m   = new();
    automatic shuttle_publication      ha, hb;
    m.addr = 1;
    ha = pa.publish_serial(m);
    hb = pb.publish_serial(m);
    shuttle_wait_topic("sv.t.wait.*");
    check(ra.blk_count == 1 && rb.blk_count == 1, "wait_topic.both_arrived");
    check(ha.done() != 0 && hb.done() != 0, "wait_topic.both_done");
    shuttle_wait_topic("sv.t.wait.none");  // empty snapshot returns immediately
    check(1, "wait_topic.empty_snapshot");
  endtask

  // ── wait_all: every active frame, across topics ───────────────────────────────
  task automatic case_wait_all();
    automatic Rec                 ra = new();
    automatic Rec                 rb = new();
    automatic shuttle_subscription         sa = shuttle_subscriber #(XMsg)::sub("sv.t.wait.all.a", ra);
    automatic shuttle_subscription         sb = shuttle_subscriber #(XMsg)::sub("sv.t.wait.all.b", rb);
    automatic shuttle_publisher #(XMsg) pa = new("sv.t.wait.all.a");
    automatic shuttle_publisher #(XMsg) pb = new("sv.t.wait.all.b");
    automatic XMsg                m   = new();
    automatic shuttle_publication      ha, hb;
    m.addr = 2;
    ha = pa.publish_serial(m);
    hb = pb.publish_serial(m);
    shuttle_wait_all();
    check(ra.blk_count == 1 && rb.blk_count == 1, "wait_all.both_arrived");
    check(ha.done() != 0 && hb.done() != 0, "wait_all.both_done");
  endtask

  // ── quiesce_topic / quiesce_all: wait until the active set is empty ──────────
  task automatic case_quiesce();
    automatic DelayRec            ra = new(5ns);
    automatic DelayRec            rb = new(20ns);
    automatic shuttle_subscription         sa = shuttle_subscriber #(XMsg)::sub("sv.q.a", ra);
    automatic shuttle_subscription         sb = shuttle_subscriber #(XMsg)::sub("sv.q.b", rb);
    automatic shuttle_publisher #(XMsg) pa = new("sv.q.a");
    automatic shuttle_publisher #(XMsg) pb = new("sv.q.b");
    automatic XMsg                m   = new();
    automatic shuttle_publication      ha, hb;
    m.addr = 7;
    ha = pa.publish_serial(m);
    fork
      begin
        #(1ns);
        hb = pb.publish_serial(m);  // published while the quiesce is waiting
      end
    join_none
    shuttle_quiesce_topic("sv.q.*");
    check(ra.count == 1 && rb.count == 1, "quiesce_topic.both_arrived");
    check(ha.done() != 0 && hb != null && hb.done() != 0, "quiesce_topic.both_done");
    shuttle_quiesce_all();
    check(1, "quiesce_all.empty");
  endtask

  // ── reply(): the responder shorthand — a frame that inherits the request's corr_id ───
  class CorrRec implements shuttle_sink_nb;
    int          count     = 0;
    int unsigned last_corr = 0;
    XMsg         last;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      XMsg m = shuttle_packer #(XMsg)::unpack(payload);
      count++;
      last      = m;
      last_corr = meta.corr_id;
    endfunction
  endclass

  task automatic case_reply();
    automatic CorrRec               rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.reply", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.reply");
    automatic XMsg                m   = new();
    automatic shuttle_meta        req = new("sv.t.reply", "XMsg", 1, 0, 42);
    automatic shuttle_publication      h;
    m.addr = 32'h1;
    h = pub.reply(m, req);
    check(h != null, "reply.handle");
    check(h.done() != 0, "reply.done_on_return");
    check(rec.count == 1, "reply.delivered_inline");
    check(rec.last_corr == 42, "reply.corr_id_inherited");
  endtask

  // ── Meta::stamp: the frame carries the simulation time at publish (femtoseconds) ───
  class TimeRec implements shuttle_sink_nb;
    int     count      = 0;
    longint last_stamp = -1;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      count++;
      last_stamp = meta.stamp;
    endfunction
  endclass

  task automatic case_stamp();
    automatic TimeRec               rec = new();
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub_nb("sv.t.stamp", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.stamp");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    #(10ns);
    m.addr = 1;
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(rec.count == 1, "stamp.delivered");
    check(rec.last_stamp == weave_now(), "stamp.matches_sim_time");
  endtask

  // ── publish_unordered: independent tasks, no chain, trigger gates each unit ──
  task automatic case_publish_unordered();
    automatic DelayRec                     rec = new(5ns);
    automatic shuttle_subscription         sub = shuttle_subscriber #(XMsg)::sub("sv.u.chain", rec);
    automatic shuttle_publisher #(XMsg) pub = new("sv.u.chain");
    automatic XMsg                m   = new();
    automatic shuttle_publication      hu, hs;
    m.addr = 1;
    hu = pub.publish_unordered(m, shuttle_trigger::after_delay(weave_ns(50)));
    hs = pub.publish_serial(m);
    hs.wait_done();
    check(hs.done() != 0, "unordered.serial_done");
    check(!hu.done(), "unordered.trigger_still_pending");
    check(rec.count == 1, "unordered.serial_delivered_first");
    hu.wait_done();
    check(hu.done() != 0 && rec.count == 2, "unordered.trigger_delivered");
  endtask

endmodule

// ============================================================================
// shuttle_tests_broker.sv — registrations, unsubscribe, retired, bind conflict, topic-name and tag spelling checks
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → shuttle_tests_fixtures.sv →
//                shuttle_tests_runner.sv → the suite modules → shuttle_tests.sv (vcs is handed the
//                list in this order by xmake.lua); shuttle_tests.sv calls the case tasks in order.
// Run: xmake run shuttle_tests_svdpi_vcs (compiled and executed by tests/run-eda.sh).
// ============================================================================

module shuttle_tests_broker;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_edge for the deferred-publish recipes
  import shuttle_tests_fixtures::*;
  import shuttle_tests_runner::*;

  // ── The entry is decided by the registration function: registering the same object twice = two subscribers = two callbacks per frame ──────
  // This is C++ subscribe(fn) + subscribe(nb(fn)): two subscribers, two different entries.
  task automatic case_dual_registration();
    automatic Rec                 rec  = new();
    automatic shuttle_subscription         st   = shuttle_subscribe   ("sv.t.dual", rec, "XMsg");  // blocking entry
    automatic shuttle_subscription         snb  = shuttle_subscribe_nb("sv.t.dual", rec, "XMsg");  // nonblocking entry
    automatic shuttle_publisher #(XMsg) pub  = new("sv.t.dual");
    automatic XMsg                m    = new();
    automatic shuttle_publication      h;
    m.addr = 32'h77;
    m.data = 32'h88;

    // `serial`: two subscribers, one call per entry
    h = pub.publish_serial(m);
    h.wait_done();
    check(h.subscriber_count() == 2, "dual_registration.counted_twice");
    check(rec.blk_count == 1, "dual_registration.blocking_entry_once");
    check(rec.nb_count == 1, "dual_registration.nonblocking_entry_once");

    // `now`: only the one with a nonblocking entry is invoked synchronously; the blocking-entry one is handled per policy
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null, "dual_registration.nonblocking_handle");
    check(h.skipped() == 1, "dual_registration.skip_counted");
    check(rec.nb_count == 2, "dual_registration.nonblocking_sync_second");
    check(rec.blk_count == 1, "dual_registration.blocking_entry_not_synced");
    h = pub.publish_now(m);                                          // default: defer
    check(h != null, "dual_registration.defer_handle");
    check(h.deferred() == 1 && h.done() == 0, "dual_registration.defer_pending");
    h.wait_done();                                                   // wait for the background chain to finish
    check(rec.blk_count == 2, "dual_registration.defer_reaches_blocking_entry");
    check(h.done() != 0, "dual_registration.defer_done_after_wait");
    st.unsubscribe();
    snb.unsubscribe();
  endtask

  // ── Unsubscribe (idempotent): nothing is received after unsubscribing ──────────────────────────────────────
  // case_retired: in-flight delivery after unsubscribing — the SV registry drops it silently, and the C++ side must record it as retired (not delivered)
  task automatic case_retired();
    automatic Rec                 a   = new();
    automatic Rec                 b   = new();
    automatic shuttle_subscription         sa  = shuttle_subscribe("sv.t.retired", a, "XMsg");
    automatic shuttle_subscription         sb  = shuttle_subscribe("sv.t.retired", b, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.retired");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 9;
    m.data = 8'h3c;
    h = pub.publish_serial(m);  // the snapshot already includes a and b; the callbacks run later, on the background chain
    sa.unsubscribe();           // unsubscribe before delivery: a's in-flight delivery will be dropped by the registry
    h.wait_done();
    check(b.blk_count == 1, "retired.others_unaffected");
    check(h.finished() == h.subscriber_count(), "retired.counted_as_terminal");
    check(h.retired() == 1, "retired.counted_as_retired");
    check(h.first_error() == "", "retired.not_an_error");
    // The handle stays queryable after unsubscribe and sees the in-flight retirement.
    check(sa.topic() == "sv.t.retired", "retired.topic_after_unsubscribe");
    check(sa.received() == 0, "retired.received_not_counted");
    check(sa.dropped() == 1, "retired.dropped_after_unsubscribe");
    check(sa.revoked() == 0, "retired.revoked_not_counted");
    check(sb.topic() == "sv.t.retired", "retired.topic_other");
    check(sb.received() == 1 && sb.dropped() == 0 && sb.revoked() == 0,
          "retired.other_counters");
  endtask

  // ── Eager concrete binding: a concrete typed SV subscription and an SV publisher's construction bind
  //    the topic immediately; a conflicting type is rejected at that point and changes no state. ──────
  task automatic case_bind_conflict();
    automatic Rec                 rec   = new();
    automatic Rec                 other = new();
    automatic shuttle_subscription         subx  = shuttle_subscribe_nb("sv.t.late", rec, "XMsg");
    automatic shuttle_subscription         suby  = shuttle_subscribe_nb("sv.t.late2", other, "YMsg");
    automatic shuttle_publisher #(XMsg) pubx  = new("sv.t.late");
    automatic shuttle_publisher #(YMsg) puby  = new("sv.t.late2");
    automatic XMsg                mx    = new();
    automatic YMsg                my    = new();
    automatic shuttle_publication      h;
    automatic int                      rc;
    mx.addr  = 5;
    mx.data  = 6;
    my.addr  = 8;
    // the concrete subscription already bound sv.t.late to XMsg: the conflicting declaration is rejected
    rc = shuttle_c_declare_topic_("sv.t.late", "YMsg");
    check(rc != 0, "bind_conflict.rejected");
    check(shuttle_c_last_error_() != "", "bind_conflict.has_error_text");
    check(rec.nb_count == 0, "bind_conflict.no_callback");
    // the failed attempt changed no state: the matching publisher still delivers
    h = pubx.publish_now(mx, SHUTTLE_NOW_SKIP);
    check(h != null, "bind_conflict.retry_ok");
    check(rec.nb_count == 1 && rec.last.addr == 32'd5, "bind_conflict.retry_delivered");
    // the reverse direction: subscriber declares YMsg, conflicting XMsg declaration is rejected
    rc = shuttle_c_declare_topic_("sv.t.late2", "XMsg");
    check(rc != 0, "bind_conflict.rejected_reverse");
    check(shuttle_c_last_error_() != "", "bind_conflict.reverse_has_error_text");
    check(other.nb_count == 0, "bind_conflict.reverse_no_callback");
    // and the matching publisher delivers
    h = puby.publish_now(my, SHUTTLE_NOW_SKIP);
    check(h != null, "bind_conflict.reverse_matching_ok");
    check(other.nb_count == 1 && other.last.addr == 32'd8,
          "bind_conflict.reverse_delivered");
  endtask

  // ── Topic names must not contain wildcards (* / > belong to subscription patterns only) ────────────────
  // Declaration and publish reject a wildcard topic through the DPI status and last_error; a wrapper's
  // construction logs an error-level line (which fails the run), so the expected rejection is checked
  // through the DPI entry directly.
  task automatic case_bad_topic();
    automatic shuttle_publisher #(XMsg) sib = new("sv.t.bad.ok");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    automatic int                      rc;
    m.addr = 1;
    m.data = 2;
    // wildcard topic: rejected, no handle, reason recorded (no phantom topic may be created, and no broadcast-like fanout)
    rc = shuttle_c_declare_topic_("sv.t.bad.*", "XMsg");
    check(rc != 0, "badtopic.no_handle");
    check(shuttle_c_last_error_() != "", "badtopic.has_error_text");
    // a legal sibling name at the same level is unaffected
    h = sib.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h != null, "badtopic.sibling_ok");
  endtask

  // ── type_tag spelling: "*" is the wildcard, an empty tag is never accepted ────────────────────
  // The tag is a required argument at every entry point, so the wildcard needs a spelling of its
  // own: "*", the subscription counterpart of C++ subscribe_bytes. An empty tag is refused at the
  // DPI boundary and nothing is registered, so "" can never silently mean "every type". Both
  // verdicts are read through the DPI entries directly: a wrapper turns a refused registration
  // into an error-level line (which fails the run), so a case that keeps going asserts on the
  // return value and shuttle_c_last_error_() instead.
  task automatic case_tag_spelling();
    automatic Rec                      rec  = new();
    automatic int                      sid  = shuttle_registry_::add_(null, rec);
    automatic shuttle_publisher #(XMsg) pubx = new("sv.t.anytag.x");
    automatic shuttle_publisher #(YMsg) puby = new("sv.t.anytag.y");
    automatic XMsg                     mx   = new();
    automatic YMsg                     my   = new();
    automatic byte                     empty_payload[];
    automatic int                      rc;
    automatic shuttle_publication      hx;
    automatic shuttle_publication      hy;

    // an empty tag: refused with the reason recorded, and no subscriber created
    rc = shuttle_c_subscribe_("sv.t.anytag.*", SHUTTLE_CAP_NONBLOCKING, "", sid, 0);
    check(rc != 0, "tagspelling.empty_rejected");
    check(shuttle_c_last_error_() != "", "tagspelling.empty_has_error_text");

    // "*" is the wildcard: one registration, two different payload types, both delivered
    rc = shuttle_c_subscribe_("sv.t.anytag.*", SHUTTLE_CAP_NONBLOCKING, "*", sid, 0);
    check(rc == 0, "tagspelling.star_accepted");
    mx.addr = 1;
    my.addr = 2;
    hx = pubx.publish_serial(mx);
    hx.wait_done();
    hy = puby.publish_serial(my);
    hy.wait_done();
    check(rec.nb_count == 2, "tagspelling.star_matches_every_type");
    shuttle_c_unsubscribe_(sid);
    shuttle_registry_::remove_(sid);

    // the publication half: a frame names one type, so neither "" nor "*" is one
    check(shuttle_c_publish_now_("sv.t.anytag.z", "", empty_payload, SHUTTLE_NOW_SKIP, 0) == 0,
          "tagspelling.empty_publication_rejected");
    check(shuttle_c_publish_now_("sv.t.anytag.z", "*", empty_payload, SHUTTLE_NOW_SKIP, 0) == 0,
          "tagspelling.star_publication_rejected");
  endtask

  // ── A cleanup hook is a registration property but only a blocking entry can carry it ──
  // A nonblocking entry has no in-weave blocking point for cancellation to land in, so
  // a cleanup hook is refused at the DPI boundary before any subscriber is registered.
  task automatic case_cleanup_capability();
    automatic Rec rec = new();
    automatic int sid = shuttle_registry_::add_(null, rec);
    automatic int rc;

    rc = shuttle_c_subscribe_("sv.t.cleanup.nb", SHUTTLE_CAP_NONBLOCKING, "XMsg", sid, 1);
    check(rc != 0, "cleanup_capability.nonblocking_rejected");
    check(shuttle_c_last_error_() != "", "cleanup_capability.nonblocking_has_error_text");
    shuttle_registry_::remove_(sid);
  endtask

  task automatic case_unsubscribe();
    automatic Rec                 rec = new();
    automatic shuttle_subscription         sub = shuttle_subscribe_nb("sv.t.unsub", rec, "XMsg");
    automatic shuttle_publisher #(XMsg) pub = new("sv.t.unsub");
    automatic XMsg                m   = new();
    automatic shuttle_publication      h;
    m.addr = 1;
    m.data = 1;
    check(sub.topic() == "sv.t.unsub", "unsub.topic");
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(rec.nb_count == 1, "unsub.before");
    check(sub.received() == 1 && sub.dropped() == 0 && sub.revoked() == 0,
          "unsub.counters_before");
    sub.unsubscribe();
    sub.unsubscribe();  // idempotent
    h = pub.publish_now(m, SHUTTLE_NOW_SKIP);
    check(h.subscriber_count() == 0 && h.done() != 0, "unsub.empty_pub_completes");
    check(rec.nb_count == 1, "unsub.after");
    check(sub.topic() == "sv.t.unsub" && sub.received() == 1 && sub.dropped() == 0 &&
          sub.revoked() == 0, "unsub.counters_after_unsubscribe");
  endtask

endmodule

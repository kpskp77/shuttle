// Trigger semantics self-checks: deferred triggers (duration / weave::Event / Pulse / all / any),
// the manual release (Gate: "the trigger, or my fire()") and waiting semantics.
//
// Semantic essentials of a Trigger:
//   · the snapshot (subscriber set + message copy) completes at publish time; the trigger only
//   decides "when callbacks start"; · subscribers receive nothing before the condition holds, and
//   the Publication stays incomplete; · Trigger::wait() runs inside the broker's dispatch task, so
//   the callback may block.

// Suite entry: void shuttle_tests_trigger() is called by tests/shuttle_tests.cpp, which owns the
// only WEAVE_TEST and the suite order; the [PASS] label is the function name.

#include <cstdint>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <weave/sv.hpp>
#include <weave/weave.hpp>

#include "../src/detail/trigger.hpp"
#include "shuttle_tests_runner.hpp"

using namespace weave::literals;
using shuttle_test::expect;
using shuttle_test::expect_eq;
using shuttle_test::report;
using shuttle_test::run_case;

// ── Message type (private to shuttle_tests_trigger): SHUTTLE_REFLECT must be used at global scope;
// the type name is the cross-language type_tag; each test file uses distinct names to avoid ODR
// conflicts.
struct TrigMsg {
  std::uint32_t v = 0;
};
SHUTTLE_REFLECT(TrigMsg, v)

void shuttle_tests_trigger() {
  // case1: after(duration) — nothing is delivered before the deadline; after it, delivery happens
  // and completion is waitable
  run_case(__func__, "case1", [] {
    shuttle::Publisher<TrigMsg> pub("trig.delay");
    std::size_t frames = 0;
    std::vector<std::uint32_t> seen;
    auto s = shuttle::subscribe<TrigMsg>("trig.delay", [&](const TrigMsg& m, const shuttle::Meta&) {
      ++frames;
      seen.push_back(m.v);
    });

    auto h = pub.publish_serial(TrigMsg{42}, shuttle::after(1_ms));
    expect_eq(static_cast<long long>(h.subscriber_count()), 1, "snapshot locked in the subscriber");
    expect(!h.wait(200_us), "not complete before the trigger");
    expect_eq(static_cast<long long>(frames), 0, "no delivery before the trigger");

    h.wait();
    expect_eq(static_cast<long long>(frames), 1, "delivered once after the trigger");
    expect_eq(static_cast<long long>(seen.at(0)), 42, "message content unchanged (snapshot)");
  });

  // case2: after(weave::Event&) — no delivery before the event is set
  run_case(__func__, "case2", [] {
    shuttle::Publisher<TrigMsg> pub("trig.event");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.event",
                                         [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });

    weave::Event ev;
    auto h = pub.publish_serial(TrigMsg{1}, shuttle::after(ev));
    expect(!h.wait(200_us), "not complete while the event is unset");
    expect_eq(static_cast<long long>(frames), 0, "no delivery while the event is unset");

    ev.set();
    h.wait();
    expect_eq(static_cast<long long>(frames), 1, "delivered after the event is set");
  });

  // case3: after_all arms every leg when the wait enters its delivery task — independent of
  // operand order; an early edge on a later leg is observed and duration legs run concurrently
  run_case(__func__, "case3", [] {
    shuttle::Publisher<TrigMsg> pub("trig.all.arm");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.all.arm",
                                         [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });

    weave::Pulse early;
    auto h = pub.publish_serial(TrigMsg{1},
                                shuttle::after_all({shuttle::after(10_us), shuttle::after(early)}));
    weave::sleep(2_us);  // delivery entered after_all: both legs are now armed
    expect_eq(static_cast<long long>(frames), 0, "held before all conditions hold");
    early.fire();  // lands while the duration leg is still pending: an edge is not a latch
    expect(!h.wait(1_us), "the duration leg still holds the frame");
    expect(h.wait(100_us), "the early edge on a later leg was not lost");
    expect_eq(static_cast<long long>(frames), 1, "delivered once both legs settled");

    auto t0 = weave::now();
    auto h2 = pub.publish_serial(
        TrigMsg{2}, shuttle::after_all({shuttle::after(10_us), shuttle::after(10_us)}));
    expect(h2.wait(15_us), "after_all duration legs run concurrently, not one after another");
    expect(weave::now() - t0 < 20_us, "combined duration is the longest leg, not their sum");
    expect_eq(static_cast<long long>(frames), 2, "second after_all frame delivered");
  });

  // case4: after_all — released only when all conditions hold
  run_case(__func__, "case4", [] {
    shuttle::Publisher<TrigMsg> pub("trig.all");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.all",
                                         [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });

    weave::Event ev;
    auto h = pub.publish_serial(TrigMsg{1},
                                shuttle::after_all({shuttle::after(200_us), shuttle::after(ev)}));
    weave::sleep(400_us);  // satisfies only the time leg
    expect_eq(static_cast<long long>(frames), 0,
              "no delivery with only part of the conditions met");
    ev.set();
    h.wait();
    expect_eq(static_cast<long long>(frames), 1, "delivered once all conditions hold");
  });

  // case5: after_any — released as soon as any condition holds; each wait starts its own race
  run_case(__func__, "case5", [] {
    shuttle::Publisher<TrigMsg> pub("trig.any");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.any",
                                         [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });

    weave::Event ev;  // never set
    auto h = pub.publish_serial(TrigMsg{1},
                                shuttle::after_any({shuttle::after(ev), shuttle::after(200_us)}));
    h.wait();
    expect_eq(static_cast<long long>(frames), 1, "released once the time leg fires first");

    weave::Pulse p1, p2;
    auto trig = shuttle::after_any({shuttle::after(p1), shuttle::after(p2)});
    auto h1 = pub.publish_serial(TrigMsg{2}, trig);
    weave::sleep(1_us);  // delivery enters after_any: both legs armed
    p1.fire();
    h1.wait();
    expect_eq(static_cast<long long>(frames), 2, "first wait released by p1");

    auto h2 = pub.publish_serial(TrigMsg{3}, trig);
    weave::sleep(1_us);  // new wait enters after_any: fresh race, both legs armed
    expect(!h2.done(), "a reused after_any does not keep an earlier winner's state");
    p2.fire();
    h2.wait();
    expect_eq(static_cast<long long>(frames), 3, "second wait released by p2, not the old winner");
  });

  // case6: under `publish_ordered` all subscribers share one trigger (the condition is awaited
  // once and releases everyone together)
  run_case(__func__, "case6", [] {
    shuttle::Publisher<TrigMsg> pub("trig.par");
    std::size_t a = 0, b = 0;
    auto sa =
        shuttle::subscribe<TrigMsg>("trig.par", [&](const TrigMsg&, const shuttle::Meta&) { ++a; });
    auto sb =
        shuttle::subscribe<TrigMsg>("trig.par", [&](const TrigMsg&, const shuttle::Meta&) { ++b; });

    weave::Event ev;
    auto h = pub.publish_ordered(TrigMsg{1}, shuttle::after(ev));
    expect_eq(static_cast<long long>(h.subscriber_count()), 2,
              "both subscribers are in the snapshot");
    expect(!h.wait(200_us), "not triggered");
    ev.set();
    h.wait();
    expect_eq(static_cast<long long>(a), 1, "subscriber A released");
    expect_eq(static_cast<long long>(b), 1, "subscriber B released");
  });

  // case7: unsubscribe during the trigger wait — unsubscribe takes effect immediately: the snapshot
  // only says "who was selected"; if the target has unsubscribed by release time it never enters
  // the callback ("in-flight frames are unaffected by unsubscribe" was the old, deprecated
  // contract: the SV sink is deleted from the registry at unsubscribe time, so both languages now
  // share "unsubscribe takes effect immediately" and such deliveries are recorded as retired).
  run_case(__func__, "case7", [] {
    shuttle::Publisher<TrigMsg> pub("trig.unsub");
    std::size_t frames = 0;
    shuttle::Publication h;
    {
      auto s = shuttle::subscribe<TrigMsg>("trig.unsub",
                                           [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });
      weave::Event ev;
      h = pub.publish_serial(TrigMsg{1}, shuttle::after(ev));
      s.unsubscribe();  // the frame is snapshotted, but the target has unsubscribed
      ev.set();
      h.wait();
    }
    expect_eq(static_cast<long long>(frames), 0,
              "an in-flight frame released after unsubscribing never enters the callback");
    expect_eq(static_cast<long long>(h.retired()), 1,
              "that target is recorded as retired (not delivered)");
    expect(h.done(), "still reaches a terminal state");
    pub.publish_serial(TrigMsg{2}).wait();
    expect_eq(static_cast<long long>(frames), 0, "no new frames after unsubscribing");
  });

  // case8: a pending trigger does not hold the topic's serial chain — a deferred frame joins the
  // chain only when its trigger fires, so a later trigger-free frame is not blocked behind it
  run_case(__func__, "case8", [] {
    shuttle::Publisher<TrigMsg> pub("trig.chain");
    weave::Event ev;  // deliberately left unset while the second frame is published
    std::string order;
    auto s = shuttle::subscribe<TrigMsg>("trig.chain", [&](const TrigMsg& m, const shuttle::Meta&) {
      order += std::to_string(m.v);
    });

    auto deferred = pub.publish_serial(TrigMsg{1}, shuttle::after(ev));
    auto plain = pub.publish_serial(TrigMsg{2});

    expect(plain.wait(200_us), "a trigger-free frame is not held back by a pending trigger");
    expect_eq(static_cast<long long>(order.size()), 1, "only the trigger-free frame was delivered");
    expect(order == "2", "the trigger-free frame overtakes the deferred one");
    expect(!deferred.done(), "the deferred frame is still waiting for its trigger");

    ev.set();
    expect(deferred.wait(200_us), "the deferred frame delivers once its trigger fires");
    expect(order == "21", "the deferred frame delivers once its trigger fires (ready order)");
    expect(deferred.done(), "the deferred frame reaches a terminal state");
  });

  // case9: a trigger may be satisfied by the callback of a frame published later on the same topic
  // — this is the deadlock case that reserving the chain tail at publish time used to create
  run_case(__func__, "case9", [] {
    shuttle::Publisher<TrigMsg> pub("trig.feed");
    weave::Event gate;
    std::string order;
    auto s = shuttle::subscribe<TrigMsg>("trig.feed", [&](const TrigMsg& m, const shuttle::Meta&) {
      order += std::to_string(m.v);
      if (m.v == 2) gate.set();  // the later frame's callback releases the earlier frame
    });

    auto first = pub.publish_serial(TrigMsg{1}, shuttle::after(gate));
    auto second = pub.publish_serial(TrigMsg{2});
    // Timed waits: with a pending trigger holding the chain this case would hang forever instead of
    // failing, which is exactly the failure mode being guarded against.
    expect(second.wait(200_us), "the later frame runs first");
    expect(first.wait(200_us),
           "the gate set by the later frame's callback releases the earlier one");
    expect(order == "21", "the later frame runs first and releases the earlier one");
    expect(first.done() && second.done(), "both frames reach a terminal state");
    expect(first.failures().empty() && second.failures().empty(), "no failures");
  });

  // case10: a pending trigger does not hold the subscriber's ordered chain either — the deferred
  // frame joins its own per-(topic, subscriber) chain only when its trigger fires, so a later
  // trigger-free frame of the same subscriber is not blocked behind it
  run_case(__func__, "case10", [] {
    shuttle::Publisher<TrigMsg> pub("trig.par.chain");
    weave::Event ev;  // deliberately left unset while the second frame is published
    std::string a_order;
    std::string b_order;
    auto sa = shuttle::subscribe<TrigMsg>(
        "trig.par.chain",
        [&](const TrigMsg& m, const shuttle::Meta&) { a_order += std::to_string(m.v); });
    auto sb = shuttle::subscribe<TrigMsg>(
        "trig.par.chain",
        [&](const TrigMsg& m, const shuttle::Meta&) { b_order += std::to_string(m.v); });

    auto deferred = pub.publish_ordered(TrigMsg{1}, shuttle::after(ev));
    auto plain = pub.publish_ordered(TrigMsg{2});
    expect(plain.wait(200_us), "a trigger-free frame is not held back by a pending trigger");
    expect(a_order == "2" && b_order == "2", "only the trigger-free frame was delivered");
    expect(!deferred.done(), "the deferred frame is still waiting for its trigger");

    ev.set();
    expect(deferred.wait(200_us), "the deferred frame delivers once its trigger fires");
    expect(a_order == "21" && b_order == "21",
           "the deferred frame joins each subscriber's chain at trigger time");
    expect(deferred.done() && plain.done(), "both frames reach a terminal state");
  });

  // case11: unsubscribing during a deferred ordered wait — the retired target skips the chain
  // handoff (no stale chain entry) and the surviving subscriber is unaffected
  run_case(__func__, "case11", [] {
    shuttle::Publisher<TrigMsg> pub("trig.par.unsub");
    weave::Event ev;
    std::size_t gone = 0;
    std::size_t left = 0;
    shuttle::Publication h;
    {
      auto s = shuttle::subscribe<TrigMsg>("trig.par.unsub",
                                           [&](const TrigMsg&, const shuttle::Meta&) { ++gone; });
      auto keep = shuttle::subscribe<TrigMsg>(
          "trig.par.unsub", [&](const TrigMsg&, const shuttle::Meta&) { ++left; });
      h = pub.publish_ordered(TrigMsg{1}, shuttle::after(ev));
      s.unsubscribe();  // the frame is snapshotted, but this target has unsubscribed
      ev.set();
      h.wait();
      expect_eq(static_cast<long long>(gone), 0,
                "an unsubscribed ordered target never enters its callback");
      expect_eq(static_cast<long long>(left), 1, "the surviving subscriber receives");
      expect_eq(static_cast<long long>(h.retired()), 1, "the retired target is counted");
      expect(h.done(), "still reaches a terminal state");
      pub.publish_ordered(TrigMsg{2}).wait();
      expect_eq(static_cast<long long>(left), 2, "later frames still reach the survivor");
    }
    expect_eq(static_cast<long long>(gone), 0, "no phantom deliveries");
  });

  // case12: after(weave::Pulse&) — same edge contract as after(Event) but *not* sticky: a fire()
  // that lands before the delivery process registered its wait is lost, so the frame stays pending
  // until the next fire()
  run_case(__func__, "case12", [] {
    shuttle::Publisher<TrigMsg> pub("trig.pulse");
    weave::Pulse pulse;
    std::uint32_t seen = 0;
    int hits = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.pulse", [&](const TrigMsg& m, const shuttle::Meta&) {
      seen = m.v;
      ++hits;
    });

    auto early = pub.publish_serial(TrigMsg{11}, shuttle::after(pulse));
    pulse.fire();  // no waiter registered yet at publish time -> lost
    weave::sleep(20_us);
    expect_eq(static_cast<long long>(seen), 0,
              "a pulse fired before the wait is lost, not latched");
    expect(!early.done(), "the frame is still pending after the lost edge");

    pulse.fire();
    expect(early.wait(200_us), "the next fire releases the pending frame");
    expect_eq(static_cast<long long>(seen), 11, "payload delivered after the second edge");
    expect_eq(static_cast<long long>(hits), 1, "one delivery, no duplicate");
  });

  // case13: after(weave::sv::Edge&) — a named edge, i.e. the same object the SV side reaches as
  // `weave_edge`. Named by string only: the Edge constructor find-or-inserts into weave's own
  // table, so no id crosses the DPI boundary. Works under either weave backend as long as someone
  // fires it (here C++ does), and it composes with the other factories (after_all with a duration).
  run_case(__func__, "case13", [] {
    shuttle::Publisher<TrigMsg> pub("trig.edge");
    weave::sv::Edge edge("trig.edge.sync");
    std::uint32_t seen = 0;
    auto s = shuttle::subscribe<TrigMsg>(
        "trig.edge", [&](const TrigMsg& m, const shuttle::Meta&) { seen = m.v; });

    auto h = pub.publish_serial(TrigMsg{7}, shuttle::after(edge));
    weave::sleep(20_us);
    expect_eq(static_cast<long long>(seen), 0, "nothing is delivered before the edge fires");
    expect(!h.done(), "the frame is pending while the edge is quiet");

    edge.fire();
    expect(h.wait(200_us), "firing the named edge releases the frame");
    expect_eq(static_cast<long long>(seen), 7, "the edge-triggered frame delivers its payload");

    // composition: after_all(edge, duration) needs both legs
    auto both = pub.publish_serial(
        TrigMsg{9}, shuttle::after_all({shuttle::after(edge), shuttle::after(5_us)}));
    weave::sleep(1_us);  // let the delivery process register its wait (an edge is not a latch)
    edge.fire();
    expect_eq(static_cast<long long>(seen), 7, "the duration leg still holds the frame back");
    expect(both.wait(200_us), "both legs satisfied by now");
    expect_eq(static_cast<long long>(seen), 9, "composed trigger delivers");
  });

  // case14: Gate — fire() releases a frame whose condition has not been reached; the release is
  // sticky (a later frame starts at once) and idempotent (a second fire() is a no-op)
  run_case(__func__, "case14", [] {
    shuttle::Publisher<TrigMsg> pub("trig.gate.fire");
    std::uint32_t seen = 0;
    auto s = shuttle::subscribe<TrigMsg>(
        "trig.gate.fire", [&](const TrigMsg& m, const shuttle::Meta&) { seen = m.v; });

    shuttle::Gate gate(shuttle::after(10_ms));
    expect(!gate.immediate(), "a gated trigger is not immediate");
    expect(!gate.fired(), "a fresh gate has not been fired");

    auto h = pub.publish_serial(TrigMsg{1}, gate.trigger());
    weave::sleep(20_us);
    expect_eq(static_cast<long long>(seen), 0, "the condition still holds the frame back");
    expect(!h.done(), "the frame is pending before the fire");

    expect(gate.fire(), "the first fire() sets the latch");
    expect(h.wait(200_us), "the fire releases the frame without the condition");
    expect_eq(static_cast<long long>(seen), 1, "a released frame is delivered normally");
    expect(gate.fired(), "the gate reports the release");
    expect(!gate.fire(), "fire() is idempotent");

    auto h2 = pub.publish_serial(TrigMsg{2}, gate.trigger());
    expect(h2.wait(200_us), "a later frame on a fired gate starts at once");
    expect_eq(static_cast<long long>(seen), 2, "the later frame delivers its own payload");

    shuttle::Gate instant;
    expect(instant.immediate(), "a default gate is immediate (no latch, nothing to wait for)");
    expect(!instant.fire(), "an immediate gate has nothing to fire");
    s.unsubscribe();
  });

  // case15: Gate — the condition may win: the frame is delivered by the trigger, and a fire() after
  // the fact only sets a latch nothing is waiting on
  run_case(__func__, "case15", [] {
    shuttle::Publisher<TrigMsg> pub("trig.gate.cond");
    std::uint32_t seen = 0;
    auto s = shuttle::subscribe<TrigMsg>(
        "trig.gate.cond", [&](const TrigMsg& m, const shuttle::Meta&) { seen = m.v; });

    shuttle::Gate gate(shuttle::after(2_us));
    auto h = pub.publish_serial(TrigMsg{5}, gate.trigger());
    expect(h.wait(500_us), "the condition releases the frame on its own");
    expect_eq(static_cast<long long>(seen), 5, "delivered by the trigger, not by fire()");
    expect(!gate.fired(), "no fire() happened");

    gate.fire();  // late: nothing is pending any more
    expect(gate.fired(), "a late fire() still reports the latch");
    auto h2 = pub.publish_serial(TrigMsg{6}, gate.trigger());
    expect(h2.wait(200_us), "a later frame is released at once");
    expect_eq(static_cast<long long>(seen), 6, "the later frame delivers");
    s.unsubscribe();
  });

  // case16: Gate — revoking the frame is not a fire: the frame settles revoked and is never
  // delivered, and firing afterwards cannot reopen a settled frame
  run_case(__func__, "case16", [] {
    shuttle::Publisher<TrigMsg> pub("trig.gate.revoke");
    std::uint32_t seen = 0;
    auto s = shuttle::subscribe<TrigMsg>(
        "trig.gate.revoke", [&](const TrigMsg& m, const shuttle::Meta&) { seen = m.v; });

    shuttle::Gate gate(shuttle::after(10_ms));
    auto h = pub.publish_serial(TrigMsg{7}, gate.trigger());
    weave::sleep(20_us);
    expect(h.revoke(), "a pending gated frame is revocable");
    expect(h.wait(200_us), "revocation settles the frame at once");
    expect_eq(static_cast<long long>(h.revoked()), 1, "the target is counted revoked");
    expect_eq(static_cast<long long>(seen), 0, "a revoked frame is never delivered");
    expect(!gate.fired(), "revocation is not a fire");

    expect(gate.fire(), "the gate can still be fired afterwards");
    expect_eq(static_cast<long long>(seen), 0, "the settled frame stays undelivered");
    expect_eq(static_cast<long long>(h.revoked()), 1, "and stays revoked");

    auto h2 = pub.publish_serial(TrigMsg{8}, gate.trigger());
    expect(h2.wait(200_us), "the gate still releases later frames");
    expect_eq(static_cast<long long>(seen), 8, "the later frame delivers");
    s.unsubscribe();
  });

  // case17: Gate under publish_ordered — the release is broadcast (one fire releases every
  // target), and a Gate is a handle over shared state (copies share the latch)
  run_case(__func__, "case17", [] {
    shuttle::Publisher<TrigMsg> pub("trig.gate.par");
    std::size_t a = 0, b = 0;
    auto sa = shuttle::subscribe<TrigMsg>("trig.gate.par",
                                          [&](const TrigMsg&, const shuttle::Meta&) { ++a; });
    auto sb = shuttle::subscribe<TrigMsg>("trig.gate.par",
                                          [&](const TrigMsg&, const shuttle::Meta&) { ++b; });

    shuttle::Gate gate(shuttle::after(10_ms));
    shuttle::Gate copy = gate;  // copies share the latch
    auto h = pub.publish_ordered(TrigMsg{9}, copy.trigger());
    expect_eq(static_cast<long long>(h.subscriber_count()), 2,
              "both subscribers are in the snapshot");
    expect(!h.wait(50_us), "neither target starts before the fire");

    expect(gate.fire(), "the original handle fires the shared latch");
    expect(h.wait(200_us), "both targets are released");
    expect(copy.fired(), "the copy observes the release");
    expect_eq(static_cast<long long>(a), 1, "subscriber A released");
    expect_eq(static_cast<long long>(b), 1, "subscriber B released");
    sa.unsubscribe();
    sb.unsubscribe();
  });

  // case18: after_any — only a successful leg releases the wait. A failed leg's error is held
  // back while another leg can still succeed; every leg failing releases the wait as a failure
  // and propagates the first error.
  run_case(__func__, "case18", [] {
    shuttle::Publisher<TrigMsg> pub("trig.any.fail");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<TrigMsg>("trig.any.fail",
                                         [&](const TrigMsg&, const shuttle::Meta&) { ++frames; });
    auto failing = [](const char* why) {
      return shuttle::detail::TriggerAccess::from_fn([why]() { throw std::runtime_error(why); });
    };

    weave::Event ev;
    auto mixed = shuttle::after_any({failing("first leg failed"), shuttle::after(ev)});
    auto h = pub.publish_serial(TrigMsg{1}, mixed);
    expect(!h.wait(2_us), "a failed leg does not release after_any");
    expect_eq(static_cast<long long>(frames), 0, "no delivery while only a failure has settled");
    ev.set();
    expect(h.wait(100_us), "a later successful leg releases the wait");
    expect_eq(static_cast<long long>(frames), 1, "the frame delivers after the success");
    expect(h.failures().empty(), "the failed leg does not become a delivery failure");

    auto doomed = shuttle::after_any({failing("first leg failed"), failing("second leg failed")});
    auto h2 = pub.publish_serial(TrigMsg{2}, doomed);
    expect(h2.wait(100_us), "all legs failed settles the wait");
    expect(h2.done(), "a trigger failure completes the frame");
    expect_eq(static_cast<long long>(frames), 1, "no delivery when every leg fails");
    bool threw = false;
    std::string what;
    try {
      h2.result();
    } catch (const std::exception& e) {
      threw = true;
      what = e.what();
    }
    expect(threw, "the all-failed wait propagates a failure through result()");
    expect(what.find("first leg failed") != std::string::npos,
           "the first leg failure is the one reported");
    s.unsubscribe();
  });

  // case19: Gate::clear() re-arms the latch — a cleared gate is not fired, later frames wait for
  // the condition or a new fire(), and copies share the reset; an immediate gate has nothing to
  // clear
  run_case(__func__, "case19", [] {
    shuttle::Publisher<TrigMsg> pub("trig.gate.clear");
    std::uint32_t seen = 0;
    auto s = shuttle::subscribe<TrigMsg>(
        "trig.gate.clear", [&](const TrigMsg& m, const shuttle::Meta&) { seen = m.v; });

    shuttle::Gate gate(shuttle::after(10_ms));
    expect(!gate.clear(), "an unfired gate has nothing to clear");
    auto h = pub.publish_serial(TrigMsg{1}, gate.trigger());
    expect(gate.fire(), "the first fire() sets the latch");
    expect(h.wait(200_us), "the fire releases the frame");
    expect(gate.clear(), "clear() re-arms the fired gate");
    expect(!gate.clear(), "a second clear() has no state to change");
    expect(!gate.fired(), "a cleared gate is not fired");

    shuttle::Gate copy = gate;
    auto h2 = pub.publish_serial(TrigMsg{2}, gate.trigger());
    expect(!h2.wait(50_us), "a cleared gate holds later frames again");
    expect(!copy.fired(), "the copy sees the cleared state");
    expect(copy.fire(), "the copy fires the shared latch");
    expect(h2.wait(200_us), "the copy's fire releases the frame");
    expect_eq(static_cast<long long>(seen), 2, "the later frame delivers its own payload");

    expect(copy.clear(), "the copy clears the shared gate");
    expect(!gate.fired(), "the original sees the cleared state");
    auto h3 = pub.publish_serial(TrigMsg{3}, copy.trigger());
    expect(!h3.wait(50_us), "the shared gate is re-armed for either copy");
    expect(gate.fire(), "the original fires the shared latch");
    expect(h3.wait(200_us), "the original's fire releases the frame");
    expect_eq(static_cast<long long>(seen), 3, "the third frame delivers");

    shuttle::Gate instant;
    expect(!instant.clear(), "an immediate gate has nothing to clear");
    s.unsubscribe();
  });

  report(__func__);
}
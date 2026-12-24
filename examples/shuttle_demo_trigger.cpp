// Deferred trigger (Trigger) demo.
//
// All four publish flavors copy the message and lock in the subscriber set at
// the moment of the call (snapshot semantics); a Trigger only decides *when*
// the background callback process of `serial`/`ordered`/`unordered` *starts*:
//   after(weave::Event&)    — start when the event is set
//   after(weave::Pulse&)    — start when the pulse fires (edge-only, lost if it fires first)
//   after(weave::sv::Edge&) — start when the named cross-language edge fires
//   after(weave::duration)  — start after a simulation delay
//   after(weave::Task&)     — start once the given task reaches a terminal state
//   (failure/cancellation included) after_all / after_any   — combine multiple triggers
//   shuttle::Gate           — "the trigger, or my fire()": a manual release raced with a trigger
//                             (a latch, so a fire() that lands early is not lost)
// Waiting for completion (wait/result) is orthogonal to triggers: the handle
// becomes done only after all callbacks finish.
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_<subject>.sv):
// exposes void shuttle_demo_<subject>(), called in order by examples/shuttle_demo.cpp.

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave::literals;

struct Alarm {
  std::uint32_t code;
};
SHUTTLE_REFLECT(Alarm, code)

void shuttle_demo_trigger() {
  shuttle::Publisher<Alarm, shuttle::Codec<Alarm>> pub("soc.alarm");

  int received = 0;
  auto sub = shuttle::subscribe<Alarm, shuttle::Codec<Alarm>>("soc.alarm", [&](const Alarm& a, const shuttle::Meta&) {
    std::printf("[alarm] code=%u\n", a.code);
    ++received;
  });

  // ── Simulation-delay trigger: the callback process starts only after 100ns ──
  auto h1 = pub.publish_serial(Alarm{1}, shuttle::after(100_ns));

  // ── Event trigger: starts when the weave::Event is set (C++-only: no SV counterpart, since an
  //    event id is never handed across the DPI boundary — SV arms a weave_edge instead) ────────
  weave::Event ev;
  auto h2 = pub.publish_ordered(Alarm{2}, shuttle::after(ev));
  if (h2.done())
    throw std::logic_error("shuttle_demo_trigger: must not complete before the event fires");
  ev.set();

  // ── Task-following trigger: starts once the worker reaches a terminal state
  // (success/failure/cancel all count as done) ────────
  auto worker = weave::create_task("worker", [] { weave::sleep(50_ns); });
  auto h3 = pub.publish_serial(Alarm{3}, shuttle::after(worker));

  // ── Combined trigger: starts only after both events are set ───────────
  weave::Event a, b;
  auto h4 =
      pub.publish_ordered(Alarm{4}, shuttle::after_all({shuttle::after(a), shuttle::after(b)}));
  a.set();
  b.set();

  // ── Unordered: each target waits for the trigger on its own independent task,
  //    with no chain shared with serial/ordered publishes ───────────────
  auto hu = pub.publish_unordered(Alarm{10}, shuttle::after(20_ns));
  hu.result();

  // ── Pulse trigger: the edge-only sibling of Event — a fire() that lands before the
  //    waiter is armed is lost, so this models an SV `-> ev` exactly (see weave/event.hpp). ──
  weave::Pulse pulse;
  auto hp = pub.publish_serial(Alarm{5}, shuttle::after(pulse));
  pulse.fire();         // no waiter armed yet (publish_serial has not yielded) -> lost
  weave::sleep(10_us);  // the delivery process now registers its wait
  pulse.fire();         // this edge releases the frame

  // ── Named cross-language edge: bound by name to a weave_edge on the SV side; both languages
  //    fire and wait on the same edge. An edge is not a latch either — arm first, then fire. ──
  weave::sv::Edge edge("soc.alarm.edge");
  auto he = pub.publish_serial(Alarm{6}, shuttle::after(edge));
  weave::sleep(10_us);  // let the delivery process register its wait
  edge.fire();

  // ── after_any: the first sub-trigger to settle releases the frame. The racing tasks are
  //    spawned at the call site, so this must run in a task context (not an nb callback). ──
  weave::Event first, second;
  auto ha = pub.publish_serial(Alarm{7},
                               shuttle::after_any({shuttle::after(first), shuttle::after(second)}));
  second.set();  // only one of the two needs to fire

  // ── Gate: a manual release racing the condition. The release half is a weave::Event latch, so
  //    unlike the Pulse above a fire() that lands before the waiter is armed is not lost — and it
  //    stays fired, so a later frame on the same gate starts without waiting at all. ─────────────
  shuttle::Gate gate(shuttle::after(1_ms));
  auto hg = pub.publish_serial(Alarm{8}, gate.trigger());
  if (hg.done()) throw std::logic_error("shuttle_demo_trigger: the gate must hold the frame back");
  gate.fire();  // the condition (1ms) has not been reached: the release starts the frame
  auto hg2 = pub.publish_serial(Alarm{9}, gate.trigger());  // sticky: starts at once

  // Unified wrap-up: result() = wait + rethrow the first failure; failures() gives all details.
  h1.result();
  h2.result();
  h3.result();
  h4.result();
  hp.result();
  he.result();
  ha.result();
  hg.result();
  hg2.result();
  if (received != 10) throw std::logic_error("shuttle_demo_trigger: callback count mismatch");
}

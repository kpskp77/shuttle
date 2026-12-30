// Batch waits and quiescence: wait for a snapshot of active frames, or for
// every matching frame to quiesce.
//
// wait_topic / wait_all take a snapshot of active publications at the call and
// wait only for that snapshot. The counted form returns the snapshot size; the
// timed form returns false when the deadline expires first. quiesce_topic /
// quiesce_all keep taking fresh snapshots until a pass sees no matching frame,
// so frames published while the call is parked are included.
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_waits.sv):
// exposes void shuttle_demo_waits().

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <weave/weave.hpp>

using namespace weave::literals;

struct WaitSample {
  std::uint32_t value = 0;
};
SHUTTLE_REFLECT(WaitSample, value)

void shuttle_demo_waits() {
  shuttle::Publisher<WaitSample, shuttle::Codec<WaitSample>> pub("wait.demo");
  int delivered = 0;

  // A slow blocking callback keeps the publication active long enough to observe
  // the wait and timeout paths.
  auto sub = shuttle::subscribe<WaitSample, shuttle::Codec<WaitSample>>(
      "wait.demo", [&](const WaitSample&, const shuttle::Meta&) {
        weave::sleep(50_us);
        ++delivered;
      });

  // ── Snapshot wait ──────────────────────────────────────────────────────
  auto first = pub.publish_serial(WaitSample{1});
  const std::size_t active = shuttle::wait_topic("wait.demo");
  if (active != 1 || !first.done() || delivered != 1)
    throw std::logic_error("shuttle_demo_waits: wait_topic did not wait for the snapshot");

  // An empty snapshot returns immediately without waiting.
  if (shuttle::wait_topic("wait.demo.none") != 0)
    throw std::logic_error("shuttle_demo_waits: an empty snapshot must count zero");

  // ── Timed waits ────────────────────────────────────────────────────────
  // The callback sleeps 50us, so a 1ns deadline expires first.
  auto slow = pub.publish_serial(WaitSample{2});
  if (shuttle::wait_topic("wait.demo", 1_ns))
    throw std::logic_error("shuttle_demo_waits: a 1ns wait cannot finish a 50us callback");
  slow.wait();

  // A 1ms deadline comfortably covers a delayed frame plus the callback.
  auto delayed = pub.publish_serial(WaitSample{3}, shuttle::after(10_us));
  if (!shuttle::wait_topic("wait.demo", 1_ms) || !delayed.done())
    throw std::logic_error("shuttle_demo_waits: timed wait did not observe completion");

  // wait_all is the process-wide form; it waits the same snapshot semantics.
  auto all = pub.publish_serial(WaitSample{4});
  shuttle::wait_all();
  if (!all.done())
    throw std::logic_error("shuttle_demo_waits: wait_all did not wait for the active frame");

  // ── Quiescence ─────────────────────────────────────────────────────────
  // The first timed quiesce expires while the callback is still sleeping; the
  // second waits until a fresh snapshot is empty.
  auto quiet = pub.publish_serial(WaitSample{5});
  if (shuttle::quiesce_topic("wait.demo", 1_ns))
    throw std::logic_error("shuttle_demo_waits: quiesce timed out early");
  if (!shuttle::quiesce_topic("wait.demo", 1_ms) || !quiet.done())
    throw std::logic_error("shuttle_demo_waits: quiesce did not wait until the topic was empty");
  if (delivered != 5) throw std::logic_error("shuttle_demo_waits: callback count mismatch");
  (void)sub;
  std::printf("[waits] snapshot wait, timed wait and quiescence completed\n");
}

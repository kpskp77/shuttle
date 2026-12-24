// Revocation demo: stop a frame while it is still in flight, run a cleanup hook for a target that
// already entered its callback, and revoke whole sets of in-flight frames by pattern or globally.
//
// Three public surfaces, all of the "this frame is no longer wanted" family:
//   · Publication::revoke()          — one frame, from the handle publish_serial returned;
//   · subscribe()       — the blocking overload with on_cleanup; the broker runs the hook
//                                      synchronously inside the revoking process, before the
//                                      callback is cancelled at its next in-weave blocking point;
//   · shuttle::revoke_topic(pattern) / shuttle::revoke_all()
//                                    — batch forms over the *in-flight* set (never future frames
//                                      or topic sequences), returning how many
//                                      frames this call newly revoked (0 on a repeat).
// Revocation is not a delivery path: a revoked target settles `revoked` (counted in finished()),
// produces no Failure, and its callback never gets to finish — CancelledError is injected at the
// first in-weave blocking point it reaches after the decision.
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_revoke.sv):
// exposes void shuttle_demo_revoke(), called in order by examples/shuttle_demo.cpp.

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

using namespace weave::literals;

struct RevJob {
  std::uint32_t id = 0;
};
SHUTTLE_REFLECT(RevJob, id)

void shuttle_demo_revoke() {
  // ── One frame: revoke() + subscribe with a cleanup hook ──
  // The callback blocks on a weave::Event (a real in-weave blocking point, so the cancellation
  // is injected there). The cleanup hook runs synchronously inside revoke(), with
  // the exact payload and metadata the callback got; then the unit is cancelled.
  {
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    int completed = 0;
    int hook_calls = 0;
    std::uint32_t hook_id = 0;
    auto sub = shuttle::subscribe<RevJob, shuttle::Codec<RevJob>>(
        "rev.job",
        [&](const RevJob&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
          ++completed;
        },
        [&](const RevJob& j, const shuttle::Meta&) {
          ++hook_calls;
          hook_id = j.id;
        });
    shuttle::Publisher<RevJob, shuttle::Codec<RevJob>> pub("rev.job");
    auto h = pub.publish_serial(RevJob{7});
    while (!entered)
      weave::sleep(1_us);  // the callback is now parked at the blocking point in gate.wait()

    if (!h.revoke())
      throw std::logic_error("shuttle_demo_revoke: an in-flight frame must be revocable");
    if (hook_calls != 1 || hook_id != 7)
      throw std::logic_error(
          "shuttle_demo_revoke: the cleanup hook must run synchronously "
          "inside revoke() with the frame's payload");
    h.wait();
    if (cancelled != 1 || completed != 0)
      throw std::logic_error("shuttle_demo_revoke: the callback must be cancelled, not finish");
    if (h.revoked() != 1 || !h.revoke_requested())
      throw std::logic_error("shuttle_demo_revoke: the target must settle revoked");
    if (!h.failures().empty())
      throw std::logic_error("shuttle_demo_revoke: revocation leaves no Failure behind");
    std::printf("[revoke] one frame: hook ran, target settled revoked, no failure\n");
  }

  // ── Batch forms: revoke_topic(pattern) then revoke_all() ─────────────
  // Both match the concrete topic name of in-flight frames only. The first call
  // sweeps the frames under one prefix; the second sweeps what is left.
  {
    shuttle::Publisher<RevJob, shuttle::Codec<RevJob>> pub_a("rev.batch.alpha");
    shuttle::Publisher<RevJob, shuttle::Codec<RevJob>> pub_b("rev.batch.beta");
    shuttle::Publisher<RevJob, shuttle::Codec<RevJob>> pub_c("rev.other");
    weave::Event gate;
    int entered = 0;
    auto blocker = [&](const RevJob&, const shuttle::Meta&) {
      ++entered;
      gate.wait();
    };
    auto sa = shuttle::subscribe<RevJob, shuttle::Codec<RevJob>>("rev.batch.alpha", blocker);
    auto sb = shuttle::subscribe<RevJob, shuttle::Codec<RevJob>>("rev.batch.beta", blocker);
    auto sc = shuttle::subscribe<RevJob, shuttle::Codec<RevJob>>("rev.other", blocker);
    auto ha = pub_a.publish_serial(RevJob{1});
    auto hb = pub_b.publish_serial(RevJob{2});
    auto hc = pub_c.publish_serial(RevJob{3});
    while (entered < 3) weave::sleep(1_us);

    if (shuttle::revoke_topic("rev.batch.*") != 2)
      throw std::logic_error("shuttle_demo_revoke: revoke_topic must revoke both matching frames");
    if (shuttle::revoke_topic("rev.batch.*") != 0)
      throw std::logic_error("shuttle_demo_revoke: an already-revoked set revokes nothing new");
    if (shuttle::revoke_all() != 1)
      throw std::logic_error("shuttle_demo_revoke: revoke_all must revoke the one frame left");
    ha.wait();
    hb.wait();
    gate.set();  // release the surviving callback
    hc.wait();
    if (ha.revoked() != 1 || hb.revoked() != 1 || hc.revoked() != 1)
      throw std::logic_error("shuttle_demo_revoke: each revoked frame counts its target");
    if (!hc.done())
      throw std::logic_error("shuttle_demo_revoke: the frame outside the pattern is terminal");
    std::printf("[revoke] batch: revoke_topic swept 2, revoke_all swept the last 1\n");
  }

  // ── retired(): a target that leaves the snapshot before its turn ─────
  // The frame locks in its target set at publish time; unsubscribing after the
  // snapshot but before delivery settles that target `retired` (never entered,
  // no Failure) — the other terminal states are revoked (above) and failed.
  {
    auto quitter =
        shuttle::subscribe<RevJob, shuttle::Codec<RevJob>>("rev.retire", [](const RevJob&, const shuttle::Meta&) {});
    shuttle::Publisher<RevJob, shuttle::Codec<RevJob>> pub("rev.retire");
    auto h = pub.publish_serial(RevJob{9}, shuttle::after(1_us));  // snapshot now, deliver later
    quitter.unsubscribe();                                         // before the trigger fires
    h.wait();
    if (h.retired() != 1)
      throw std::logic_error("shuttle_demo_revoke: the departed target must settle retired");
    std::printf("[revoke] retired: a target unsubscribed after the snapshot settles retired\n");
  }
}

#pragma once

// Gate: the manual release of a deferred frame — "the trigger, or my fire()".
//
//   shuttle::Gate gate(shuttle::after(10_us));
//   auto h = pub.publish_serial(msg, gate.trigger());
//   ...                                          // nothing before the deadline
//   gate.fire();                                 // release now; h completes as usual
//
// It is the C++ counterpart of an SV-side condition (`shuttle_trigger::manual()` /
// `after_custom`, sv/shuttle/trigger.svh), where the release is a member of the trigger object;
// here the condition stays a Trigger and the release is a second object holding the latch.
//
// Semantic essentials:
//   · fire() means "the condition holds", nothing else: a frame released this way is delivered
//     normally. `Publication::revoke()` is the verb that settles a frame *without* delivering it —
//     the two are not interchangeable and neither implies the other;
//   · sticky, broadcast, idempotent, clearable: a wait entered after the fire returns at once,
//     every frame publishing with the gate sees the same release, a second fire() is a no-op
//     (false), and clear() re-arms the latch so later frames wait for the condition or a new
//     fire() again (frames released by the earlier fire are unaffected);
//   · the manual release is one more operand in the race, not a cancellation of the condition.
//     Cancelling the condition would make "released" and "the frame itself was cancelled" throw the
//     same CancelledError at the same blocking point, and a frame released by fire() must still be
//     delivered — so both halves run as branches of `after_any`: the latch's success or the
//     condition's success releases the frame and retires the other. A failed condition does not
//     release the gate or fail the frame; the latch can still fire, and only cancellation of the
//     frame's own delivery unit surfaces through after_any;
//   · the condition keeps its own lifetime: revoking every frame published with the gate does not
//     retire a condition that never settles (a duration keeps sleeping, an edge keeps waiting) — it
//     is retired by the condition itself or by fire();
//   · construction only builds the recipe; the race is created by `after_any` when a frame's
//     delivery task waits, so no task context is needed here. A gate built from an immediate
//     trigger stays immediate: no latch, nothing to fire.
//
// A Gate is a handle over shared state: copies (and the Trigger handed to publish) share one latch,
// so fire() through any copy releases the frames of all of them.

#include <memory>
#include <shuttle/trigger.hpp>
#include <utility>
#include <weave/event.hpp>

namespace shuttle {

class Gate {
public:
  Gate() = default;  // immediate: nothing to wait for, nothing to fire

  explicit Gate(Trigger cond) {
    if (cond.immediate()) return;  // already satisfied: a latch would only delay the frame
    auto st = std::make_shared<State>();
    st_ = st;
    release_ = after_any({std::move(cond), after(st->latch)});
  }

  // The trigger to publish with: the condition, or this gate's fire().
  [[nodiscard]] Trigger trigger() const { return release_; }

  // Release now. True when this call fired the gate; false for a repeat call and for a gate that is
  // immediate (it has no latch to set).
  bool fire() {
    if (!st_ || st_->fired) return false;
    st_->fired = true;
    st_->latch.set();
    return true;
  }

  // Re-arm the gate: clears the latch and the fired flag so later frames wait for the condition
  // or a new fire() again. True when it cleared a fired gate; false when already clear or
  // immediate. A fire() followed by clear() before a published frame reaches its wait drops that
  // release.
  bool clear() {
    if (!st_ || !st_->fired) return false;
    st_->fired = false;
    st_->latch.clear();
    return true;
  }

  [[nodiscard]] bool fired() const { return st_ && st_->fired; }
  [[nodiscard]] bool immediate() const { return release_.immediate(); }

private:
  struct State {
    weave::Event latch;  // sticky, broadcast: the manual half of the race
    bool fired = false;  // this call already set the latch (idempotence, and fire()'s return value)
  };

  std::shared_ptr<State> st_;  // shared by copies; null for an immediate gate
  Trigger release_;
};

}  // namespace shuttle

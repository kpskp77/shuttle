#pragma once

// detail::wait_wake — the one shape of "wait for a level flag, bounded by a deadline".
//
// Three things in the framework wait this way and they must not drift apart:
//   Mailbox::recv(timeout)          (mailbox.hpp)  — the queue's not_empty level
//   RequestHandle::recv/wait_for             (requester.hpp) — the slot's wake level
//   Publication::wait(timeout)      (dispatch.cpp)  — the frame's done level
// All three are *level* waits, not one-shot signals: the owner keeps the flag set
// while its condition holds and clears it when it stops (weave's Event, not Pulse).
// The waiter is therefore disposable — a timeout cancels it and consumes nothing,
// so the caller loops and re-checks its own predicate, and no frame is lost.
//
// Why this is installed: mailbox.hpp and requester.hpp are header-only public
// components, so they cannot reach into `src/`. Same rationale as
// detail/interface.hpp — installed for the public headers to share, not a user entry
// point (users call Publisher / subscribe / Mailbox / Requester).
//
// The wait is a synchronization composite wait whose leaf wait is
// Event::wait(duration) — not a timeout task. It answers false when the bound expired, re-checks a
// flag that is already set without suspending (so a set() that raced in after the caller's
// predicate check is never lost), and takes part in cancellation like every
// other in-weave blocking point (CancelledError, never false). Nothing outlives the call, so
// a cancelled recv cannot leave a task behind that wakes up in some later cycle.

#include <optional>
#include <weave/event.hpp>
#include <weave/time.hpp>

namespace shuttle::detail {

// Blocks until `ev` is set. `deadline` nullopt = wait forever.
// Returns true if the event was set, false if the deadline passed first (in
// which case nothing was consumed). A synchronization composite wait: legal in
// or outside a task context; cancellation is only delivered when the waiter has
// a task context (an ownerless wait has no cancellation leg).
inline bool wait_wake(weave::Event& ev, std::optional<weave::time_point> deadline) {
  if (!deadline.has_value()) {
    ev.wait();
    return true;
  }
  // Time points subtract to the remaining duration; a non-positive remainder is
  // still a no-suspend level query, so an expired deadline re-checks the flag
  // instead of assuming the race was lost.
  return ev.wait(*deadline - weave::now());
}

}  // namespace shuttle::detail

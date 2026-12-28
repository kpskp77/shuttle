#pragma once

// Publication: completion handle for one publication (query semantics aligned
// with asyncio Futures / weave Tasks).
//
// Publishing does not block the publisher by default (publish_serial/
// publish_ordered/publish_unordered return immediately); use this handle when you need to
// wait:
//   pub.wait();             // block until all subscriber callbacks finish
//   pub.wait(1_us);         // with timeout
//   pub.result();           // wait + rethrow the first failed subscriber's exception
//                           // (aligned with weave TaskGroup semantics)
//
// ── Target set: name ∩ type ──────────────────────────────────────────────
// A subscriber is a target of this frame only if **both the name matches and
// the type tag matches**. Subscribers with disjoint types are not even
// targets: they are not in subscriber_count(), no delivery unit is created
// for them, and they produce no counters at all. Hence "a wildcard subscriber
// only receives the type it declared" is a property of the target-set
// decision, not a per-frame filter.
//
// ── Revocation: a decision taken while the frame is in flight ───────────
//   pub.revoke();           // drop this frame's undelivered targets
//   revoke_topic("log.>");  // every active frame on a topic pattern
//   revoke_all();           // every active frame
// Revocation is not "the same as not having published": targets that already
// finished stay delivered, targets that had not started are dropped (revoked),
// and a target whose callback was running gets its registration's cleanup hook
// (see the subscribe overload with a cleanup hook) and is then cancelled at its next in-weave
// blocking point. That last target settles revoked whatever it does next — a normal
// return after the revocation is a cooperative exit, not a completed delivery.
// Only a frame that is still in flight can be revoked; the call returns
// false once the frame is done or already revoked, so revocation is idempotent
// per frame and `revoke()` reports whether *this* call changed anything.

// ── Accounting semantics: every target subscriber has exactly six
//    possible outcomes, identical across all four flavors ──────────────
//   delivered  callback ran to completion before the revocation was accepted
//              (SV side = the export returned)
//   retired    unsubscribed after the snapshot but before the callback: the
//              target reached a terminal state, the content never entered the
//              callback, and nobody was at fault; counted in retired() and in
//              the retired component of subscriber-/topic-level dropped().
//              Same rule in both languages (unsubscribe takes effect
//              immediately)
//   failed     attempted but unsuccessful: callback threw / frame could not
//              be materialized / delivery was cancelled / trigger condition
//              failed (also counted in the failed component of dropped, and
//              recorded as one Failure)
//   deferred   not yet started when the handle was returned (only the defer
//              section of publish_now, taken over by the background serial
//              chain)
//   revoked    the publisher revoked the frame before this target finished: it
//              either never started, or it was inside its callback at that
//              moment and settles revoked whatever it did next (returned
//              normally, was cancelled at a blocking point, or ran on through
//              out-of-weave blocking). A decision of the publisher, not
//              an error, so it produces no Failure; it is the revoked component
//              of dropped()
//   skipped    the publisher's policy chose not to deliver at all (only
//              NowPolicy::skip of publish_now): removed from the frame's
//              target set by policy, not in subscriber_count()
// reject produces no frame, so it has no terminal state. The three kinds of
// "unsuccessful delivery" differ in **who decided**: retired = the
// subscriber left, skipped = the publisher's policy, failed = tried but did
// not succeed (the callback ran and threw, or the frame could not be
// materialized, or the delivery was cancelled).
// Invariants (hold for all four flavors):
//   · finished() ≤ subscriber_count(), and done() ≡ finished() == subscriber_count()
//   · subscriber_count() + skipped() == number of target subscribers of this
//     frame (name ∩ type, fixed at snapshot)
//   · finished() == the cumulative delivered + retired + failed + revoked; a
//     deferred delivery always ends in one of those four once it completes
//   · previously published frames are never affected by a later revocation:
//     revoke only ever moves targets that have not reached a terminal state
//   · subscriber- and topic-level dropped() is the sum of the non-delivery
//     terminal states (skipped included):
//     dropped() == retired + skipped + failed + revoked
//
// Exception semantics: one subscriber's callback throwing does not affect the
// others; every failure is kept in failures(), and the aggregation differs
// only in what is rethrown: `ordered` and `serial` record each subscriber's
// failure, but a serial frame's `result()`/`wait()` rethrows only the first
// (the rest are counted solely in the failed component of dropped); the
// synchronous section of `now` records every failure in failures(), but
// **finishes attempting all targets and hands the defer section to the
// background chain first**, and only then rethrows the first exception to the
// publisher (no handle is returned, but the frame's remaining targets are
// still delivered); the defer section merges into the same handle under the
// `serial` rule.

#include <cstddef>
#include <exception>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace weave {
class duration;
}

namespace shuttle {

namespace detail {
struct PubState;
struct PublicationAccess;
}  // namespace detail

class Publication {
public:
  // Failure record for a single subscriber
  struct Failure {
    std::string subscriber;    // subscriber description: "cpp sub <id>" on the C++ side,
                               // "sv sid <id>" on the SV side; "<trigger>" / "<delivery>"
                               // when the trigger wait failed or the delivery was cancelled
    std::exception_ptr error;  // the exception thrown by the callback
  };

  Publication() = default;

  [[nodiscard]] bool valid() const { return static_cast<bool>(pub_); }

  // Block until all subscriber callbacks complete. A synchronization composite
  // wait through a weave::Event leaf wait: a task context makes it cancellable,
  // and an ownerless call is legal (no cancellation leg).
  void wait();
  // Timed wait: true = completed, false = timed out.
  bool wait(weave::duration timeout);

  [[nodiscard]] bool done() const;  // all subscriber callbacks have finished (failures included)

  // wait() + rethrow the first failure (in completion order) if any
  void result();

  // Number of target subscribers for this publication — the broker's
  // PubState::target_count counter (a snapshot taken at publish time,
  // including the deferred part, excluding the skip-skipped part)
  [[nodiscard]] std::size_t subscriber_count() const;
  // Number of subscribers that reached a terminal state (delivered / retired /
  // failed / revoked)
  // The completion invariant always holds: done() ≡ finished() == subscriber_count()
  // (all four flavors complete immediately when there are zero targets)
  [[nodiscard]] std::size_t finished() const;

  // ── Visibility: every "this frame failed to reach a subscriber" must be a
  //    number (same vocabulary across all four flavors) ──
  // Subscribers skipped by policy, to whom this frame will not be delivered:
  // only `skip` of `publish_now` makes this nonzero; `serial`/`ordered`/`unordered`
  // always return 0 (`reject` throws directly, returns no handle, and the
  // frame was never published)
  [[nodiscard]] std::size_t skipped() const;
  // Subscribers whose delivery was deferred to the background serial chain
  // (publish_now's defer); a flag — it does not return to zero after completion
  [[nodiscard]] std::size_t deferred() const;
  // Subscribers unsubscribed after this frame's snapshot and therefore never
  // entered the callback (counted in finished and in the retired component of
  // dropped). The snapshot guarantees "who was selected", not "will certainly
  // be invoked": unsubscribe takes effect immediately, in both languages.
  // This is a terminal count, not an error detail; it does not enter failures()
  [[nodiscard]] std::size_t retired() const;
  // Targets the publisher revoked before they finished (counted in finished and
  // in the revoked component of dropped). This is a terminal count.
  [[nodiscard]] std::size_t revoked() const;

  // ── Revocation ──
  // Revoke this frame: targets not started are dropped, running callbacks get
  // their cleanup hook and are cancelled. Returns false when the frame is
  // already done or already revoked (nothing changed). Never throws for a
  // revoked frame; a cleanup hook that throws (C++) or returns nonzero (SV) is
  // recorded as a Failure and the target settles as failed. Cancellation is
  // cooperative, but the outcome is
  // not: out-of-weave blocking stays uninterruptible until a later in-weave
  // blocking point (or return), and a `weave::shield`ed span itself is never
  // interrupted — a callback awaiting the proxy is interrupted at the await.
  // Either way the target still settles revoked because the revocation was
  // accepted while it was active (see `docs/architecture.md`, "Revocation only
  // interrupts at an in-weave blocking point").
  bool revoke();
  // Whether revocation was ever accepted for this frame (it stays true after
  // the frame completes, so "was this frame revoked?" is answerable late).
  [[nodiscard]] bool revoke_requested() const;

  [[nodiscard]] std::vector<Failure> failures() const;

private:
  // Constructed by the broker dispatch paths; PubState lives under src/ and is
  // only forward-declared here.
  explicit Publication(std::shared_ptr<detail::PubState> pub) : pub_(std::move(pub)) {}

  std::shared_ptr<detail::PubState> pub_;

  friend struct detail::PublicationAccess;
};

// ── Batch revocation ──────────────────────────────────────────────────────
// Revoke every currently in-flight publication whose topic name matches
// `pattern` (NATS wildcards, same syntax as a subscription pattern) / every
// in-flight publication. Both return how many frames this call newly revoked
// (frames that were already done or already revoked are not counted), and both
// apply to the active set only: future frames are unaffected, historical state
// and topic sequence numbers are untouched, and neither waits for the cancelled
// deliveries to unwind (use the frames' handles for that). A revoked frame
// stops counting as active immediately, so calling either twice in a row
// revokes nothing the second time.
std::size_t revoke_topic(std::string_view pattern);
std::size_t revoke_all();

// ── Batch waiting ─────────────────────────────────────────────────────────
// Wait for the active frames matching a topic pattern (NATS wildcards, same
// syntax as a subscription pattern) / every active frame. The set is
// snapshotted at the call: frames published after it are not waited for, so
// this is the completion-side twin of revoke_topic / revoke_all, not a
// quiescence loop. The counted form returns the snapshot size (0 = nothing was
// active); the timed form returns false when the deadline expires before every
// frame in the snapshot completes. A frame that was revoked still completes and
// therefore satisfies the wait; failures are not aggregated (use the frame's
// handle for result()/failures()).
//
// The snapshot never excludes the caller's own frame. Calling either form while
// this task is delivering a frame that the snapshot covers (a subscriber
// callback calling wait_all, or wait_topic matching its own topic) can never
// complete; it ends the run through weave::fatal, like the frame-level
// self-wait diagnosis. A callback may still wait for an unrelated topic.
std::size_t wait_topic(std::string_view pattern);
std::size_t wait_all();
bool wait_topic(std::string_view pattern, weave::duration timeout);
bool wait_all(weave::duration timeout);

// ── Quiescence ────────────────────────────────────────────────────────────
// Wait until no active frame matches a topic pattern / no active frame exists
// at all. Unlike the batch waits above, a quiesce is not a snapshot: frames
// published while it waits are picked up by the next pass, so it returns only
// when the matching active set is empty. This is the completion-side twin of a
// drain, not of revoke_*: it does not cancel, revoke or retain anything.
//
// A continuously publishing system can keep a quiesce waiting forever; use the
// timed form when that is a possibility. The timed form returns true when the
// set became empty before the deadline, false when the deadline expired while a
// matching frame was still active. The untimed form returns nothing.
//
// The same self-wait diagnosis as the batch waits applies: quiesce_all and a
// quiesce_topic matching the frame this task is delivering can never return,
// and end the run through weave::fatal. A callback may quiesce an unrelated
// topic.
void quiesce_topic(std::string_view pattern);
void quiesce_all();
bool quiesce_topic(std::string_view pattern, weave::duration timeout);
bool quiesce_all(weave::duration timeout);

}  // namespace shuttle

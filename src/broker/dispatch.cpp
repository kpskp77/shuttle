// Broker publish scheduling: completion state machine, per-topic serial
// chain, per-subscriber ordered units, unordered units, and publish_now.
// Frame creation, target matching, and deliver itself live in broker.cpp in
// the same directory; this file does not distinguish C++/SV frame origins.

#include <algorithm>
#include <cstddef>
#include <exception>
#include <iterator>
#include <memory>
#include <optional>
#include <shuttle/detail/trace.hpp>
#include <shuttle/detail/wait.hpp>
#include <shuttle/exception.hpp>
#include <shuttle/trigger.hpp>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <weave/debug.hpp>
#include <weave/event.hpp>
#include <weave/sync.hpp>
#include <weave/task.hpp>
#include <weave/time.hpp>

#include "broker/broker.hpp"
#include "xlang/xlang.hpp"

namespace shuttle::detail {

// Delivery outcome → terminal target state, in one place: `revoked` is a
// terminal state of its own and must not be flattened into `delivered`. A
// failing cleanup hook wins over the callback's own return: a half-released
// subscriber is a failure, not a clean revocation.
TargetEnd end_of(const std::shared_ptr<PubState>& pub, std::size_t idx, Delivery result) {
  if (idx < pub->slots.size() && pub->slots[idx].cleanup_failed) return TargetEnd::failed;
  switch (result) {
    case Delivery::delivered:
      return TargetEnd::delivered;
    case Delivery::retired:
      return TargetEnd::retired;
    case Delivery::revoked:
      return TargetEnd::revoked;
  }
  return TargetEnd::none;  // unreachable: every enumerator is handled above
}

// One target entered ("the callback is running") and left again. `active` is the
// only state in which revoking has to run a hook and cancel a unit, so it must
// be cleared on every exit path, including the throwing ones.
void leave_target(const std::shared_ptr<PubState>& pub, std::size_t idx) {
  if (idx < pub->slots.size()) pub->slots[idx].active = false;
}

// Terminal state of a target this unit will not deliver (any more): revoked
// when the frame was revoked, failed when the unit died for another reason —
// and failed as well when the target's cleanup hook threw, because a
// half-released subscriber is a failure, not a clean revocation.
TargetEnd backfill_end(const std::shared_ptr<PubState>& pub, std::size_t idx) {
  if (idx < pub->slots.size() && pub->slots[idx].cleanup_failed) return TargetEnd::failed;
  return pub->revoke_requested ? TargetEnd::revoked : TargetEnd::failed;
}

// ── Unified completion and failure accounting ────────────────────────────

void Broker::record_failure(const std::shared_ptr<PubState>& pub,
                            const std::optional<Publication::Failure>& failure) {
  if (!failure) return;
  pub->failures.push_back(*failure);
  std::string what = "<no exception information>";
  try {
    if (failure->error) what = failure_error_what(*failure);
  } catch (...) {
    what = "<exception>";
  }
  if (pub->first_error.empty() && failure->error) pub->first_error = what;
  // The central failure log: every delivery failure of every flavor passes
  // through here exactly once.
  trace_dispatch()->debug("pub {} on '{}': delivery to {} failed: {}", pub->id, pub->topic_view,
                          failure->subscriber, what);
}

void Broker::pub_complete(const std::shared_ptr<PubState>& pub) {
  pub->done_flag = true;
  // A zero-target frame completes before its topic entry exists (start_serial,
  // start_ordered and start_unordered short-circuit before topic_for), so
  // topic_view may still be empty here.
  const std::string_view topic =
      pub->topic_view.empty() ? std::string_view("<unregistered topic>") : pub->topic_view;
  trace_dispatch()->debug(
      "pub {} on '{}': complete — {}/{} finished, {} delivered, {} retired, {} revoked, {} "
      "failure(s)",
      pub->id, topic, pub->finished, pub->target_count, pub->topic ? pub->topic->delivered : 0,
      pub->retired, pub->revoked, pub->failures.size());
  // A completed frame is no longer revocable, and the hooks must not be able to
  // resurrect it.
  active_pubs.erase(pub->id);
  // Completion hooks run first: the SV wait_done relies on them to wake
  // waiting processes; a hook failure does not affect delivery results.
  auto hooks = std::exchange(pub->on_complete, {});
  for (const auto& fn : hooks) {
    try {
      fn();
    } catch (...) {
    }
  }
  pub->done_ev.set();
}

// One target, one terminal state. The topic/subscriber half of the accounting
// lives here too, so "who counts what" is not repeated by the four flavors:
//   delivered  topic.delivered (subscriber.received was counted by deliver)
//   retired    subscriber + topic were counted by deliver's retired path
//   failed     topic.failed + subscriber.failed
//   revoked    topic.revoked + subscriber.revoked
// All delivery flavors advance `finished` per target only here; completion
// counts are always per target subscriber. A `publish_now(defer)` handle adds
// its deferred half's count in one step when that chain completes (see
// `Broker::start_now`), because those targets never get a slot of their own.
bool Broker::settle_target(const std::shared_ptr<PubState>& pub, std::size_t idx, TargetEnd end) {
  if (idx >= pub->slots.size()) return false;
  TargetSlot& slot = pub->slots[idx];
  if (slot.end != TargetEnd::none) return false;
  slot.end = end;
  const auto& sub = pub->target_subs[idx];
  switch (end) {
    case TargetEnd::delivered:
      if (pub->topic) ++pub->topic->delivered;
      break;
    case TargetEnd::retired:
      ++pub->retired;
      break;
    case TargetEnd::failed:
      if (pub->topic) ++pub->topic->failed;
      ++sub->failed;
      break;
    case TargetEnd::revoked:
      if (pub->topic) ++pub->topic->revoked;
      ++sub->revoked;
      ++pub->revoked;
      break;
    case TargetEnd::none:
      return false;  // unreachable
  }
  if (++pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
  return true;
}

// ── Revocation ───────────────────────────────────────────────────────────
//
// Revocation is a decision of the publisher, taken while the frame is in
// flight. A target is in exactly one of three states, and each is settled
// exactly once:
//
//   not started (slot not active, frame still queued behind its trigger/chain)
//     -> settled revoked right here; the unit is cancelled so it never delivers
//        and never keeps its chain tail.
//   running (the callback is on the stack of a delivery task)
//     -> the registration's cleanup hook runs synchronously (payload + meta,
//        the same pair the callback received) and then the unit is cancelled:
//        weave injects CancelledError at the callback's next blocking point. The
//        slot records that it was active here (`revoke_seen`), so the target
//        settles revoked whatever its callback then does — a normal return is
//        not a completed delivery once the revocation was accepted; the unit's
//        own catch settles the interrupted shape (revoked, or failed when the
//        hook threw).
//   settled
//     -> untouched: a settled target never changes state again.
//
// A frame that is already done or already revoked returns false: revocation is
// idempotent, and "accepted" means "this call changed the frame's state".
bool Broker::revoke_pub(const std::shared_ptr<PubState>& pub) {
  if (!pub || pub->done_flag || pub->revoke_requested) return false;
  pub->revoke_requested = true;
  trace_dispatch()->debug("pub {} on '{}': revoke accepted ({} target(s), {} finished)", pub->id,
                          pub->topic_view, pub->target_count, pub->finished);

  // 1. Cleanup hooks, synchronously, before any cancellation: the hook is the
  //    only way a running callback's resources are released at a well-defined
  //    point (a cancelled callback cannot be relied on to run its own cleanup).
  //    Hooks run in the revoking process, so they must not block.
  const std::shared_ptr<const Envelope> env = pub->env;
  for (std::size_t idx = 0; idx < pub->slots.size(); ++idx) {
    TargetSlot& slot = pub->slots[idx];
    if (slot.end != TargetEnd::none || !slot.active) continue;
    // Active now = the revocation was accepted while this target was inside its
    // callback. Recorded here, read by `deliver` when the callback returns, so
    // the settlement does not depend on how (or whether) the callback stopped.
    slot.revoke_seen = true;
    const auto& sub = pub->target_subs[idx];
    try {
      if (env && sub->on_cleanup) {
        sub->on_cleanup(*env);
      } else if (sub->kind == SubKind::external && sub->has_cleanup && env) {
        if (sub->language == nullptr)
          throw std::logic_error("shuttle: external subscriber has no language table");
        const int status = sub->language->revoke(
            sub->handle, env->meta.topic_name, env->meta.type_tag, env->meta.topic_seq,
            env->meta.stamp.time_since_epoch().count(), env->meta.corr_id, envelope_bytes(*env));
        if (status != 0)
          throw std::runtime_error(std::string("shuttle: ") + sub->language->name +
                                   " cleanup hook failed with status " + std::to_string(status));
      }
    } catch (const std::exception&) {
      pub->slots[idx].cleanup_failed = true;
      record_failure(pub, failure_of(describe(sub), std::current_exception()));
      trace_dispatch()->debug("pub {}: cleanup hook of {} failed; the target settles as failed",
                              pub->id, describe(sub));
    } catch (...) {
      pub->slots[idx].cleanup_failed = true;
      record_failure(pub, failure_of(describe(sub), unknown_exc()));
    }
  }

  // 2. Cancel the delivery units before their targets are settled: a cancelled
  //    unit must not deliver, and a pending unit still holding a chain tail must
  //    reach a terminal state or the chain stalls forever.
  for (const weave::Task& unit : pub->units) {
    if (unit.valid() && !unit.done()) unit.cancel("publication revoked");
  }

  // 3. Settle every target that has not started. A running target is settled by
  //    the delivery path's own end (a revoked delivery returns `revoked`) once
  //    the cancellation reaches it, or by the backfill when the unit was already
  //    cancelled past its loop.
  for (std::size_t idx = 0; idx < pub->slots.size(); ++idx) {
    if (pub->slots[idx].end == TargetEnd::none && !pub->slots[idx].active)
      settle_target(pub, idx, backfill_end(pub, idx));
  }

  // 4. publish_now(defer) hands its blocking targets to a background chain
  //    frame; the handle the caller holds covers both halves, so revocation has
  //    to reach both.
  const auto deferred = pub->deferred_pub;
  if (deferred) revoke_pub(deferred);

  if (pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
  return true;
}

namespace {

// Sets PubState::sync_owner for the duration of publish_now's synchronous
// section and restores the previous value (nested publish_now calls share the
// same task id). The synchronous section runs on the publisher's stack, so the
// current task is exactly the task a batch wait inside a callback would be
// waiting for itself.
struct SyncOwnerGuard {
  PubState& pub;
  int previous;
  explicit SyncOwnerGuard(PubState& p, int owner) : pub(p), previous(p.sync_owner) {
    pub.sync_owner = owner;
  }
  ~SyncOwnerGuard() { pub.sync_owner = previous; }
  SyncOwnerGuard(const SyncOwnerGuard&) = delete;
  SyncOwnerGuard& operator=(const SyncOwnerGuard&) = delete;
};

// Snapshot of the active frames matching `pattern` (all == true: every frame).
// Both bulk operations copy first: publishing, completion and cleanup hooks can
// mutate `active_pubs` while the caller is working through the snapshot.
std::vector<std::shared_ptr<PubState>> matching_active(
    const std::map<int, std::shared_ptr<PubState>>& active_pubs, std::string_view pattern,
    bool all) {
  std::vector<std::shared_ptr<PubState>> snapshot;
  snapshot.reserve(active_pubs.size());
  for (const auto& [id, pub] : active_pubs) {
    if (all || Broker::match(pattern, pub->topic_view)) snapshot.push_back(pub);
  }
  return snapshot;
}

}  // namespace

// Batch revocation over the active set. The snapshot is taken first: cleanup
// hooks may publish or revoke, and mutating `active_pubs` while iterating it
// would be a use-after-free. `all` is the only caller-provided switch; a
// pattern goes through the same validation as a subscription pattern, so a
// malformed pattern throws before any frame is touched.
std::size_t Broker::revoke_matching(std::string_view pattern, bool all) {
  if (!all) check_pattern(pattern);
  std::vector<std::shared_ptr<PubState>> snapshot = matching_active(active_pubs, pattern, all);
  std::size_t revoked = 0;
  for (const auto& pub : snapshot) {
    if (revoke_pub(pub)) ++revoked;
  }
  trace_dispatch()->debug("revoke {}: {} of {} active publication(s) newly revoked",
                          all ? std::string_view("<all>") : pattern, revoked, snapshot.size());
  return revoked;
}

void Broker::track_active(const std::shared_ptr<PubState>& pub) {
  if (!pub->done_flag) active_pubs[pub->id] = pub;
}

// A batch wait is a completion barrier over a snapshot; it can never exclude the
// caller's own delivery. If the waiting task is currently inside a frame's
// synchronous publish_now section (`sync_owner`) or owns one of its delivery
// units, that frame cannot complete until the wait returns, so the call is
// diagnosed exactly like check_self_blocked. Frames are matched by the concrete
// topic name, so a wait_topic only rejects a pattern that covers the frame the
// caller is delivering; a callback may still wait for an unrelated topic.
void Broker::check_batch_self_wait(std::string_view pattern, bool all) {
  const std::optional<weave::Task> me = weave::current_task();
  const int me_id = me ? me->id() : 0;
  for (const auto& [id, pub] : active_pubs) {
    if (!pub || pub->done_flag) continue;
    if (!all && !match(pattern, pub->topic_view)) continue;
    bool owns = pub->sync_owner == me_id;
    if (!owns) {
      for (const weave::Task& unit : pub->units) {
        if (unit.valid() && unit.id() == me_id) {
          owns = true;
          break;
        }
      }
    }
    if (!owns) continue;
    const std::string why =
        "shuttle: publication " + std::to_string(pub->id) + " on topic '" +
        std::string(pub->topic_view) +
        "' can never complete: it is being delivered by the task that is now waiting for it "
        "(a batch wait includes the caller's own frame)";
    weave::fatal(why);
  }
}

// Wait for a snapshot of the matching active frames. The snapshot is copied
// before the first blocking point, so frames published while this call waits are not part
// of it; completion of a frame in the snapshot is enough even when it completes
// because it was revoked. All self-wait diagnoses run before the first wait:
// a batch must not park at a blocking point on some frames and only then discover that another
// frame in the same snapshot can never complete.
std::size_t Broker::wait_matching(std::string_view pattern, bool all) {
  if (!all) check_pattern(pattern);
  check_batch_self_wait(pattern, all);
  const std::vector<std::shared_ptr<PubState>> snapshot =
      matching_active(active_pubs, pattern, all);
  for (const auto& pub : snapshot) {
    if (!pub->done_flag) check_self_blocked(pub);
  }
  for (const auto& pub : snapshot) {
    if (pub->done_flag) continue;
    trace_dispatch()->trace("pub {} on '{}': batch wait", pub->id, pub->topic_view);
    pub->done_ev.wait();
  }
  trace_dispatch()->debug("wait {}: {} active publication(s)",
                          all ? std::string_view("<all>") : pattern, snapshot.size());
  return snapshot.size();
}

bool Broker::wait_matching(std::string_view pattern, bool all, weave::duration timeout) {
  if (!all) check_pattern(pattern);
  check_batch_self_wait(pattern, all);
  const std::vector<std::shared_ptr<PubState>> snapshot =
      matching_active(active_pubs, pattern, all);
  for (const auto& pub : snapshot) {
    if (!pub->done_flag) check_self_blocked(pub);
  }
  const weave::time_point deadline = weave::now() + timeout;
  for (const auto& pub : snapshot) {
    if (pub->done_flag) continue;
    if (!wait_wake(pub->done_ev, deadline)) {
      trace_dispatch()->trace("wait {}: timed out after {} active publication(s)",
                              all ? std::string_view("<all>") : pattern, snapshot.size());
      return false;
    }
  }
  trace_dispatch()->debug("wait {}: {} active publication(s) completed",
                          all ? std::string_view("<all>") : pattern, snapshot.size());
  return true;
}

// Quiescence is a loop over snapshots, not a single snapshot wait: a frame
// published while this task is parked at a blocking point is not in the current snapshot, so the
// next pass has to observe the active set again. The loop stops only when a
// pass finds nothing active; in this cooperative model no publication can slip
// between that check and the return because there is no blocking point
// between them. Each pass re-validates the self-blocked chain relation, since a
// completed frame may release the tail a later pass then waits on.
void Broker::quiesce_matching(std::string_view pattern, bool all) {
  if (!all) check_pattern(pattern);
  check_batch_self_wait(pattern, all);
  for (;;) {
    const std::vector<std::shared_ptr<PubState>> snapshot =
        matching_active(active_pubs, pattern, all);
    if (snapshot.empty()) {
      trace_dispatch()->debug("quiesce {}: quiet", all ? std::string_view("<all>") : pattern);
      return;
    }
    for (const auto& pub : snapshot) {
      if (!pub->done_flag) check_self_blocked(pub);
    }
    for (const auto& pub : snapshot) {
      if (pub->done_flag) continue;
      trace_dispatch()->trace("pub {} on '{}': quiesce wait", pub->id, pub->topic_view);
      pub->done_ev.wait();
    }
  }
}

bool Broker::quiesce_matching(std::string_view pattern, bool all, weave::duration timeout) {
  if (!all) check_pattern(pattern);
  check_batch_self_wait(pattern, all);
  const weave::time_point deadline = weave::now() + timeout;
  for (;;) {
    const std::vector<std::shared_ptr<PubState>> snapshot =
        matching_active(active_pubs, pattern, all);
    if (snapshot.empty()) {
      trace_dispatch()->debug("quiesce {}: quiet", all ? std::string_view("<all>") : pattern);
      return true;
    }
    for (const auto& pub : snapshot) {
      if (!pub->done_flag) check_self_blocked(pub);
    }
    for (const auto& pub : snapshot) {
      if (pub->done_flag) continue;
      if (!wait_wake(pub->done_ev, deadline)) {
        // The deadline may expire in the same instant the last frame
        // completes; distinguish that from a genuinely busy set.
        if (matching_active(active_pubs, pattern, all).empty()) {
          trace_dispatch()->debug("quiesce {}: quiet at the deadline",
                                  all ? std::string_view("<all>") : pattern);
          return true;
        }
        trace_dispatch()->trace("quiesce {}: timed out after {} active publication(s)",
                                all ? std::string_view("<all>") : pattern, snapshot.size());
        return false;
      }
    }
  }
}

void Broker::wait_trigger(const Trigger& trig) {
  if (!trig.immediate()) trig.wait();
}

namespace {

// Tail of one ordered delivery chain, identified by (topic, key):
//   key == 0        → the topic-wide serial chain (publish_serial, publish_now(defer));
//   key == sub->id  → that subscriber's own ordered chain (publish_ordered).
// Both flavors share this one handoff so the tricky part — "release the tail and
// become the new tail" — exists exactly once. Reading the current tail and
// installing `mine` is a single step: no blocking point may lie between them
// (single-active-process invariant), and it must not happen at publish time for
// a frame whose trigger is not satisfied yet — an un-fired trigger holding the
// tail would stall every later frame of that chain (the chain-tail handoff
// rule in AGENTS.md).
// Returns the displaced tail (empty when nothing was in flight): the frame must
// await its task before delivering, and that same handle is what
// check_self_blocked compares itself against.
ChainLinkPtr chain_join(Topic& topic, int key, const ChainLinkPtr& mine) {
  if (key == 0) {
    // The topic-wide tail is shared by pointer: the waiter owns the same link it
    // recorded in PubState::blocked_by, so it can re-read the task later. A task
    // handle is monotonic (a terminal task awaits immediately), so sharing cannot
    // lose a wake-up.
    ChainLinkPtr prev = std::move(topic.chain);
    topic.chain = mine;
    trace_dispatch()->trace("chain join: topic '{}' serial tail handed off", topic.name_view);
    return prev;
  }
  // A per-subscriber tail is handed off by pointer: the waiting frame keeps its
  // predecessor alive and one delivery unit costs one link instead of two.
  auto& slot = topic.sub_chains[key];
  ChainLinkPtr prev = std::move(slot);  // empty = first frame of this chain
  slot = mine;
  trace_dispatch()->trace("chain join: topic '{}' sub #{} tail handed off", topic.name_view, key);
  return prev;
}

// Release condition of one chain link: the predecessor's delivery task reached a
// terminal state. That is the handoff signal — read off weave's per-task event, so
// there is no second event to keep in step with the task's own completion.
// Its outcome must not spread into this frame: a failed or cancelled predecessor
// already recorded everything on its own PubState, and this frame's delivery is
// still owed. A CancelledError raised into *this* waiter (it was cancelled while
// queued) is not the link's, and is rethrown; `cancelled()` tells the two apart.
void await_chain(const ChainLinkPtr& prev) {
  if (!prev || !prev->task.valid() || prev->task.done()) return;
  try {
    prev->task.await();
  } catch (const weave::CancelledError&) {
    if (!prev->task.cancelled()) throw;
  } catch (...) {
  }
}

}  // namespace

// A frame whose delivery must be released by the very task waiting for it can
// never complete: the chain it is queued behind is owned by its own waiter.
// Nothing else in the design can diagnose that — the frame is not failed, not
// retired and not skipped, it simply never starts — so the wait would hang
// until the simulation is killed, which is exactly the shape of bug that costs
// hours in a regression.
//
// The check runs when someone *waits*, not when a frame joins a chain: a
// callback that publishes on its own topic and does not wait for the result is
// legitimate (fire-and-forget), and its chain link is owned by that callback's
// task too.
//
// The diagnosis ends the run through weave::fatal instead of throwing: a catch
// could only swallow it, and the frame is unrecoverable — the waiter cannot be
// handed a result that nothing will ever produce. Same call the core makes for
// its own contract violations, so the report carries the wait graph.
void check_self_blocked(const std::shared_ptr<PubState>& pub) {
  if (pub->done_flag) return;
  const std::optional<weave::Task> me = weave::current_task();
  if (!me) return;
  for (const ChainLinkPtr& link : pub->blocked_by) {
    if (link && link->task.id() == me->id()) {
      const std::string why =
          "shuttle: publication " + std::to_string(pub->id) + " on topic '" +
          std::string(pub->topic_view) +
          "' can never start: its delivery chain is held by the task that is now waiting for "
          "it (a subscriber callback published on its own topic and waited for the result)";
      weave::fatal(why);
    }
  }
}

// ── publish_now: synchronous nonblocking section; blocking targets handled
//    per policy ────────────────────────────────────────────────────────────

namespace {

// publish_now runs every nonblocking subscriber on the caller's stack, so a
// subscriber that publishes back would recurse instead of reaching a blocking point. A cycle
// (A's subscriber publishes to B, B's subscriber publishes back to A) then ends
// in a stack overflow with no diagnostic at all. The bound is a diagnostic, not
// a policy: legitimate nesting is the responder chain (request frame → handler →
// response frame), i.e. two or three levels.
constexpr int kMaxNowDepth = 8;
int now_depth = 0;

struct NowDepthGuard {
  NowDepthGuard() {
    if (++now_depth > kMaxNowDepth) {
      --now_depth;
      throw PublishError("shuttle: publish_now nested deeper than " + std::to_string(kMaxNowDepth) +
                         " frames — a subscriber is publishing back into a topic that is still "
                         "being dispatched (a publish_now cycle)");
    }
  }
  ~NowDepthGuard() { --now_depth; }
  NowDepthGuard(const NowDepthGuard&) = delete;
  NowDepthGuard& operator=(const NowDepthGuard&) = delete;
};

}  // namespace

std::shared_ptr<PubState> Broker::start_now(std::shared_ptr<const Envelope> env,
                                            std::vector<std::shared_ptr<Subscriber>> targets,
                                            NowPolicy policy) {
  const NowDepthGuard depth_guard;
  const std::string_view topic = env->meta.topic_name;
  Topic& t = topic_for(topic);
  auto matched = std::move(targets);
  // Partition in place instead of materializing two filtered copies: no extra
  // allocation for the blocking set, and the snapshot's shared_ptrs are never
  // re-incremented. Each registration has exactly one cap; the synchronous
  // section of `now` only touches nonblocking entries, structurally satisfying
  // the DPI timing constraints.
  const auto nb_end = std::partition(matched.begin(), matched.end(), [](const auto& sub) {
    return sub->cap == Capability::nonblocking;
  });
  const std::size_t nb_count = static_cast<std::size_t>(nb_end - matched.begin());
  // reject was preflighted before frame creation, so no blocking-target error
  // can occur here.
  const std::size_t blocking_count = matched.size() - nb_count;

  auto pub = std::make_shared<PubState>();
  pub->id = next_pub_id++;
  pub->topic_view = t.name_view;
  pub->topic = &t;
  pub->env = env;
  const bool defer = (policy == NowPolicy::defer) && blocking_count != 0;
  pub->target_count = nb_count + (defer ? blocking_count : 0);
  pub->deferred = defer ? blocking_count : 0;
  pub->skipped = defer ? 0 : blocking_count;
  trace_dispatch()->debug("pub {} on '{}': publish_now — {} nonblocking, {} blocking ({}), corr={}",
                          pub->id, topic, nb_count, blocking_count, defer ? "deferred" : "skipped",
                          env->meta.corr_id);

  // The synchronous section is a target list like any other: the frame is
  // revocable from inside its own callbacks (publish_now runs on the
  // publisher's stack, so a callback can revoke the very frame it is part of),
  // and a revoked frame must not run the callbacks after the one that revoked
  // it. Registered before the loop for that reason.
  pub->target_subs.assign(matched.begin(), nb_end);
  pub->slots.resize(pub->target_subs.size());
  track_active(pub);
  // A single callback failure does not interrupt the remaining targets; the
  // first exception is rethrown to the publisher only after the defer chain
  // has started.
  std::exception_ptr first_exc;
  {
    const std::optional<weave::Task> me = weave::current_task();
    const SyncOwnerGuard sync_owner(*pub, me ? me->id() : 0);
    for (std::size_t idx = 0; idx < pub->slots.size(); ++idx) {
      // Revoked by a callback earlier in this loop: already settled, never run.
      if (pub->slots[idx].end != TargetEnd::none) continue;
      const auto& sub = pub->target_subs[idx];
      pub->slots[idx].active = true;
      try {
        const Delivery result = deliver(sub, *env, t, pub, idx);
        leave_target(pub, idx);
        settle_target(pub, idx, end_of(pub, idx, result));
      } catch (const weave::CancelledError&) {
        leave_target(pub, idx);
        record_failure(pub, failure_of(describe(sub), cancelled_exc()));
        settle_target(pub, idx, backfill_end(pub, idx));
        if (!first_exc) first_exc = pub->failures.back().error;
      } catch (const std::exception&) {
        leave_target(pub, idx);
        record_failure(pub, failure_of(describe(sub), std::current_exception()));
        settle_target(pub, idx, TargetEnd::failed);
        if (!first_exc) first_exc = pub->failures.back().error;
      } catch (...) {
        leave_target(pub, idx);
        record_failure(pub, failure_of(describe(sub), unknown_exc()));
        settle_target(pub, idx, TargetEnd::failed);
        if (!first_exc) first_exc = pub->failures.back().error;
      }
    }
  }
  if (policy == NowPolicy::skip) {
    t.skipped += blocking_count;
    for (auto it = nb_end; it != matched.end(); ++it) ++(*it)->skipped;
  }
  if (!defer) {
    if (!pub->done_flag) pub_complete(pub);
    if (first_exc) std::rethrow_exception(first_exc);
    return pub;
  }

  // defer reuses publish_serial's chain; on completion the remaining targets
  // are merged back into this frame's handle.
  t.deferred += blocking_count;
  auto deferred_targets = std::vector<std::shared_ptr<Subscriber>>(
      std::make_move_iterator(nb_end), std::make_move_iterator(matched.end()));
  auto chain = start_serial(std::move(env), deferred_targets, Trigger{});
  pub->deferred_pub = chain;  // revoking this handle reaches the deferred half
  const std::size_t n = chain->target_count;
  chain->on_complete.push_back([this, pub, chain, n]() {
    for (const auto& failure : chain->failures) pub->failures.push_back(failure);
    if (pub->first_error.empty()) pub->first_error = chain->first_error;
    pub->retired += chain->retired;
    pub->revoked += chain->revoked;
    pub->finished += n;
    if (!pub->done_flag) pub_complete(pub);
  });
  if (first_exc) std::rethrow_exception(first_exc);
  return pub;
}

// ── publish_serial: one delivery unit per frame, per-topic serial chain
//    keeps publication-order FIFO ─────────────────────────────────────────

std::shared_ptr<PubState> Broker::start_serial(std::shared_ptr<const Envelope> env,
                                               std::vector<std::shared_ptr<Subscriber>> targets,
                                               Trigger trig) {
  const std::string_view topic = env->meta.topic_name;
  auto pub = std::make_shared<PubState>();
  pub->id = next_pub_id++;
  pub->target_count = targets.size();
  if (targets.empty()) {
    // Zero targets complete immediately: no task, no chain-tail installed.
    trace_dispatch()->debug("pub {} on '{}': serial delivery, no targets", pub->id, topic);
    pub_complete(pub);
    return pub;
  }

  Topic& frame_topic = topic_for(topic);
  pub->topic_view = frame_topic.name_view;
  pub->topic = &frame_topic;
  pub->env = std::move(env);
  pub->target_subs = std::move(targets);
  pub->slots.resize(pub->target_subs.size());
  // `mine` — the chain-tail link this frame must release — is always created
  // here and never re-read from the topic later (the chain-tail capture rule in
  // AGENTS.md). Its task handle is filled in as soon as the unit exists (below),
  // because that handle is the signal a waiter awaits: a link sitting in the
  // chain with no handle yet would read as "nothing to wait for".
  auto mine = std::make_shared<ChainLink>();
  // A frame whose trigger is already satisfied reserves the tail inside the
  // publish call, so its delivery order equals the publish order and does not
  // depend on when weave first runs the task. A deferred frame must NOT reserve
  // here: an un-fired trigger would otherwise hold the topic's chain tail and
  // stall every later frame (and deadlock whenever the trigger itself depends
  // on one of them). It joins the chain at trigger time instead.
  const bool queued = trig.immediate();
  ChainLinkPtr prev;
  if (queued) {
    prev = chain_join(frame_topic, 0, mine);
    if (prev) pub->blocked_by.push_back(prev);
  }
  trace_dispatch()->debug("pub {} on '{}': serial delivery, {} target(s){}", pub->id, topic,
                          pub->target_subs.size(), queued ? "" : " (deferred trigger)");
  Topic* const topic_state = &frame_topic;
  mine->task = weave::create_task(
      std::string("shuttle-serial-") + std::string(topic),
      [this, pub, queued, trig = std::move(trig), prev, mine, topic_state]() mutable {
        Topic& t = *topic_state;
        // Keep the frame alive for the length of this unit: completion releases
        // PubState::env, and a settlement can complete the frame mid-loop.
        const std::shared_ptr<const Envelope> env = pub->env;
        std::size_t idx = 0;
        // Unit-level outcome (trigger failure / plain cancellation). Per-target
        // failures are recorded where they happen, before their settlement, so
        // a settlement that completes the frame still sees them.
        std::optional<Publication::Failure> unit_failure;
        try {
          wait_trigger(trig);
          if (!queued) {
            // Deferred frame joining the chain now. chain_join reads the tail and
            // installs ours in one step: no blocking point lies between them
            // (single-active-process invariant), so no other frame can interleave.
            prev = chain_join(t, 0, mine);
            if (prev) pub->blocked_by.push_back(prev);
          }
          await_chain(prev);
          trace_dispatch()->trace("pub {}: serial unit starts delivery ({} target(s))", pub->id,
                                  pub->slots.size());
          for (; idx < pub->slots.size(); ++idx) {
            // Revoked while this frame was queued: the target already reached
            // its terminal state, so the unit neither invokes nor settles it.
            if (pub->slots[idx].end != TargetEnd::none) continue;
            const auto& sub = pub->target_subs[idx];
            pub->slots[idx].active = true;
            Delivery result = Delivery::delivered;
            try {
              result = deliver(sub, *env, t, pub, idx);
            } catch (const weave::CancelledError&) {
              leave_target(pub, idx);
              throw;  // settled by the backfill below, as revoked or failed
            } catch (const std::exception&) {
              leave_target(pub, idx);
              record_failure(pub, failure_of(describe(sub), std::current_exception()));
              settle_target(pub, idx, TargetEnd::failed);
              continue;
            } catch (...) {
              leave_target(pub, idx);
              record_failure(pub, failure_of(describe(sub), unknown_exc()));
              settle_target(pub, idx, TargetEnd::failed);
              continue;
            }
            leave_target(pub, idx);
            settle_target(pub, idx, end_of(pub, idx, result));
          }
        } catch (const weave::CancelledError&) {
          // Nothing but revocation holds a delivery unit's handle, so a plain
          // cancellation still counts as a failure; a revoked frame records no
          // Failure (revocation is a decision, not an error).
          if (!pub->revoke_requested) unit_failure = failure_of("<delivery>", cancelled_exc());
        } catch (const std::exception&) {
          unit_failure = failure_of("<trigger>", std::current_exception());
        } catch (...) {
          unit_failure = failure_of("<trigger>", unknown_exc());
        }
        record_failure(pub, unit_failure);
        // Backfill: every target the unit never attempted reaches a terminal
        // state — revoked for a revoked frame, failed otherwise. Bounded by the
        // live slot vector: a settlement above may already have completed the
        // frame and released it.
        for (; idx < pub->slots.size(); ++idx) {
          if (pub->slots[idx].end != TargetEnd::none) continue;
          settle_target(pub, idx, backfill_end(pub, idx));
        }
        // Release the next frame regardless of outcome, to prevent chain stall
        // (harmless when a deferred frame never installed it). The release is this
        // task's terminal state, so nothing has to be cleared first: a waiter that
        // arrives after completion awaits an already-terminal task.
        if (pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
      });
  // The unit handle is what revocation cancels: `mine->task` releases the chain,
  // `units` is the target of Task::cancel. One serial frame has exactly one unit.
  pub->units.push_back(mine->task);
  track_active(pub);
  return pub;
}

// ── publish_ordered: one delivery unit per subscriber, parallel across
//    subscribers, FIFO per (topic, subscriber) ───────────────────────────────

std::shared_ptr<PubState> Broker::start_ordered(std::shared_ptr<const Envelope> env,
                                                std::vector<std::shared_ptr<Subscriber>> targets,
                                                Trigger trig) {
  const std::string_view topic = env->meta.topic_name;
  auto pub = std::make_shared<PubState>();
  pub->id = next_pub_id++;
  pub->target_count = targets.size();
  if (targets.empty()) {
    trace_dispatch()->debug("pub {} on '{}': ordered delivery, no targets", pub->id, topic);
    pub_complete(pub);
    return pub;
  }
  Topic& frame_topic = topic_for(topic);
  pub->topic_view = frame_topic.name_view;
  pub->topic = &frame_topic;
  pub->env = std::move(env);
  pub->target_subs = std::move(targets);
  pub->slots.resize(pub->target_subs.size());
  Topic* const topic_state = &frame_topic;
  // Chains are per (topic, subscriber): two frames in flight for the same
  // subscriber are serialized, and different subscribers still run in parallel
  // (a slow subscriber never delays another one's callback). Each unit hands
  // off through its own tail using the same rule as publish_serial: a frame
  // whose trigger is already satisfied reserves its tail inside the publish
  // call, so per-subscriber order equals publish order and does not depend on
  // when weave first runs the task; a deferred frame joins the chain only after
  // wait_trigger returns (the chain-tail handoff rule in AGENTS.md — reserving
  // early would let an un-fired trigger hold the tail and stall that
  // subscriber's later frames).
  const bool queued = trig.immediate();
  trace_dispatch()->debug("pub {} on '{}': ordered delivery, {} target(s){}", pub->id, topic,
                          pub->target_subs.size(), queued ? "" : " (deferred trigger)");
  for (std::size_t idx = 0; idx < pub->target_subs.size(); ++idx) {
    const auto& sub = pub->target_subs[idx];
    const int key = sub->id;
    const auto mine = std::make_shared<ChainLink>();
    ChainLinkPtr prev;
    if (queued) {
      prev = chain_join(frame_topic, key, mine);
      if (prev) pub->blocked_by.push_back(prev);
    }
    auto unit = weave::create_task(
        std::string("shuttle-ordered-") + std::string(topic),
        [this, pub, trig, sub, idx, topic_state, mine, prev, queued]() mutable {
          Topic& t = *topic_state;
          const std::shared_ptr<const Envelope> env = pub->env;
          try {
            wait_trigger(trig);
            if (!queued && !sub->removed) {
              // Deferred frame joining this subscriber's chain now. A target
              // that unsubscribed during the trigger wait needs no ordering
              // (its delivery is recorded as retired anyway), and skipping the
              // handoff keeps a dead registration from leaving a chain behind.
              prev = chain_join(t, sub->id, mine);
              if (prev) pub->blocked_by.push_back(prev);
            }
            await_chain(prev);
            // Revoked while this unit waited: the target already reached its
            // terminal state. Nothing to deliver and nothing to settle.
            if (idx >= pub->slots.size() || pub->slots[idx].end != TargetEnd::none) return;
            pub->slots[idx].active = true;
            trace_dispatch()->trace("pub {}: ordered unit starts for sub #{}", pub->id, sub->id);
            const Delivery result = deliver(sub, *env, t, pub, idx);
            leave_target(pub, idx);
            settle_target(pub, idx, end_of(pub, idx, result));
          } catch (const weave::CancelledError&) {
            leave_target(pub, idx);
            if (!pub->revoke_requested) {
              record_failure(pub, failure_of(describe(sub), cancelled_exc()));
              settle_target(pub, idx, TargetEnd::failed);
            } else {
              settle_target(pub, idx, backfill_end(pub, idx));
            }
          } catch (const std::exception&) {
            leave_target(pub, idx);
            record_failure(pub, failure_of(describe(sub), std::current_exception()));
            settle_target(pub, idx, TargetEnd::failed);
          } catch (...) {
            leave_target(pub, idx);
            record_failure(pub, failure_of(describe(sub), unknown_exc()));
            settle_target(pub, idx, TargetEnd::failed);
          }
          // Release the next frame of this chain regardless of outcome; a link
          // that was never installed is harmless. This task's terminal state is
          // the release itself, so there is no stale id to clear first.
        });
    mine->task = unit;
    pub->units.push_back(unit);
  }
  track_active(pub);
  return pub;
}

// ── publish_unordered: one delivery unit per target, no chain, no order ───────

std::shared_ptr<PubState> Broker::start_unordered(std::shared_ptr<const Envelope> env,
                                                  std::vector<std::shared_ptr<Subscriber>> targets,
                                                  Trigger trig) {
  const std::string_view topic = env->meta.topic_name;
  auto pub = std::make_shared<PubState>();
  pub->id = next_pub_id++;
  pub->target_count = targets.size();
  if (targets.empty()) {
    trace_dispatch()->debug("pub {} on '{}': unordered delivery, no targets", pub->id, topic);
    pub_complete(pub);
    return pub;
  }
  Topic& frame_topic = topic_for(topic);
  pub->topic_view = frame_topic.name_view;
  pub->topic = &frame_topic;
  pub->env = std::move(env);
  pub->target_subs = std::move(targets);
  pub->slots.resize(pub->target_subs.size());
  Topic* const topic_state = &frame_topic;
  // Deliberately no chain_join: every (frame, target) unit is independent, so
  // frames for the same subscriber may overlap and complete in any order. A
  // deferred trigger only delays each unit's own start; it holds no chain tail
  // and nothing later has to wait for it.
  trace_dispatch()->debug("pub {} on '{}': unordered delivery, {} target(s)", pub->id, topic,
                          pub->target_subs.size());
  for (std::size_t idx = 0; idx < pub->target_subs.size(); ++idx) {
    const auto& sub = pub->target_subs[idx];
    auto unit = weave::create_task(
        std::string("shuttle-unordered-") + std::string(topic),
        [this, pub, trig, sub, idx, topic_state]() mutable {
          Topic& t = *topic_state;
          const std::shared_ptr<const Envelope> env = pub->env;
          try {
            wait_trigger(trig);
            // Revoked while this unit waited: the target already reached its
            // terminal state. Nothing to deliver and nothing to settle.
            if (idx >= pub->slots.size() || pub->slots[idx].end != TargetEnd::none) return;
            pub->slots[idx].active = true;
            trace_dispatch()->trace("pub {}: unordered unit starts for sub #{}", pub->id, sub->id);
            const Delivery result = deliver(sub, *env, t, pub, idx);
            leave_target(pub, idx);
            settle_target(pub, idx, end_of(pub, idx, result));
          } catch (const weave::CancelledError&) {
            leave_target(pub, idx);
            if (!pub->revoke_requested) {
              record_failure(pub, failure_of(describe(sub), cancelled_exc()));
              settle_target(pub, idx, TargetEnd::failed);
            } else {
              settle_target(pub, idx, backfill_end(pub, idx));
            }
          } catch (const std::exception&) {
            leave_target(pub, idx);
            record_failure(pub, failure_of(describe(sub), std::current_exception()));
            settle_target(pub, idx, TargetEnd::failed);
          } catch (...) {
            leave_target(pub, idx);
            record_failure(pub, failure_of(describe(sub), unknown_exc()));
            settle_target(pub, idx, TargetEnd::failed);
          }
        });
    pub->units.push_back(unit);
  }
  track_active(pub);
  return pub;
}

// watcher plus timeout race; true = already completed, false = timed out.
bool wait_pub_timed(const std::shared_ptr<PubState>& pub, weave::duration timeout) {
  if (pub->done_flag) return true;
  check_self_blocked(pub);
  // The frame may complete between the check above and the wait: wait_wake
  // re-reads the level, so that race costs one wake-up, never a wrong answer.
  const bool done = wait_wake(pub->done_ev, weave::now() + timeout);
  trace_dispatch()->trace("pub {} on '{}': timed wait {} ({} fs)", pub->id, pub->topic_view,
                          done ? "completed" : "timed out", timeout.count());
  return done;
}

}  // namespace shuttle::detail

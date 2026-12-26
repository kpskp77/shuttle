#pragma once

// Mailbox: "wait for the next frame" instead of "let a callback handle each
// frame" — a subscription with a queue attached to it.
//
//   auto replies = shuttle::mailbox<Resp>("dev.resp");
//   auto req = shuttle::Publisher<Req>("dev.req").publish_serial(Req{...});
//   req.wait();                       // every responder's callback has returned
//   if (auto got = replies.recv(1_ms)) use(got->value, got->meta);
//
// ── What a mailbox is, and is not ───────────────────────────────────────
// A mailbox **is one subscriber** (invariant: one registration = one subscriber
// = one entry): `mailbox<T>(pattern)` expands to `subscribe<T>(pattern, nb(cb))`
// with a callback that copies the frame into the queue. It therefore joins the
// target set of every matching publication, shows up in
// Publication::subscriber_count(), receives
// honours wildcard patterns exactly like any other subscription.
// There is no third entry kind and no broker-side mailbox state.
//
// It registers the **nonblocking** entry because the internal callback only
// copies a value into a queue: it must never block, and cannot consume
// simulation time. The consequence is useful — `publish_now` fills a mailbox
// synchronously on the publisher's stack, so a request/response pair between
// nonblocking peers needs no background scheduling at all.
//
// A mailbox answers "a frame arrived"; Publication answers "every subscriber's
// callback has finished". Request/response usually wants both.
//
// ── Ordering ────────────────────────────────────────────────────────────
// This is FIFO order within one mailbox queue. A mailbox is one subscriber
// with one nonblocking entry, so no order is defined against another
// subscriber. The queue preserves the order in which this subscriber's
// callback is actually invoked:
//   · publish_serial: per topic, join order on the topic serial chain
//     (publish-call order for immediate triggers; trigger time otherwise);
//   · publish_ordered: per (topic, subscriber) chain join order (publish-call
//     order for immediate triggers; trigger time otherwise);
//   · publish_now: actual inline invocation order on publisher stacks; the
//     frame is queued before each call returns;
//   · publish_unordered: no chain and no ordering guarantee.
// Cross-flavor ordering is not promised, and neither is ordering across topics
// matched by one wildcard subscription. Subscriber registration order only
// orders different subscribers visited by one call, not items in one mailbox.
//
// ── Capacity and overflow ────────────────────────────────────────────────
// A mailbox takes its queue capacity and overflow policy at construction.
// capacity == 0 (default) is unbounded. With capacity > 0, the overflow policy
// decides what happens: drop_oldest / drop_newest / reject. There is no blocking
// overflow policy because the callback may run inside `publish_now`, where
// blocking the deliverer would deadlock the publisher. Overflow accounting is
// separate from Subscription::dropped(): the latter counts frames that did not
// reach this subscriber, while overflow counts frames that reached it and were
// then dropped from the queue (Mailbox::overflowed()); under `reject` the frame
// is instead recorded as a normal delivery Failure. Note that Mailbox::received()
// counts frames accepted into the queue, so under drop_oldest it includes frames
// that were later evicted — received() - size() is not the overflow count, and
// the two counters must be read independently.
//
// ── Lifetime ────────────────────────────────────────────────────────────
// Copies of a Mailbox share one queue (Subscription semantics). close() is
// idempotent: it unsubscribes and wakes waiters; already queued items stay
// readable, and only after the queue is drained do the blocking forms throw
// MailboxClosed. Destroying the last handle unsubscribes as well.

#include <cstddef>
#include <cstdint>
#include <deque>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/detail/trace.hpp>
#include <shuttle/detail/wait.hpp>
#include <shuttle/exception.hpp>
#include <shuttle/meta.hpp>
#include <shuttle/subscription.hpp>
#include <shuttle/types.hpp>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>
#include <weave/event.hpp>
#include <weave/sync.hpp>
#include <weave/task.hpp>
#include <weave/time.hpp>

namespace shuttle {

// What a bounded mailbox does when a frame arrives with a full queue.
// The delivery callback may run inside `publish_now`, so blocking is not a
// policy: blocking the deliverer would deadlock the publisher.
enum class OverflowPolicy {
  drop_oldest,  // drop the oldest queued item and count it
  drop_newest,  // drop the incoming item and count it
  reject,       // throw MailboxOverflowError: the delivery is recorded as a
                // subscriber Failure (visible in Publication::failures() and in
                // the failed component of dropped())
};

// One queued frame: a copy of the payload plus the metadata of the publication
// that carried it (topic / type_tag / seq / stamp).
template <typename T>
struct MailboxItem {
  T value;
  Meta meta;
};

namespace detail {

struct MailboxAccess;  // named construction channel, defined below

// Queue + wake event shared by all copies of one mailbox handle.
template <typename T>
struct MailboxState {
  MailboxState(std::size_t mailbox_capacity, OverflowPolicy policy, std::string mailbox_pattern)
      : capacity(mailbox_capacity), overflow(policy), pattern(std::move(mailbox_pattern)) {}

  std::deque<MailboxItem<T>> items;
  weave::Event not_empty;    // level-triggered: "the queue is non-empty"
  std::size_t capacity = 0;  // 0 = unbounded
  OverflowPolicy overflow = OverflowPolicy::drop_oldest;
  std::string pattern;  // diagnostics only: the pattern this queue subscribes to
  bool closed = false;
  std::uint64_t received = 0;
  std::uint64_t overflowed = 0;
};

// Called from the delivery path: push one frame, never block.
template <typename T>
void mailbox_push(MailboxState<T>& st, T value, const Meta& meta) {
  if (st.closed) return;  // closed: no new frames (queued ones stay readable)
  if (st.capacity != 0 && st.items.size() >= st.capacity) {
    switch (st.overflow) {
      case OverflowPolicy::drop_oldest:
        trace_mailbox()->debug(
            "mailbox '{}': queue full (capacity {}), dropping the oldest frame (overflowed {})",
            st.pattern, st.capacity, st.overflowed + 1);
        st.items.pop_front();
        ++st.overflowed;
        break;
      case OverflowPolicy::drop_newest:
        ++st.overflowed;
        trace_mailbox()->debug(
            "mailbox '{}': queue full (capacity {}), dropping the newest frame (overflowed {})",
            st.pattern, st.capacity, st.overflowed);
        return;
      case OverflowPolicy::reject:
        trace_mailbox()->debug("mailbox '{}': queue full (capacity {}), rejecting the frame",
                               st.pattern, st.capacity);
        throw MailboxOverflowError("shuttle: mailbox overflowed (capacity " +
                                   std::to_string(st.capacity) + ")");
    }
  }
  st.items.push_back(MailboxItem<T>{std::move(value), meta});
  ++st.received;
  st.not_empty.set();
}

template <typename T>
MailboxItem<T> mailbox_pop(MailboxState<T>& st) {
  MailboxItem<T> item = std::move(st.items.front());
  st.items.pop_front();
  // Clear the level flag when the queue runs dry, otherwise the next wait would
  // return immediately and spin (weave's Event keeps its flag set until clear).
  if (st.items.empty()) st.not_empty.clear();
  return item;
}

// Blocking receive: no deadline.
template <typename T>
MailboxItem<T> mailbox_recv(MailboxState<T>& st) {
  while (st.items.empty()) {
    if (st.closed) throw MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)");
    st.not_empty.wait();
  }
  return mailbox_pop(st);
}

// Receive with a deadline; nullopt means "nothing arrived in time" and never
// loses a frame (a frame that arrives later stays queued).
template <typename T>
std::optional<MailboxItem<T>> mailbox_recv(const std::shared_ptr<MailboxState<T>>& st_holder,
                                           weave::duration timeout) {
  const std::optional<weave::time_point> deadline = weave::now() + timeout;
  while (st_holder->items.empty()) {
    if (st_holder->closed)
      throw MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)");
    // The queue is checked before waiting on the deadline: a frame that is already there is
    // taken even if the deadline has passed (no frame is lost to a timeout).
    if (!wait_wake(st_holder->not_empty, deadline)) {
      trace_mailbox()->trace("mailbox '{}': receive timed out (queue {})", st_holder->pattern,
                             st_holder->items.size());
      return std::nullopt;
    }
  }
  return mailbox_pop(*st_holder);
}

}  // namespace detail

template <typename T>
class Mailbox {
public:
  Mailbox() = default;

  [[nodiscard]] bool valid() const { return static_cast<bool>(state_) && sub_.valid(); }

  // ── Receiving (synchronization composite waits through a weave::Event
  //    leaf wait: cancellable in a task context, legal ownerless) ──
  // Blocks until a frame arrives; throws MailboxClosed when the mailbox is
  // closed and its queue is drained.
  MailboxItem<T> recv() { return detail::mailbox_recv(*require_state()); }
  // nullopt = timed out (or the mailbox was closed while empty? no: closed
  // throws, same as the blocking form)
  std::optional<MailboxItem<T>> recv(weave::duration timeout) {
    return detail::mailbox_recv(require_state(), timeout);
  }

  // Non-blocking form: nullopt when nothing is queued (never throws, so a
  // polling loop can use it after close() as well).
  [[nodiscard]] std::optional<MailboxItem<T>> try_recv() {
    auto st = require_state();
    if (st->items.empty()) return std::nullopt;
    return detail::mailbox_pop(*st);
  }

  // ── State and diagnostics ──
  [[nodiscard]] std::size_t size() const { return state_ ? state_->items.size() : 0; }
  [[nodiscard]] bool closed() const { return state_ && state_->closed; }
  [[nodiscard]] std::uint64_t received() const { return state_ ? state_->received : 0; }
  [[nodiscard]] std::uint64_t overflowed() const { return state_ ? state_->overflowed : 0; }
  [[nodiscard]] std::string pattern() const { return valid() ? state_->pattern : std::string(); }

  // The underlying subscription: received() / dropped() of the subscription count frames at the
  // delivery level, complementing the queue-level counters above.
  [[nodiscard]] Subscription subscription() const { return sub_; }

  // Idempotent: unsubscribe and wake every waiter. Queued frames stay readable.
  void close() {
    if (!state_) return;
    detail::trace_mailbox()->debug("mailbox '{}': closed (queue {})", state_->pattern,
                                   state_->items.size());
    sub_.unsubscribe();
    state_->closed = true;
    state_->not_empty.set();
  }

private:
  std::shared_ptr<detail::MailboxState<T>> state_;
  Subscription sub_;

  Mailbox(std::shared_ptr<detail::MailboxState<T>> state, Subscription sub)
      : state_(std::move(state)), sub_(std::move(sub)) {}

  std::shared_ptr<detail::MailboxState<T>> require_state() const {
    if (!state_) throw std::logic_error("shuttle: empty Mailbox handle");
    return state_;
  }

  friend struct detail::MailboxAccess;
};

namespace detail {

// Named construction channel (same shape as TriggerAccess / PublicationAccess):
// the public factories below are the only way in.
struct MailboxAccess {
  template <typename T>
  static Mailbox<T> make(std::shared_ptr<MailboxState<T>> state, Subscription sub) {
    return Mailbox<T>(std::move(state), std::move(sub));
  }
};

}  // namespace detail

// Typed mailbox: one copy of T per queued frame, so T must be copy
// constructible (use mailbox_bytes for byte-only payloads). The codec
// parameter C is optional and defaults to Codec<T>: a type with a codec decodes
// frames arriving as bytes, while a type without one still receives typed C++
// frames. Pass another codec type to select a different byte layout; it never
// changes the tag.
template <typename T, typename C = Codec<T>>
Mailbox<T> mailbox(std::string pattern, std::size_t capacity = 0,
                   OverflowPolicy overflow = OverflowPolicy::drop_oldest) {
  static_assert(std::is_copy_constructible_v<T>,
                "shuttle: mailbox<T> requires a copy-constructible T; use mailbox_bytes for "
                "non-copyable payloads");
  auto state = std::make_shared<detail::MailboxState<T>>(capacity, overflow, pattern);
  auto sub = detail::sub_typed(
      std::move(pattern), detail::type_ops<T, C>(),
      [state](const void* payload, const Meta& meta) {
        detail::mailbox_push(*state, T{*static_cast<const T*>(payload)}, meta);
      },
      detail::Capability::nonblocking);
  return detail::MailboxAccess::make<T>(std::move(state), std::move(sub));
}

// Byte mailbox: the raw bytes, no codec (unregistered types, or frames
// published from SV whose type has no C++ counterpart).
inline Mailbox<std::vector<std::byte>> mailbox_bytes(
    std::string pattern, std::size_t capacity = 0,
    OverflowPolicy overflow = OverflowPolicy::drop_oldest) {
  auto state =
      std::make_shared<detail::MailboxState<std::vector<std::byte>>>(capacity, overflow, pattern);
  auto sub = detail::sub_raw(
      std::move(pattern),
      [state](const std::vector<std::byte>& bytes, const Meta& meta) {
        detail::mailbox_push(*state, bytes, meta);
      },
      detail::Capability::nonblocking);
  return detail::MailboxAccess::make<std::vector<std::byte>>(std::move(state), std::move(sub));
}

}  // namespace shuttle

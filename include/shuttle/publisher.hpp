#pragma once

// Publisher<T>: typed publish entry point for a topic, offering four
// publish flavors:
//
//   auto h = pub.publish_now(msg);         // `publish_now`: synchronous callbacks on the
//                                          // publisher's stack; never suspends
//   auto h = pub.publish_serial(msg);      // `publish_serial`: background single-chain,
//                                          // in-order callbacks; returns immediately
//   auto h = pub.publish_ordered(msg);    // `publish_ordered`: background, one task per
//                                          // subscriber, FIFO per (topic, subscriber);
//                                          // returns immediately
//   auto h = pub.publish_unordered(msg);  // `publish_unordered`: background, one task per
//                                          // target, no chain and no order; returns
//                                          // immediately
//   auto h = pub.publish_ordered(msg, after(ev));  // deferred trigger: starts only once the
//                                                     // condition holds h.wait(); wait until all
//                                                     // subscriber callbacks for this frame finish
//
// Naming rule: method names express **scheduling** only (now / serial /
// ordered / unordered); the subscriber declaration decides the **entry** (blocking /
// nonblocking) — the callback entry is chosen by the subscribe overload.
//
// One-to-many: a topic may have multiple Publisher instances publishing
// concurrently, and arbitrarily many subscribers (many-to-many); each
// Publisher instance publishes exactly one topic. Multiple Publishers may be
// bound to different types (one instance per type) — the type_tag comes from
// TypeTag<T>, never from `this` or from the codec.
//
// Codec token: the second template argument is optional and names only the
// byte codec (encode/decode), with no tag. It defaults to `Codec<T>`: a type
// with a built-in, reflected or custom codec crosses to SV or byte subscribers
// automatically, while a type without a codec still delivers to typed C++
// subscribers and fails with PublishError for SV/byte targets. Pass `void` to
// disable the codec explicitly, or another token to select a different wire
// layout. The codec never overrides the logical tag.
//
// Snapshot semantics: all four flavors copy the message and lock in the
// subscriber set at the moment of the call; later subscribe/unsubscribe calls
// do not affect this publication.
//
// Ordering guarantees:
//   · `publish_now` is strictly FIFO (executed in order on the publisher's stack);
//   · every `publish_serial` publication is queued on the per-topic serial
//     chain: repeated publications to the same topic (regardless of which
//     Publisher instance) are invoked in publish-call order;
//   · the deferred part of `publish_now` enters the same chain, so
//     "background delivery order per topic == publish call order";
//   · every `publish_ordered` publication is queued on one chain per
//     (topic, subscriber): each subscriber therefore receives consecutive
//     frames in publish-call order, while different subscribers still run in
//     parallel (a slow subscriber never delays another one). Ordering across
//     flavors is not promised: an `ordered` frame and a `serial` frame of the
//     same topic may overtake each other;
//   · `publish_unordered` installs no chain at all: every target of every
//     frame gets its own delivery task, so consecutive unordered frames for
//     the same subscriber may overlap and finish in any order. Callbacks of
//     the same subscriber must tolerate overlapping execution (they cooperate
//     on the single simulation thread and interleave only at blocking points).
//
// What a chain does NOT solve: a callback that publishes to the same topic and
// `wait()`s for it. Under `serial` that deadlocks by construction, and under
// `ordered` the inner frame queues behind the very frame that waits for it
// (per subscriber), so the same rule applies: publish without waiting, or use a
// different topic. `publish_unordered` has no such chain, so the inner frame
// runs independently and the wait can complete.
//
// Event source: Meta.topic_seq increases monotonically per topic,
// assigned by the broker (continuous across Publisher instances), so
// subscribers can distinguish frames from multiple publishers; publisher
// identity is not enforced (carry it inside the message if needed).

#include <memory>
#include <shuttle/detail/interface.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <shuttle/types.hpp>
#include <string>
#include <utility>

namespace shuttle {

template <typename T, typename C = Codec<T>>
class Publisher {
public:
  // Binds the topic to type T at construction (throws TypeMismatchError if a
  // conflicting binding already exists).
  explicit Publisher(std::string topic) : topic_(std::move(topic)) {
    detail::topic_declare(topic_, detail::type_ops<T, C>());
  }

  // publish_now: synchronously invokes subscribers with a nonblocking entry on
  // the publisher's stack; returns the frame handle. Subscribers with a
  // blocking entry are not invoked on the stack and are handled per policy:
  // defer (default) hands them to the topic's background serial chain for a
  // later invocation (covered by the handle's done()); skip drops them
  // (counted in skipped() and the skipped component of dropped); reject
  // throws CapabilityError and the frame is never published — type binding,
  // seq, and all topic state are left untouched. The two target
  // groups are partitioned by "the one entry that registration used" and do
  // not interfere with each other. If a callback throws during the
  // synchronous section: that target counts as failed, the remaining targets
  // are still attempted, the deferred section still enters the chain, and
  // only then is the first exception rethrown to the caller (no handle is
  // returned).
  // The message is taken by value on purpose: a prvalue argument (the common
  // `publish_serial(Msg{...})` form) is guaranteed-elided into the parameter by
  // C++17, and only the parameter is moved into the frame. Taking `const T&`
  // forced a full payload copy on every publish.
  Publication publish_now(T msg, NowPolicy policy = NowPolicy::defer) const {
    return detail::pub_now(topic_, std::make_shared<const T>(std::move(msg)),
                           detail::type_ops<T, C>(), policy);
  }

  // publish_serial: background single-chain, in-order callbacks (topic-level
  // FIFO). If trig is non-empty, starts only once the trigger condition holds.
  Publication publish_serial(T msg, Trigger trig = {}) const {
    return detail::pub_serial(topic_, std::make_shared<const T>(std::move(msg)),
                              detail::type_ops<T, C>(), std::move(trig));
  }

  // publish_ordered: background, one task per subscriber, FIFO per (topic,
  // subscriber), callbacks run in parallel across subscribers. If trig is
  // non-empty, starts only once the trigger condition holds.
  Publication publish_ordered(T msg, Trigger trig = {}) const {
    return detail::pub_ordered(topic_, std::make_shared<const T>(std::move(msg)),
                               detail::type_ops<T, C>(), std::move(trig));
  }

  // publish_unordered: background, one task per target, no chain and no order
  // guarantee; every target and every frame runs independently. If trig is
  // non-empty, each unit starts once the trigger condition holds.
  Publication publish_unordered(T msg, Trigger trig = {}) const {
    return detail::pub_unordered(topic_, std::make_shared<const T>(std::move(msg)),
                                 detail::type_ops<T, C>(), std::move(trig));
  }

  [[nodiscard]] const std::string& topic() const noexcept { return topic_; }

private:
  std::string topic_;
};

}  // namespace shuttle

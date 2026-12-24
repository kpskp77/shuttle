#pragma once

// Subscription: subscription handle (shared semantics — copies refer to the
// same subscription; the last handle's destructor unsubscribes automatically).
//
// The two overloads of subscribe<T> each declare one mutually exclusive entry
// (one registration = one entry):
//   subscribe<T>(pattern, cb)     — blocking entry (SV export task, may consume
//                                  simulation time): invoked by the delivery
//                                  units of `serial`/`ordered`/`unordered` and by the
//                                  deferred section of `publish_now`
//   subscribe<T>(pattern, nb(cb)) — nonblocking entry (SV export function, zero
//                                  delay): invoked synchronously on the
//                                  publisher's stack by `publish_now`, and
//                                  also by `serial`/`ordered`/`unordered`
// To have both entries on the same object, register twice (two independent
// subscribers, two handles, each unsubscribed separately).
//
// Topic patterns support wildcards: "uart0.*" matches a single level;
// "uart0.>" matches at least one further level (does not match "uart0"
// itself). Each level is either a plain level, a "*" occupying a whole
// level, or a ">" occupying a whole level and only allowed as the last one;
// empty levels, the empty string, "a.>.b", and "a.rx*" all throw
// TopicPatternError (names used for publish/declare must not contain
// wildcards at all). A topic may have multiple subscribers (many-to-many);
// each subscriber independently receives every published frame.

#include <cstdint>
#include <memory>
#include <shuttle/detail/interface.hpp>
#include <shuttle/meta.hpp>
#include <shuttle/types.hpp>
#include <string>
#include <type_traits>
#include <utility>

namespace shuttle {

namespace detail {
struct SubscriptionState;
}  // namespace detail

class Subscription {
public:
  Subscription() = default;
  // Shared semantics: copy/move do not duplicate the underlying subscription;
  // when the last handle is destroyed, unsubscribe() runs automatically
  ~Subscription();

  // all other member functions require this
  [[nodiscard]] bool valid() const { return static_cast<bool>(state_); }

  // Explicit unsubscribe (idempotent); no new deliveries after unsubscribing
  // (deliveries already started / already queued from a snapshot still run to
  // completion). Note: unsubscribing does NOT invalidate the handle — valid()
  // stays true and received()/dropped() remain readable, so tests and
  // diagnostics can re-check the counters after unsubscribing.
  void unsubscribe();

  // Diagnostic counters (invariant: received + dropped == number of frames
  // whose name∩type matched this subscription)
  [[nodiscard]] std::uint64_t received() const;  // frames successfully delivered
  // Frames not successfully delivered = unsubscribed-after-snapshot +
  // skipped-by-policy + failed + revoked, the sum of the four (the breakdown is
  // not on this handle: broker::topic_info() carries the retired / skipped /
  // failed components; revoked is folded into its dropped as well). The criterion
  // is "did not end with a successful callback", not "the callback never
  // ran" — the failed kind did enter the callback (and threw after receiving
  // the content). Note this **includes** skipped frames: frame-level
  // subscriber_count() does not count them, while subscriber-level dropped
  // does — "I failed to receive" must be observable.
  [[nodiscard]] std::uint64_t dropped() const;
  // Subset of dropped(): frames the publisher revoked before this subscriber
  // finished them — never started, or active in the callback when the
  // revocation was accepted (that target settles revoked whatever the callback
  // then did). Kept apart from failed, because "the publisher withdrew the
  // frame" and "the attempt failed" are different facts.
  [[nodiscard]] std::uint64_t revoked() const;

private:
  // Constructed by detail::sub_typed / sub_raw; the state lives under src/ and
  // is only forward-declared here.
  explicit Subscription(std::shared_ptr<detail::SubscriptionState> state)
      : state_(std::move(state)) {}

  std::shared_ptr<detail::SubscriptionState> state_;

  friend Subscription detail::sub_typed(std::string, const detail::TypeOps*, detail::ErasedCallback,
                                        detail::Capability, detail::ErasedCallback);
  friend Subscription detail::sub_raw(std::string, ByteCallback, detail::Capability, ByteCallback);
};

// ── Typed subscription ──────────────────────────────────────────────────
// Callback signature: void(const T&, const Meta&)
// The codec parameter C is optional and defaults to Codec<T>: a type with a
// built-in, reflected or custom codec decodes frames arriving from SV or byte
// publishers automatically, while a type without a codec still receives typed
// C++ frames and fails to decode cross-language frames. Pass `void` to disable
// the codec explicitly, or another token to select a different wire layout.
// The codec never changes the tag.
template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, F&& cb) {
  static_assert(std::is_invocable_v<F&, const T&, const Meta&>,
                "shuttle: callback signature should be void(const T&, const shuttle::Meta&)");
  return detail::sub_typed(
      std::move(pattern), detail::type_ops<T, C>(),
      [fn = std::forward<F>(cb)](const void* p, const Meta& m) mutable {
        fn(*static_cast<const T*>(p), m);
      },
      detail::Capability::blocking);
}

// Nonblocking callback (`publish_now`): the user guarantees the callback
// never blocks; see the nb() notes in types.hpp
template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, NonBlocking<F> cb) {
  static_assert(std::is_invocable_v<F&, const T&, const Meta&>,
                "shuttle: callback signature should be void(const T&, const shuttle::Meta&)");
  return detail::sub_typed(
      std::move(pattern), detail::type_ops<T, C>(),
      [fn = std::move(cb.fn)](const void* p, const Meta& m) mutable {
        fn(*static_cast<const T*>(p), m);
      },
      detail::Capability::nonblocking);
}

// `cb` receives frames exactly like subscribe<T>; `on_cleanup` is the
// registration's cleanup hook: when a frame targeting this subscriber is
// revoked while its callback is running, the revoking process calls
// on_cleanup(payload, meta) with the same pair `cb` received, before the
// delivery task is cancelled at its next in-weave blocking point.
//
// The hook is the only cleanup a cancelled callback can rely on, so it must
// release whatever the callback acquired (queued items, semaphores, scoreboard
// entries) and must be idempotent (a frame may be revoked twice, or revoked
// after the callback finished). It may also run while the callback keeps
// running: out-of-weave blocking is not interrupted until a later blocking
// point, and a shielded span itself is never interrupted — a callback awaiting
// its proxy is interrupted at the await while the span finishes underneath
// (see `docs/concepts.md`, "Revoking a frame in flight"). It runs in
// the *revoking* process: it must not block and must not throw (a throw is
// recorded as a Failure and the target settles as failed).
//
// This registration is blocking, and only a blocking registration can carry this
// hook; why that follows from cancellation (and not from the registration
// surface) is in `docs/architecture.md`, "Revocation is a decision taken while the
// frame is in flight". One registration = one entry still holds: this overload is
// just subscribe<T> with a hook.
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, F&& cb, R&& on_cleanup) {
  static_assert(std::is_invocable_v<F&, const T&, const Meta&>,
                "shuttle: callback signature should be void(const T&, const shuttle::Meta&)");
  static_assert(std::is_invocable_v<R&, const T&, const Meta&>,
                "shuttle: cleanup hook signature should be void(const T&, const shuttle::Meta&)");
  return detail::sub_typed(
      std::move(pattern), detail::type_ops<T, C>(),
      [fn = std::forward<F>(cb)](const void* p, const Meta& m) mutable {
        fn(*static_cast<const T*>(p), m);
      },
      detail::Capability::blocking,
      [fn = std::forward<R>(on_cleanup)](const void* p, const Meta& m) mutable {
        fn(*static_cast<const T*>(p), m);
      });
}

// A nonblocking entry cannot carry a cleanup hook; reject `nb(cb)` with a
// dedicated deleted overload so the diagnostic names the actual restriction.
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;

// ── Raw-byte subscription ───────────────────────────────────────────────
// Consume the raw byte stream directly: for debugging / pass-through,
// or for topics published from SV whose type is not registered on the C++ side.
// Same two overloads as subscribe<T>: the entry follows the argument type, so
// nb(cb) is the nonblocking entry and no runtime entry flag is ever passed.
template <typename F>
Subscription subscribe_bytes(std::string pattern, F&& cb) {
  static_assert(std::is_invocable_v<F&, const std::vector<std::byte>&, const Meta&>,
                "shuttle: byte callback signature should be void(const std::vector<std::byte>&, "
                "const shuttle::Meta&)");
  return detail::sub_raw(std::move(pattern), ByteCallback(std::forward<F>(cb)),
                         detail::Capability::blocking);
}

template <typename F>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb) {
  static_assert(std::is_invocable_v<F&, const std::vector<std::byte>&, const Meta&>,
                "shuttle: byte callback signature should be void(const std::vector<std::byte>&, "
                "const shuttle::Meta&)");
  return detail::sub_raw(std::move(pattern), ByteCallback(std::move(cb.fn)),
                         detail::Capability::nonblocking);
}

// Same blocking-only cleanup contract as subscribe<T>, with the byte-callback
// signature for both `cb` and `on_cleanup`. The hook receives the same encoded
// byte stream `cb` received: typed frames are encoded first, raw frames are
// passed through as-is.
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, F&& cb, R&& on_cleanup) {
  static_assert(std::is_invocable_v<F&, const std::vector<std::byte>&, const Meta&>,
                "shuttle: byte callback signature should be void(const std::vector<std::byte>&, "
                "const shuttle::Meta&)");
  static_assert(std::is_invocable_v<R&, const std::vector<std::byte>&, const Meta&>,
                "shuttle: cleanup hook signature should be void(const std::vector<std::byte>&, "
                "const shuttle::Meta&)");
  return detail::sub_raw(std::move(pattern), ByteCallback(std::forward<F>(cb)),
                         detail::Capability::blocking, ByteCallback(std::forward<R>(on_cleanup)));
}

// A nonblocking entry cannot carry a cleanup hook; reject `nb(cb)` with a
// dedicated deleted overload so the diagnostic names the actual restriction.
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;

}  // namespace shuttle

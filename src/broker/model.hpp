#pragma once

// Shared data model of the broker (not installed).
//
// This header only describes frames, subscribers, topics, and publication
// state. It contains no Broker operations and depends on no simulation
// backend or external language. The broker core and the shared external facade
// share these types via broker/broker.hpp.

#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/exception.hpp>
#include <shuttle/publication.hpp>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>
#include <weave/event.hpp>
#include <weave/task.hpp>

namespace shuttle::detail {

namespace xlang {
struct Language;
}

// ── Message envelope: immutable snapshot of one publication ─────────────
struct Envelope {
  std::shared_ptr<const void> payload;  // typed: T; raw byte stream: std::vector<std::byte>
  const TypeOps* ops;                   // &raw_ops for raw byte streams
  mutable std::shared_ptr<const std::vector<std::byte>> encoded;  // cross-language encoding cache
  Meta meta;
};

// Operation table for raw byte streams (published externally with no C++ type
// bound to the topic): encode is an identity copy, decode is missing (the
// frame cannot be materialized as a C++ type).
//
// inline: `&raw_ops` is the sole discriminator for "is this frame a pure byte
// stream"; every TU must see the same instance.
inline const TypeOps raw_ops{
    "", [](const void* p) { return *static_cast<const std::vector<std::byte>*>(p); }, nullptr};

// Return the envelope's byte-stream representation (used for cross-language
// delivery and byte subscribers), cached per envelope.
inline const std::vector<std::byte>& envelope_bytes(const Envelope& env) {
  if (!env.encoded) {
    if (!env.ops || !env.ops->encode)
      throw PublishError("shuttle: type of topic " + std::string(env.meta.topic_name) +
                         " is not encodable; cannot deliver to SV/byte subscribers");
    env.encoded =
        std::make_shared<const std::vector<std::byte>>(env.ops->encode(env.payload.get()));
  }
  return *env.encoded;
}

// ── Subscriber ───────────────────────────────────────────────────────────
// One registration has exactly one entry: cap is decided by the function
// called at registration (the one-registration-one-entry rule in AGENTS.md).
enum class SubKind { typed, bytes, external };

// Internal callback over the immutable frame. Subscription adapters convert
// typed and byte callbacks into this shape, so the broker dispatches both
// without knowing which payload view the user registered for. External
// subscribers use the external handle and leave it empty.
using EnvelopeCallback = std::function<void(const Envelope&)>;

struct Subscriber {
  int id = 0;
  std::string pattern;  // subscription pattern (may contain wildcards)
  // Cached "pattern has no wildcard" fact, decided once at registration. The
  // hottest routing step (match_subs / now_preflight) can then compare strings
  // directly instead of re-scanning every segment of every pattern per frame.
  bool literal = false;
  SubKind kind = SubKind::typed;
  Capability cap = Capability::blocking;
  std::string filter_tag;  // type filter ("" = any); the tag of T for typed subscriptions
  // kind == typed: the operation table of the subscribed type (used to bind a
  // type to topics that have none yet, based on the subscriber's type)
  const TypeOps* ops = nullptr;
  // kind == typed/bytes: the callback over the envelope (the subscription
  // adapter applies the typed or byte payload view)
  EnvelopeCallback on_message;
  // kind == external: the language table that owns this registration, and its
  // opaque language-side handle (SV = registry id), passed back verbatim at
  // dispatch time. Different external languages coexist, so both are stored.
  const xlang::Language* language = nullptr;
  int handle = 0;
  // The snapshot still holds a shared_ptr, so the object may stay alive after
  // unsubscribing; `removed` decides whether in-flight frames still enter the callback.
  bool removed = false;
  // The three kinds of "unsuccessful delivery" are accounted separately:
  // retiring is the subscriber's decision, skipping is the publisher's policy,
  // failing is a failure.
  std::uint64_t received = 0;
  std::uint64_t retired = 0;
  std::uint64_t skipped = 0;
  std::uint64_t failed = 0;
  std::uint64_t revoked = 0;
  [[nodiscard]] std::uint64_t dropped() const { return retired + skipped + failed + revoked; }

  // ── Cleanup hook (one per registration) ────────────────────────────────
  // `kind == external`: the hook lives on the language side (the language
  // table's revoke), so only the flag is set here. `kind != external`: `on_cleanup` is the
  // registration's cleanup callback, called synchronously by
  // Broker::revoke_pub before the delivery task is cancelled. Either way the
  // hook must be idempotent and must not block (it runs inside the revoking
  // process, not in the cancelled one).
  bool has_cleanup = false;
  EnvelopeCallback on_cleanup;
};

// Terminal state of one target of one publication. `none` = not settled yet;
// every target reaches exactly one of the others (the terminal-state rule in
// AGENTS.md).
enum class TargetEnd : std::uint8_t { none, delivered, retired, failed, revoked };

// One target's delivery state, parallel to PubState::target_subs. `active`
// means the callback has been entered and not yet returned, i.e. the only
// state in which revoking has to invoke the cleanup hook and cancel the unit.
struct TargetSlot {
  TargetEnd end = TargetEnd::none;
  bool active = false;
  // The revocation was accepted while this target was `active`: the target
  // settles revoked whatever its callback then does, so this fact outlives the
  // revoking call and is read by `deliver` when the callback returns. Set by
  // Broker::revoke_pub for every slot that was active at that moment.
  bool revoke_seen = false;
  // The cleanup hook failed (a C++ hook threw or an SV hook returned nonzero):
  // the target still settles, but as failed (and the failure is recorded as
  // one Failure of the frame), because a half-released callback is a failure,
  // not a clean revocation.
  bool cleanup_failed = false;
};

// Outcome of one delivery; failures are reported via exceptions and accounted
// uniformly by the delivery unit. `revoked` means the frame was revoked while
// this target was inside its callback: revocation outranks completion, so a
// callback that returns normally afterwards (ran through out-of-weave blocking
// or a `weave::shield` span, observed the cleanup hook and stopped early, or
// swallowed the CancelledError) still settles revoked. Neither language can declare it.
enum class Delivery { delivered, retired, revoked };

// One link of an ordered delivery chain: the delivery task whose reaching a
// terminal state releases the next frame. The handle is recorded once, from the
// one `weave::create_task` returns, so the waiter never has to guess "who holds
// the chain I am queued behind" — and the release signal is weave's own per-task
// event (`Task::await`), not a second event kept in step with it by hand.
struct ChainLink {
  weave::Task task;
};
using ChainLinkPtr = std::shared_ptr<ChainLink>;

// ── Topic ─────────────────────────────────────────────────────────────────
struct Binding {
  std::string tag;     // type tag (raw binding = SV type_tag)
  const TypeOps* ops;  // points to raw_ops for a raw binding
};

struct Topic {
  std::string_view name_view;  // view of this topic's key in `topics` (never erased), for Meta
  // Unbound = byte-stream-only publications; the optional makes "bound but
  // without an operation table" inexpressible.
  std::optional<Binding> binding;
  std::uint64_t seq = 0;
  std::uint64_t published = 0;
  std::uint64_t delivered = 0;
  std::uint64_t retired = 0;
  std::uint64_t skipped = 0;
  std::uint64_t failed = 0;
  std::uint64_t revoked = 0;
  std::uint64_t deferred = 0;
  [[nodiscard]] std::uint64_t dropped() const { return retired + skipped + failed + revoked; }
  // Tail of the background serial chain shared by publish_serial and publish_now(defer).
  // Held by pointer (not by value) so that a waiter awaits the very task it read
  // from the link; an empty tail means nothing is in flight on this chain.
  ChainLinkPtr chain;
  // Tail of each subscriber's ordered chain, keyed by Subscriber::id (ids
  // are never reused). publish_ordered hands off through one chain per
  // (topic, subscriber), so a subscriber sees its own frames in publish order
  // while different subscribers still run in parallel. Not used by
  // publish_serial: the two flavors keep independent order and must not
  // overtake each other's promises. Erased when the subscriber is removed
  // (Broker::remove_sub) — a dead registration must not leave its chain behind.
  std::unordered_map<int, ChainLinkPtr> sub_chains;
};

// ── Publication state ────────────────────────────────────────────────────
struct PubState {
  int id = 0;
  // Topic name for diagnostics (a view of the `topics` key, never erased).
  std::string_view topic_view;
  // Chain links this frame is queued behind, one per target subscriber. Used to
  // diagnose "the task that awaits this frame is the task that holds its chain"
  // (see detail::check_self_blocked).
  std::vector<ChainLinkPtr> blocked_by;
  // All completion counters are per target subscriber, not per delivery unit.
  std::size_t target_count = 0;
  std::size_t finished = 0;
  std::size_t skipped = 0;
  std::size_t deferred = 0;
  std::size_t retired = 0;
  std::size_t revoked = 0;
  // Revocation state: `revoke_requested` is the latch that makes "who settles
  // this target" unambiguous (once set, every unsettled target becomes
  // revoked, never failed). Set only by Broker::revoke_pub.
  bool revoke_requested = false;
  // The frame and its owners: the hook payload (`env`), the target snapshot
  // (`target_subs` + `slots`, parallel) and the delivery units this frame owns
  // (`units`, one for serial, one per target for ordered). All of it is
  // released by pub_complete: no delivery can start after completion, and a
  // unit cancelled while waiting only walks the backfill path afterwards.
  std::shared_ptr<const Envelope> env;
  Topic* topic = nullptr;  // owning topic (map nodes are stable), null for zero-target frames
  std::vector<std::shared_ptr<Subscriber>> target_subs;
  std::vector<TargetSlot> slots;
  // The task currently running this frame's synchronous publish_now section, or
  // -1 when the frame is not in that section. 0 means "no task context" (an SV
  // zero-delay callback). A batch wait must not include a frame it is itself
  // delivering; this field and `units` are the two delivery-stack sources the
  // diagnosis checks.
  int sync_owner = -1;
  std::vector<weave::Task> units;
  // publish_now(defer): the background serial frame that owns the deferred
  // targets. Revoking this handle forwards the revocation there.
  std::shared_ptr<PubState> deferred_pub;
  bool done_flag = false;
  weave::Event done_ev;
  std::vector<Publication::Failure> failures;
  std::string first_error;  // data source for the SV-side shuttle_c_pub_error_
  // Completion-time callbacks (the SV-side shuttle_c_wait_pub_ uses them to
  // wake parked SV processes)
  std::vector<std::function<void()>> on_complete;
};

}  // namespace shuttle::detail

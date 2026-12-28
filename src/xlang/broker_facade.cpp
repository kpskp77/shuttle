// Shared external → broker facade: byte-frame publish, external-subscriber
// registration, per-pub_id queries/waits and revocation.
//
// This is the broker-facing half of every external language interface, opposite
// `xlang/xlang.hpp` (the broker → language port). It lives here rather than in
// a language directory because the work is language-neutral: preflight, envelope
// construction, target-set snapshot, serial chains and handle/id translation.
// A language adapter keeps only FFI type conversion, its handle registry and its
// error channel. Hence this file sees broker internals (broker/broker.hpp), while
// the broker core still knows an external language only through the
// `xlang/xlang.hpp` port.
//
// Accounting semantics (who counts into what) are decided by the broker's
// settle_target / pub_complete; this file only translates handles and ids.

#include "xlang/broker_facade.hpp"

#include <algorithm>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/detail/trace.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <shuttle/types.hpp>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <weave/time.hpp>

#include "broker/broker.hpp"
#include "detail/publication.hpp"
#include "xlang/xlang.hpp"

namespace shuttle::detail {

namespace {
// Only external publications are addressable by pub_id (an adapter keeps the
// handle as an integer), so only they enter the id → PubState registry. C++
// publications retain their state through the returned Publication handle;
// registering those too would grow this map for the whole simulation with no
// reader. The insertion happens before the handle is returned to the adapter, so
// queries and pub_on_complete never observe a gap.
Publication track_pub(Publication pub) {
  if (auto state = PublicationAccess::state(pub)) Broker::get().pubs[state->id] = std::move(state);
  return pub;
}
}  // namespace

// ── External publication entries ──────────────────────────────────────────

// Frames arrive as a byte buffer owned by the adapter. Taking it by value lets
// the raw path move the buffer into the immutable envelope payload instead of
// copying it a second time; the typed path decodes from it before it is consumed.
Publication ext_pub_now(std::string_view topic, std::string_view tag, std::vector<std::byte> frame,
                        NowPolicy policy, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  // decide before building the frame: reject consumes no seq and publishes nothing
  b.now_preflight(topic, tag, policy);
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_pub()->trace("external publish_now '{}' type={} seq={} pow={} corr={}", topic, tag,
                     env->meta.topic_seq, static_cast<int>(policy), corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(
      PublicationAccess::make(b.start_now(std::move(env), std::move(targets), policy)));
}

Publication ext_pub_serial(std::string_view topic, std::string_view tag,
                           std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_pub()->trace("external publish_serial '{}' type={} seq={} corr={}", topic, tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(
      PublicationAccess::make(b.start_serial(std::move(env), std::move(targets), std::move(trig))));
}

Publication ext_pub_ordered(std::string_view topic, std::string_view tag,
                            std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_pub()->trace("external publish_ordered '{}' type={} seq={} corr={}", topic, tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(PublicationAccess::make(
      b.start_ordered(std::move(env), std::move(targets), std::move(trig))));
}

Publication ext_pub_unordered(std::string_view topic, std::string_view tag,
                              std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_pub()->trace("external publish_unordered '{}' type={} seq={} corr={}", topic, tag,
                     env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(PublicationAccess::make(
      b.start_unordered(std::move(env), std::move(targets), std::move(trig))));
}

int pub_id(const Publication& p) {
  if (!p.valid()) return kNoPub;
  const std::shared_ptr<PubState> pub = PublicationAccess::state(p);
  return pub ? pub->id : kNoPub;
}

// ── External subscription lifecycle ───────────────────────────────────────

void ext_sub(const xlang::Language& language, std::string pattern, Capability cap,
             std::string type_tag, int handle, bool has_cleanup) {
  Broker& b = Broker::get();
  if (has_cleanup && cap != Capability::blocking)
    throw std::invalid_argument(
        "shuttle: a cleanup hook is only available on a blocking subscription entry");
  Broker::check_pattern(pattern);
  if (!type_tag.empty() && !Broker::has_wildcard(pattern)) b.bind_topic_tag(pattern, type_tag);
  auto sub = b.register_sub(std::move(pattern), SubKind::external, cap, std::move(type_tag),
                            nullptr, {}, handle, {}, has_cleanup, &language);
  b.xlang_subs[{&language, handle}] = std::move(sub);
}

void ext_declare_topic(std::string_view topic, std::string_view tag) {
  Broker::get().bind_topic_tag(topic, tag);
}

void ext_unsub(const xlang::Language& language, int handle) {
  Broker& b = Broker::get();
  const auto it = b.xlang_subs.find({&language, handle});
  if (it == b.xlang_subs.end()) return;
  // Unlink from the active set but keep the xlang_subs entry: an external
  // subscription handle queries counters after unsubscribe, like C++ Subscription.
  b.subs.erase(std::remove(b.subs.begin(), b.subs.end(), it->second), b.subs.end());
}

long long sub_stat(const xlang::Language& language, int handle, SubStatKind kind) {
  const auto it = Broker::get().xlang_subs.find({&language, handle});
  if (it == Broker::get().xlang_subs.end()) return kUnknownSub;
  const Subscriber& sub = *it->second;
  switch (kind) {
    case SubStatKind::received:
      return static_cast<long long>(sub.received);
    case SubStatKind::dropped:
      return static_cast<long long>(sub.dropped());
    case SubStatKind::revoked:
      return static_cast<long long>(sub.revoked);
  }
  return kUnknownSub;  // unreachable (enum fully covered)
}

namespace {

// Fetch the publication state by id (unknown id = nullptr): the single shared entry point for the
// facade functions below, so they need not each repeat find + end-check.
std::shared_ptr<PubState> pub_of(int pub_id) {
  Broker& b = Broker::get();
  const auto it = b.pubs.find(pub_id);
  return it != b.pubs.end() ? it->second : nullptr;
}

}  // namespace

// ── Revocation ────────────────────────────────────────────────────────────

int pub_revoke(int pub_id) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return kUnknownPub;
  return Broker::get().revoke_pub(pub) ? 1 : 0;
}

bool pub_revoking(int pub_id) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  return pub && pub->revoke_requested;
}

std::size_t revoke_topic(std::string_view pattern) {
  return Broker::get().revoke_matching(pattern, /*all=*/false);
}

std::size_t revoke_all() {
  return Broker::get().revoke_matching({}, /*all=*/true);
}

// ── Batch completion barriers ─────────────────────────────────────────────

std::size_t wait_topic(std::string_view pattern) {
  return Broker::get().wait_matching(pattern, /*all=*/false);
}

bool wait_topic(std::string_view pattern, weave::duration timeout) {
  return Broker::get().wait_matching(pattern, /*all=*/false, timeout);
}

std::size_t wait_all() {
  return Broker::get().wait_matching({}, /*all=*/true);
}

bool wait_all(weave::duration timeout) {
  return Broker::get().wait_matching({}, /*all=*/true, timeout);
}

void quiesce_topic(std::string_view pattern) {
  Broker::get().quiesce_matching(pattern, /*all=*/false);
}

bool quiesce_topic(std::string_view pattern, weave::duration timeout) {
  return Broker::get().quiesce_matching(pattern, /*all=*/false, timeout);
}

void quiesce_all() {
  Broker::get().quiesce_matching({}, /*all=*/true);
}

bool quiesce_all(weave::duration timeout) {
  return Broker::get().quiesce_matching({}, /*all=*/true, timeout);
}

// ── Publication queries and completion tracking ───────────────────────────

bool pub_done(int pub_id) {
  const auto pub = pub_of(pub_id);
  return pub && pub->done_flag;
}

std::string pub_error(int pub_id) {
  const auto pub = pub_of(pub_id);
  return pub ? pub->first_error : std::string("shuttle: unknown pub_id");
}

long long pub_stat(int pub_id, PubStatKind kind) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return kUnknownPub;
  switch (kind) {
    case PubStatKind::target_count:
      return static_cast<long long>(pub->target_count);
    case PubStatKind::finished:
      return static_cast<long long>(pub->finished);
    case PubStatKind::skipped:
      return static_cast<long long>(pub->skipped);
    case PubStatKind::deferred:
      return static_cast<long long>(pub->deferred);
    case PubStatKind::retired:
      return static_cast<long long>(pub->retired);
    case PubStatKind::revoked:
      return static_cast<long long>(pub->revoked);
  }
  return kUnknownPub;  // unreachable (enum fully covered)
}

std::optional<PubLifecycle> pub_state(int pub_id) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return std::nullopt;
  if (!pub->done_flag) return PubLifecycle::running;
  return pub->failures.empty() ? PubLifecycle::done : PubLifecycle::done_with_failures;
}

void pub_check_self_blocked(int pub_id) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return;
  check_self_blocked(pub);
}

void pub_on_complete(int pub_id, std::function<void()> fn) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return;
  if (pub->done_flag) {
    fn();
    return;
  }
  pub->on_complete.push_back(std::move(fn));
}

}  // namespace shuttle::detail

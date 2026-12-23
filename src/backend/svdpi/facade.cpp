// svdpi backend: external facade — byte-frame publish, external-subscriber
// registration, per-pub_id queries/waits.
//
// This is the "FFI entry" half of the broker, opposite
// `backend/backend.hpp` (the broker→SV exit direction). svdpi is the only
// backend in this repository with an FFI channel (systemc has no external
// subscribers and there will never be a second FFI caller), so it lives in the
// svdpi directory and the systemc build does not compile this file. The price
// is that the svdpi directory sees broker internals (broker/broker.hpp) — an
// explicitly accepted, permanent asymmetry; the systemc backend still knows
// the broker only through the `backend/backend.hpp` narrow port.
//
// A separate file rather than being merged into dpi.cpp: everything here is
// broker orchestration (preflight / envelope / target-set snapshot / serial
// chain), while dpi.cpp only does DPI-C type translation — the two abstraction
// layers are not mixed.
//
// The two name families:
//   ext_*  = actions coming in from an external caller (frames from outside,
//            subscribers living outside);
//   pub_*  = handle queries/waits by pub_id.
//
// Accounting semantics (who counts into what) are decided by the broker's
// settle_target / pub_complete; this file only does the "handle ↔ id"
// translation and error reporting. The namespace stays shuttle::detail:
// declarations are in svdpi_internal.hpp and dpi.cpp calls them as detail::*.

#include <algorithm>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/detail/trace.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <weave/time.hpp>

#include "broker/broker.hpp"
#include "detail/publication.hpp"
#include "svdpi_internal.hpp"

namespace shuttle::detail {

namespace {
// Per-process most-recent error message (data source for shuttle_c_last_error_;
// the single-active-process guarantee makes locking unnecessary).
std::string g_last_error;

// Only external publications are addressable by pub_id (the SV side keeps the
// handle as an int), so only they enter the id → PubState registry. C++
// publications retain their state through the returned Publication handle;
// registering those too would grow this map for the whole simulation with no
// reader. The insertion happens before the handle is returned to SV, so
// pub_wait/pub_on_complete never observe a gap.
Publication track_pub(Publication pub) {
  if (auto state = PublicationAccess::state(pub)) Broker::get().pubs[state->id] = std::move(state);
  return pub;
}

// SV's registration selector (1 = `shuttle_subscribe`, 2 = `shuttle_subscribe_nb`) →
// Capability. Precisely one of the two: never a set of bits, and never "none" —
// the entry is a property of the registering call, not of the runtime
// (the one-registration-one-entry rule in AGENTS.md). nullopt = a value the
// protocol does not define.
std::optional<Capability> capability_of(int caps) {
  switch (caps) {
    case 1:
      return Capability::blocking;
    case 2:
      return Capability::nonblocking;
    default:
      return std::nullopt;
  }
}
}  // namespace

void set_last_error(std::string msg) {
  g_last_error = std::move(msg);
}
const std::string& last_error() {
  return g_last_error;
}

// ── External entry facade (errors reported via set_last_error + return code/exception) ──

// Frames arrive as a byte buffer owned by the caller (dpi.cpp's read_payload).
// Taking it by value lets the raw path move the buffer into the immutable
// envelope payload instead of copying it a second time; the typed path decodes
// from it before it is consumed.
Publication ext_pub_now(std::string_view topic, std::string_view tag, std::vector<std::byte> frame,
                        NowPolicy policy, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  // decide before building the frame: reject consumes no seq / refreshes no retained
  b.now_preflight(topic, tag, policy);
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_svdpi()->trace("sv publish_now '{}' type={} seq={} pow={} corr={}", topic, tag,
                       env->meta.topic_seq, static_cast<int>(policy), corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(
      PublicationAccess::make(b.start_now(std::move(env), std::move(targets), policy)));
}

Publication ext_pub_serial(std::string_view topic, std::string_view tag,
                           std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_svdpi()->trace("sv publish_serial '{}' type={} seq={} corr={}", topic, tag,
                       env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(
      PublicationAccess::make(b.start_serial(std::move(env), std::move(targets), std::move(trig))));
}

Publication ext_pub_ordered(std::string_view topic, std::string_view tag,
                            std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_svdpi()->trace("sv publish_ordered '{}' type={} seq={} corr={}", topic, tag,
                       env->meta.topic_seq, corr_id);
  auto targets = b.match_subs(topic, env->meta.type_tag);
  return track_pub(PublicationAccess::make(
      b.start_ordered(std::move(env), std::move(targets), std::move(trig))));
}

Publication ext_pub_unordered(std::string_view topic, std::string_view tag,
                              std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id) {
  Broker& b = Broker::get();
  auto env = b.make_envelope_bytes(topic, tag, std::move(frame), corr_id);
  trace_svdpi()->trace("sv publish_unordered '{}' type={} seq={} corr={}", topic, tag,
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

int ext_sub(std::string pattern, int caps, std::string type_tag, int handle, bool has_cleanup) {
  try {
    Broker& b = Broker::get();
    // One registration = one entry: caps must be exactly 1 (`shuttle_subscribe`) or 2
    // (`shuttle_subscribe_nb`). Any other value is undefined — otherwise `now`
    // and `serial`/`ordered`/`unordered` would take different entries for the same
    // subscriber, violating the one-registration-one-entry rule; rejected
    // outright.
    const std::optional<Capability> entry = capability_of(caps);
    if (!entry)
      throw std::invalid_argument(
          "shuttle: subscription capability must be exactly one bit (blocking=1 / nonblocking=2)");
    if (has_cleanup && *entry != Capability::blocking)
      throw std::invalid_argument(
          "shuttle: a cleanup hook is only available on a blocking subscription entry");
    Broker::check_pattern(pattern);
    if (!type_tag.empty() && !Broker::has_wildcard(pattern)) b.bind_topic_tag(pattern, type_tag);
    auto sub = b.register_sub(std::move(pattern), SubKind::external, *entry, std::move(type_tag),
                              nullptr, {}, handle, {}, has_cleanup);
    b.external_subs[handle] = std::move(sub);
    return kFacadeOk;
  } catch (const std::exception& e) {
    // The reason travels to SV through the last-error channel and is logged there
    // by `shuttle_register_` on `shuttle.sub`; this path adds no second line.
    set_last_error(e.what());
    return kFacadeError;
  }
}

void ext_declare_topic(std::string_view topic, std::string_view tag) {
  Broker::get().bind_topic_tag(topic, tag);
}

void ext_unsub(int handle) {
  Broker& b = Broker::get();
  const auto it = b.external_subs.find(handle);
  if (it == b.external_subs.end()) return;
  // Unlink from the active set but keep the external_subs entry: the SV handle
  // queries counters after unsubscribe, like C++ Subscription.
  b.subs.erase(std::remove(b.subs.begin(), b.subs.end(), it->second), b.subs.end());
}

long long sub_stat(int handle, int kind) {
  const auto it = Broker::get().external_subs.find(handle);
  if (it == Broker::get().external_subs.end() || kind < code_of(SubStatKind::received) ||
      kind > code_of(SubStatKind::revoked))
    return kUnknownSub;
  const Subscriber& sub = *it->second;
  switch (static_cast<SubStatKind>(kind)) {
    case SubStatKind::received:
      return static_cast<long long>(sub.received);
    case SubStatKind::dropped:
      return static_cast<long long>(sub.dropped());
    case SubStatKind::revoked:
      return static_cast<long long>(sub.revoked);
  }
  return kUnknownSub;  // unreachable (range validated, enum fully covered)
}

namespace {

// Fetch the publication state by id (unknown id = nullptr): the single shared entry point for the
// five facade functions below, so they need not each repeat find + end-check.
std::shared_ptr<PubState> pub_of(int pub_id) {
  Broker& b = Broker::get();
  const auto it = b.pubs.find(pub_id);
  return it != b.pubs.end() ? it->second : nullptr;
}

}  // namespace

bool pub_done(int pub_id) {
  const auto pub = pub_of(pub_id);
  return pub && pub->done_flag;
}

std::string pub_error(int pub_id) {
  const auto pub = pub_of(pub_id);
  return pub ? pub->first_error : std::string("shuttle: unknown pub_id");
}

void pub_wait(int pub_id, std::int64_t timeout_fs, int* status) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) {
    trace_svdpi()->debug("sv wait: unknown pub_id {}", pub_id);
    set_last_error("shuttle: unknown pub_id " + std::to_string(pub_id));
    *status = code_of(WaitStatus::failed);
    return;
  }
  trace_svdpi()->trace("sv wait: pub {} (timeout {} fs)", pub_id, timeout_fs);
  if (timeout_fs <= 0) {  // the protocol spells "no deadline" as 0
    pub->done_ev.wait();
  } else if (!wait_pub_timed(pub, weave::duration(timeout_fs))) {
    *status = code_of(WaitStatus::timeout);
    return;
  }
  *status = code_of(pub->failures.empty() ? WaitStatus::ok : WaitStatus::failed);
}

long long pub_stat(int pub_id, int kind) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  // The protocol value is a bare int: validate the range before converting to
  // the enum; out-of-range and unknown pub_id share the same answer.
  if (!pub || kind < code_of(PubStatKind::target_count) || kind > code_of(PubStatKind::revoked))
    return kUnknownPub;
  switch (static_cast<PubStatKind>(kind)) {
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
  return kUnknownPub;  // unreachable (range validated, enum fully covered)
}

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

int pub_state(int pub_id) {
  const std::shared_ptr<PubState> pub = pub_of(pub_id);
  if (!pub) return kUnknownPub;
  if (!pub->done_flag) return code_of(PubLifecycle::running);
  return code_of(pub->failures.empty() ? PubLifecycle::done : PubLifecycle::done_with_failures);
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

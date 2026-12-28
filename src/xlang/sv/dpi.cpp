// SV external interface (DPI): the SV-side import surface (`shuttle_c_*`;
// definitions in docs/xlang.md).
//
// Only "DPI-C type ↔ C++ type" translation and error reporting happen here;
// no broker state is held. Broker orchestration lives in the shared external
// facade `xlang/broker_facade.hpp` (implemented in broker_facade.cpp).
// The `detail::xlang::Language` table (SV dispatch / retired hit / revoke)
// is in bridge.cpp.

#include <svdpi.h>

#include <cstdint>
#include <cstring>
#include <memory>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/requester.hpp>
#include <shuttle/trigger.hpp>
#include <shuttle/types.hpp>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <weave/event.hpp>
#include <weave/sv.hpp>
#include <weave/task.hpp>
#include <weave/time.hpp>

#include "detail/trigger.hpp"
#include "sv_internal.hpp"
#include "xlang/broker_facade.hpp"
#include "xlang/xlang.hpp"

// Deliberately no `import "DPI-C"` of weave's exports here: a consumer that
// declares weave's exports as its own imports bypasses weave's DPI backend (and
// with it the scope fixing that backend does). Everything below drives weave
// through its C++ API instead, which also means no svSetScope for weave_pkg is
// needed anywhere in shuttle — weave owns its own package's scope.

namespace {

using shuttle::detail::Capability;
using shuttle::detail::code_of;
using shuttle::detail::kUnknownPub;
using shuttle::detail::kUnknownSub;
using shuttle::detail::last_error;
using shuttle::detail::PubLifecycle;
using shuttle::detail::PubStatKind;
using shuttle::detail::set_last_error;
using shuttle::detail::SubStatKind;
using shuttle::detail::TrigKind;
using shuttle::detail::WaitStatus;

// Per-process most-recent error message (data source for shuttle_c_last_error_;
// the single-active-process guarantee makes locking unnecessary).
std::string g_last_error;

// SV's registration selector (1 = `shuttle_subscriber #(T)::sub`, 2 =
// `shuttle_subscriber #(T)::sub_nb`) → Capability. Precisely one of the two:
// never a set of bits, and never "none" — the entry is a property of the
// registering call, not of the runtime (the one-registration-one-entry rule in
// AGENTS.md). nullopt = a value the protocol does not define.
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

// Protocol strategy code → NowPolicy. The numeric values are protocol constants
// (docs/xlang.md pins NowPolicy::reject/skip/defer to SHUTTLE_NOW_* 0/1/2),
// so the code is the enum; anything else falls back to the default, defer.
shuttle::NowPolicy now_policy_of(int v) {
  switch (static_cast<shuttle::NowPolicy>(v)) {
    case shuttle::NowPolicy::reject:
    case shuttle::NowPolicy::skip:
      return static_cast<shuttle::NowPolicy>(v);
    default:
      return shuttle::NowPolicy::defer;
  }
}

// The SV-facing spelling of the two tag roles. A subscription may assert no type with "*"
// (the SV counterpart of C++ subscribe_bytes); a publication always names one type, so "*"
// there is the subscription wildcard in the wrong place. Neither accepts the empty string: a
// tag nobody wrote must be an error at the call site, never a silent wildcard. Internally the
// wildcard is still the empty `filter_tag` (see docs/architecture.md, "The target set is
// name ∩ type").
std::string subscription_tag(const char* tag) {
  if (tag == nullptr || *tag == '\0')
    throw std::invalid_argument(
        "shuttle: subscription type_tag is required; pass \"*\" to match every type");
  return std::strcmp(tag, "*") == 0 ? std::string() : std::string(tag);
}

std::string publication_tag(const char* tag) {
  if (tag == nullptr || *tag == '\0')
    throw std::invalid_argument("shuttle: publication type_tag is required");
  if (std::strcmp(tag, "*") == 0)
    throw std::invalid_argument("shuttle: \"*\" is a subscription wildcard, not a message type");
  return std::string(tag);
}

// Read a byte stream from an SV open array (byte payload[] → contiguous 8-bit elements).
// `svGetArrayPtr` hands back the canonical layout in one shot, so the copy is a single
// memcpy; the LRM allows a null pointer when the array is not in canonical form, so the
// per-element accessor stays as the fallback (same trick as `shuttle_c_frame_payload_`).
std::vector<std::byte> read_payload(const svOpenArrayHandle h) {
  if (!h) return {};
  const int n = svSize(h, 1);
  if (n <= 0) return {};
  std::vector<std::byte> out(static_cast<std::size_t>(n));
  if (const auto* src = static_cast<const char*>(svGetArrayPtr(h))) {
    std::memcpy(out.data(), src, out.size());
    return out;
  }
  for (int i = 0; i < n; ++i) {
    // SV byte is a 2-state 8-bit type; svdpi.h exposes its element type as char
    const char* p = static_cast<const char*>(svGetArrElemPtr1(h, i));
    out[static_cast<std::size_t>(i)] = static_cast<std::byte>(static_cast<unsigned char>(*p));
  }
  return out;
}

// Assemble the deferred trigger condition per protocol (trig_kind constants in
// sv/shuttle/shuttle_pkg.sv).
shuttle::Trigger build_trigger(int trig_kind, long long trig_arg, const char* trig_name) {
  using namespace shuttle;
  switch (static_cast<TrigKind>(trig_kind)) {
    case TrigKind::none:
      return Trigger();
    case TrigKind::delay:
      return after(weave::duration(trig_arg));
    case TrigKind::edge: {  // wait for a weave edge. Only the *name* crosses the boundary: the
      // Edge constructor is a find-or-insert into weave's own name table, so the SV
      // side and this side end up holding the same id without shuttle owning a
      // registry. Waiting through Edge::wait() (not a raw weave_sv_wait) keeps the
      // cancellation injection and the wait graph that weave's dispatch installs.
      // `trig_arg` is the number of fires this frame waits for (0 = the one-fire default):
      // the count belongs to the frame, so it is a loop here rather than anything the SV
      // watcher carries. Each iteration re-registers, so the count is spread over that many
      // separate fires (two fires in one timestep are one wakeup, see weave's edge semantics).
      if (trig_name == nullptr || *trig_name == '\0')
        throw std::invalid_argument("shuttle: TRIG_EDGE requires an edge name");
      auto edge = std::make_shared<weave::sv::Edge>(trig_name);
      const int fires = trig_arg > 0 ? static_cast<int>(trig_arg) : 1;
      return detail::TriggerAccess::from_fn([edge, fires]() {
        for (int i = 0; i < fires; ++i) edge->wait();
      });
    }
    case TrigKind::sv: {  // wait for a condition that lives on the SV side (SHUTTLE_TRIG_SV). The
      // trigger object and its state stay in SV: only the registry id crosses, and the wait itself
      // runs in this frame's delivery process through the exported `shuttle_sv_trigger_wait_` — so
      // a condition on the design costs nothing until a frame actually waits for it. The SV side
      // reports a released id as status 1, which surfaces here as a `<trigger>` failure on the
      // frame.
      const int trig_id = static_cast<int>(trig_arg);
      return detail::TriggerAccess::from_fn(
          [trig_id]() { detail::xlang::wait_sv_trigger(trig_id); });
    }
    default:
      throw std::invalid_argument("shuttle: unknown trig_kind " + std::to_string(trig_kind));
  }
}

// Common skeleton of the background flavors: frame bytes → serial/ordered/
// unordered scheduling → pub_id. The flavors differ only in which broker entry
// they call; the rest (frame read, trigger, error reporting) is identical.
enum class BgFlavor : std::uint8_t { serial, ordered, unordered };

int publish_frame_bg(const char* topic, const char* type_tag, const svOpenArrayHandle payload,
                     int trig_kind, long long trig_arg, const char* trig_name, unsigned int corr_id,
                     BgFlavor flavor) {
  try {
    // The tag is checked before the payload is read: a rejected frame must report the tag, and
    // an empty SV array is not the error a caller needs to hear about.
    const std::string tag = publication_tag(type_tag);
    std::vector<std::byte> frame = read_payload(payload);
    shuttle::Trigger trig = build_trigger(trig_kind, trig_arg, trig_name);
    // The frame buffer is moved into the broker (raw frames keep it untouched);
    // topic stays a view into the SV string for the duration of the call, and
    // the tag was copied once so the verdict precedes the payload read.
    const char* const t = topic ? topic : "";
    shuttle::Publication pub;
    switch (flavor) {
      case BgFlavor::serial:
        pub = shuttle::detail::ext_pub_serial(t, tag, std::move(frame), std::move(trig), corr_id);
        break;
      case BgFlavor::ordered:
        pub = shuttle::detail::ext_pub_ordered(t, tag, std::move(frame), std::move(trig), corr_id);
        break;
      case BgFlavor::unordered:
        pub =
            shuttle::detail::ext_pub_unordered(t, tag, std::move(frame), std::move(trig), corr_id);
        break;
    }
    return shuttle::detail::pub_id(pub);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return 0;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return 0;
  }
}

// A wait of the running SV delivery was cancelled because its frame was revoked.
// Returning into SV swallows that cancellation (no SV code can observe it), so it
// is re-armed here: the callback's next in-weave blocking point throws CancelledError again, and
// the delivery unit still ends CANCELLED instead of looking like a completed body.
void rearm_cancellation() {
  if (auto me = weave::current_task()) me->cancel();
}

}  // namespace

namespace shuttle::detail {

void set_last_error(std::string msg) {
  g_last_error = std::move(msg);
}
const std::string& last_error() {
  return g_last_error;
}

}  // namespace shuttle::detail

extern "C" {

// Called back by the SV registry when it finds during dispatch that the target
// has already unsubscribed (retired): only sets a flag, no error (contract:
// in-flight deliveries after unsubscribing are dropped silently, not treated
// as errors). The bridge turns the flag into the `retired` return of the
// enclosing dispatch, so the C++ side does not record it as delivered (a
// phantom success).
void shuttle_c_sub_retired_(int /*sv_sid*/) {
  shuttle::detail::xlang::sv_note_retired_delivery();
}

// Whether the frame of the delivery now in flight is revoked. shuttle_publisher::reply
// asks before publishing its answer: an answer to a revoked request is discarded by
// the broker anyway, and must not reach the reply topic. Zero outside a delivery (a
// plain SV process asking has no frame).
int shuttle_c_frame_revoked_(void) {
  return shuttle::detail::xlang::frame_revoked() ? 1 : 0;
}

// `publish_now`: returns this frame's pub_id (>0), or 0 on failure (see
// shuttle_c_last_error_). The nonblocking part has finished before returning;
// the deferred subscribers are still on the background serial chain, and the
// SV side can pass the pub_id to shuttle_c_wait_pub_ to wait for them.
int shuttle_c_publish_now_(const char* topic, const char* type_tag, const svOpenArrayHandle payload,
                           int now_policy, unsigned int corr_id) {
  // These imports may indirectly drive weave (creating tasks/events/suspending
  // waits). No scope switch is needed for that: weave's DPI backend fixes the
  // svScope around every one of its own imports, so its exports resolve
  // whatever scope the caller happens to be in.
  try {
    // Validation precedes the payload read: the tag verdict is the one a caller needs to see
    // first, and an SV array can be empty without being the error.
    const std::string tag = publication_tag(type_tag);
    const shuttle::Publication pub = shuttle::detail::ext_pub_now(
        topic ? topic : "", tag, read_payload(payload), now_policy_of(now_policy), corr_id);
    return shuttle::detail::pub_id(pub);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return 0;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return 0;
  }
}

// `publish_serial`: background single-chain, in-order callbacks. Returns pub_id (>0), or 0 on
// failure.
int shuttle_c_publish_serial_(const char* topic, const char* type_tag,
                              const svOpenArrayHandle payload, int trig_kind, long long trig_arg,
                              const char* trig_name, unsigned int corr_id) {
  return publish_frame_bg(topic, type_tag, payload, trig_kind, trig_arg, trig_name, corr_id,
                          BgFlavor::serial);
}

// `publish_ordered`: background, one task per subscriber, parallel across subscribers and FIFO
// per (topic, subscriber). Returns pub_id (>0), or 0 on failure.
int shuttle_c_publish_ordered_(const char* topic, const char* type_tag,
                               const svOpenArrayHandle payload, int trig_kind, long long trig_arg,
                               const char* trig_name, unsigned int corr_id) {
  return publish_frame_bg(topic, type_tag, payload, trig_kind, trig_arg, trig_name, corr_id,
                          BgFlavor::ordered);
}

// `publish_unordered`: background, one task per target, no chain and no order guarantee.
// Returns pub_id (>0), or 0 on failure.
int shuttle_c_publish_unordered_(const char* topic, const char* type_tag,
                                 const svOpenArrayHandle payload, int trig_kind, long long trig_arg,
                                 const char* trig_name, unsigned int corr_id) {
  return publish_frame_bg(topic, type_tag, payload, trig_kind, trig_arg, trig_name, corr_id,
                          BgFlavor::unordered);
}

// DPI task: block until one publication completes.
// The wait is a synchronization composite wait over an Event::wait() leaf wait: when the importing
// SV process is in a task context (an SV subscriber, a responder), that process owns the wait and
// it takes a cancellation leg — so revoking the frame cancels this wait and arrives here as
// weave::CancelledError. An ordinary initial/always process has no task context; its wait is
// ownerless and has nothing to cancel.
// timeout_fs<=0 means wait forever.
void shuttle_c_wait_pub_(int pub_id, long long timeout_fs, int* status) {
  int sink = 0;
  if (!status) status = &sink;
  try {
    const auto st = shuttle::detail::pub_state(pub_id);
    if (!st) {
      set_last_error("shuttle: unknown pub_id " + std::to_string(pub_id));
      *status = code_of(WaitStatus::failed);
      return;
    }
    if (*st != PubLifecycle::running) {  // already completed: answer without a blocking point
      *status = (*st == PubLifecycle::done_with_failures) ? code_of(WaitStatus::failed)
                                                          : code_of(WaitStatus::ok);
      return;
    }
    // A frame whose chain is held by the very SV process that waits for it can
    // never complete; the check ends the run (weave::fatal → $fatal) instead of
    // suspending forever.
    shuttle::detail::pub_check_self_blocked(pub_id);

    auto wake = std::make_shared<weave::Event>();
    shuttle::detail::pub_on_complete(pub_id, [wake] { wake->set(); });

    // The bound is a leaf wait: Event::wait(duration) answers false when the deadline expired
    // and true when the frame completed, so no deadline task and no cancellation bookkeeping
    // are needed. A revocation still arrives here as weave::CancelledError.
    bool completed = true;
    try {
      if (timeout_fs > 0)
        completed = wake->wait(weave::duration(timeout_fs));
      else
        wake->wait();
    } catch (const weave::CancelledError&) {
      rearm_cancellation();
      *status = code_of(WaitStatus::cancelled);
      return;
    }
    if (!completed) {  // nothing suspends between the expired wait and this line
      *status = code_of(WaitStatus::timeout);
      return;
    }

    const auto fin = shuttle::detail::pub_state(pub_id);
    *status = (fin && *fin == PubLifecycle::done_with_failures) ? code_of(WaitStatus::failed)
                                                                : code_of(WaitStatus::ok);
  } catch (const weave::CancelledError&) {
    // Revoked while waiting elsewhere on this path: not a failure, and the target
    // is settled by the broker, not by anything the SV side says.
    rearm_cancellation();
    *status = code_of(WaitStatus::cancelled);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    *status = code_of(WaitStatus::failed);
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    *status = code_of(WaitStatus::failed);
  }
}

int shuttle_c_pub_done_(int pub_id) {
  return shuttle::detail::pub_done(pub_id) ? 1 : 0;
}

// Publication counter query: kind 0=target_count 1=finished 2=skipped-by-policy
// 3=deferred 4=retired 5=revoked; unknown pub_id returns -1
int shuttle_c_pub_stat_(int pub_id, int kind) {
  if (kind < code_of(PubStatKind::target_count) || kind > code_of(PubStatKind::revoked))
    return kUnknownPub;
  const long long v = shuttle::detail::pub_stat(pub_id, static_cast<PubStatKind>(kind));
  return v > 2147483647LL ? 2147483647 : static_cast<int>(v);
}

const char* shuttle_c_pub_error_(int pub_id) {
  static std::string msg;
  msg = shuttle::detail::pub_error(pub_id);
  return msg.c_str();
}

// Concrete declaration: bind a concrete topic to a type tag without publishing.
int shuttle_c_declare_topic_(const char* topic, const char* type_tag) {
  try {
    shuttle::detail::ext_declare_topic(topic ? topic : "", publication_tag(type_tag));
    return 0;
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return 1;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return 1;
  }
}

int shuttle_c_subscribe_(const char* topic_pattern, int caps, const char* type_tag, int sv_sid,
                         int has_cleanup) {
  try {
    const std::optional<Capability> entry = capability_of(caps);
    if (!entry)
      throw std::invalid_argument(
          "shuttle: subscription capability must be exactly one bit (blocking=1 / nonblocking=2)");
    shuttle::detail::ext_sub(shuttle::detail::xlang::sv_language(),
                             topic_pattern ? topic_pattern : "", *entry, subscription_tag(type_tag),
                             sv_sid, has_cleanup != 0);
    return 0;
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return 1;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return 1;
  }
}

void shuttle_c_unsubscribe_(int sv_sid) {
  shuttle::detail::ext_unsub(shuttle::detail::xlang::sv_language(), sv_sid);
}

// Subscription counter query: kind 0=received 1=dropped 2=revoked; unknown
// sv_sid returns -1.
int shuttle_c_sub_stat_(int sv_sid, int kind) {
  if (kind < code_of(SubStatKind::received) || kind > code_of(SubStatKind::revoked))
    return kUnknownSub;
  const long long v = shuttle::detail::sub_stat(shuttle::detail::xlang::sv_language(), sv_sid,
                                                static_cast<SubStatKind>(kind));
  return v > 2147483647LL ? 2147483647 : static_cast<int>(v);
}

// Revocation of one frame: 1 = accepted (this call changed the frame's state),
// 0 = already done or already revoked, -1 = unknown pub_id.
int shuttle_c_pub_revoke_(int pub_id) {
  try {
    return shuttle::detail::pub_revoke(pub_id);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return -1;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return -1;
  }
}

int shuttle_c_pub_revoking_(int pub_id) {
  return shuttle::detail::pub_revoking(pub_id) ? 1 : 0;
}

// Batch revocation: returns how many frames this call newly revoked; a
// malformed pattern (revoke_topic) is reported through the last-error channel
// and yields 0.
int shuttle_c_revoke_topic_(const char* pattern) {
  try {
    return static_cast<int>(shuttle::detail::revoke_topic(pattern ? pattern : ""));
  } catch (const std::exception& e) {
    set_last_error(e.what());
    return 0;
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    return 0;
  }
}

int shuttle_c_revoke_all_() {
  return static_cast<int>(shuttle::detail::revoke_all());
}

// DPI task: wait for the active frames matching a pattern / every active frame.
// The snapshot is fixed when the task is entered; frame failures do not surface
// here (this is a completion barrier, not a result aggregator), and a revoked
// frame still satisfies its part of the wait. timeout_fs<=0 means wait forever.
void shuttle_c_wait_topic_(const char* pattern, long long timeout_fs, int* status) {
  int sink = 0;
  if (!status) status = &sink;
  try {
    if (timeout_fs <= 0)
      (void)shuttle::detail::wait_topic(pattern ? pattern : "");
    else if (!shuttle::detail::wait_topic(pattern ? pattern : "", weave::duration(timeout_fs))) {
      *status = code_of(WaitStatus::timeout);
      return;
    }
    *status = code_of(WaitStatus::ok);
  } catch (const weave::CancelledError&) {
    rearm_cancellation();
    *status = code_of(WaitStatus::cancelled);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    *status = code_of(WaitStatus::failed);
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    *status = code_of(WaitStatus::failed);
  }
}

void shuttle_c_wait_all_(long long timeout_fs, int* status) {
  int sink = 0;
  if (!status) status = &sink;
  try {
    if (timeout_fs <= 0)
      (void)shuttle::detail::wait_all();
    else if (!shuttle::detail::wait_all(weave::duration(timeout_fs))) {
      *status = code_of(WaitStatus::timeout);
      return;
    }
    *status = code_of(WaitStatus::ok);
  } catch (const weave::CancelledError&) {
    rearm_cancellation();
    *status = code_of(WaitStatus::cancelled);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    *status = code_of(WaitStatus::failed);
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    *status = code_of(WaitStatus::failed);
  }
}

// DPI task: wait until the matching active set is empty. Unlike the batch waits
// above this is not a snapshot: a frame published while the task is parked at a blocking point
// is picked up by the next pass. timeout_fs<=0 means wait forever.
void shuttle_c_quiesce_topic_(const char* pattern, long long timeout_fs, int* status) {
  int sink = 0;
  if (!status) status = &sink;
  try {
    if (timeout_fs <= 0)
      shuttle::detail::quiesce_topic(pattern ? pattern : "");
    else if (!shuttle::detail::quiesce_topic(pattern ? pattern : "", weave::duration(timeout_fs))) {
      *status = code_of(WaitStatus::timeout);
      return;
    }
    *status = code_of(WaitStatus::ok);
  } catch (const weave::CancelledError&) {
    rearm_cancellation();
    *status = code_of(WaitStatus::cancelled);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    *status = code_of(WaitStatus::failed);
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    *status = code_of(WaitStatus::failed);
  }
}

void shuttle_c_quiesce_all_(long long timeout_fs, int* status) {
  int sink = 0;
  if (!status) status = &sink;
  try {
    if (timeout_fs <= 0)
      shuttle::detail::quiesce_all();
    else if (!shuttle::detail::quiesce_all(weave::duration(timeout_fs))) {
      *status = code_of(WaitStatus::timeout);
      return;
    }
    *status = code_of(WaitStatus::ok);
  } catch (const weave::CancelledError&) {
    rearm_cancellation();
    *status = code_of(WaitStatus::cancelled);
  } catch (const std::exception& e) {
    set_last_error(e.what());
    *status = code_of(WaitStatus::failed);
  } catch (...) {
    set_last_error("shuttle: unknown exception");
    *status = code_of(WaitStatus::failed);
  }
}

// Request/response: allocate the next correlation id. SV has no counterpart to
// the Requester's counter, so the allocation point stays C++-side and both
// languages draw from one sequence — an SV corr_id can never collide with a C++
// one on a shared response topic. Never 0 (0 means "uncorrelated").
int shuttle_c_take_corr_id_() {
  return static_cast<int>(shuttle::detail::take_corr_id());
}

const char* shuttle_c_last_error_() {
  return last_error().c_str();
}

// Current frame byte stream: how many bytes, and a one-shot copy into the SV
// side's array (SV pulls both inside the shuttle_sv_dispatch_ body). The array is
// SV-owned — VCS 2018.09's svdpi.h has no svCreateArray — so C++ writes into a
// handle it is given: a memcpy when the simulator reports a contiguous layout,
// per-element accessors otherwise (still a single DPI crossing per frame).
int shuttle_c_frame_len_() {
  return shuttle::detail::xlang::frame_len();
}

void shuttle_c_frame_payload_(const svOpenArrayHandle payload) {
  if (!payload) return;
  const std::byte* src = shuttle::detail::xlang::frame_data();
  if (src == nullptr) return;
  const int have = shuttle::detail::xlang::frame_len();
  const int size = svSize(payload, 1);
  const int n = (size < have) ? size : have;
  if (n <= 0) return;
  if (auto* dst = static_cast<char*>(svGetArrayPtr(payload))) {
    std::memcpy(dst, src, static_cast<std::size_t>(n));
    return;
  }
  // Non-canonical layout (the LRM allows svGetArrayPtr to return null):
  for (int i = 0; i < n; ++i)
    *static_cast<char*>(svGetArrElemPtr1(payload, i)) = static_cast<char>(src[i]);
}

}  // extern "C"

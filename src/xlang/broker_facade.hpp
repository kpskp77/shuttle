#pragma once

// External → broker facade shared by every language interface (not installed).
//
// A language adapter translates its FFI values, handles and errors at its edge
// and calls these entries for broker work: byte-frame publishing, external
// subscription lifecycle, publication queries/waits and revocation. The
// broker → language port stays in xlang.hpp.
//
// Functions here are language-neutral: they take and return broker or C++ types,
// never FFI protocol codes, and report failures by throwing C++ exceptions. Each
// adapter converts them to its own error channel.

#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/trigger.hpp>
#include <shuttle/types.hpp>
#include <string>
#include <string_view>
#include <vector>

namespace weave {
class duration;
}

namespace shuttle::detail {
namespace xlang {
struct Language;
}

// Publication lifecycle returned by pub_state(); nullopt means unknown pub_id.
enum class PubLifecycle {
  running = 0,
  done = 1,
  done_with_failures = 2,
};

// Subscription counter query kinds.
enum class SubStatKind {
  received = 0,
  dropped = 1,
  revoked = 2,
};

// Publication counter query kinds.
enum class PubStatKind {
  target_count = 0,
  finished = 1,
  skipped = 2,
  deferred = 3,
  retired = 4,
  revoked = 5,
};

// Answer for an unknown publication / subscription handle.
inline constexpr int kUnknownPub = -1;
inline constexpr int kUnknownSub = -1;
// pub_id of an invalid Publication handle: ids start at 1, so 0 reads as "none".
inline constexpr int kNoPub = 0;

// ── External publication entries ──────────────────────────────────────────
// The topic/tag parameters are string_views: adapters pass views over their
// input and the broker copies what it keeps. `frame` is by value so the raw path
// can move the caller's buffer into the envelope instead of copying it.

Publication ext_pub_now(std::string_view topic, std::string_view tag, std::vector<std::byte> frame,
                        NowPolicy policy, std::uint32_t corr_id);
Publication ext_pub_serial(std::string_view topic, std::string_view tag,
                           std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id);
Publication ext_pub_ordered(std::string_view topic, std::string_view tag,
                            std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id);
Publication ext_pub_unordered(std::string_view topic, std::string_view tag,
                              std::vector<std::byte> frame, Trigger trig, std::uint32_t corr_id);

// Bind a concrete topic to a type tag without naming the C++ or SV type operations:
// the SV publisher constructor calls this; concrete typed SV subscriptions bind
// inside ext_sub.
void ext_declare_topic(std::string_view topic, std::string_view tag);

// Look up the pub_id for a handle (0 for an invalid handle).
int pub_id(const Publication& p);

// ── External subscription lifecycle ───────────────────────────────────────
// Registration records the language table with the subscriber and passes the
// language-side handle back verbatim at dispatch/revoke time. `has_cleanup`
// marks a cleanup hook reached through xlang::revoke; it is rejected unless the
// entry is blocking. Throws on invalid capability/pattern/type binding.
void ext_sub(const xlang::Language& language, std::string pattern, Capability cap,
             std::string type_tag, int handle, bool has_cleanup);
void ext_unsub(const xlang::Language& language, int handle);

// Subscription counter query. The state stays readable after unsubscribe.
long long sub_stat(const xlang::Language& language, int handle, SubStatKind kind);

// ── Revocation ────────────────────────────────────────────────────────────
// Accept the revocation of one frame (1 = accepted, 0 = already done or already
// revoked, -1 = unknown pub_id), query whether a frame was revoked, and revoke
// the active set by topic pattern / wholesale.
int pub_revoke(int pub_id);
bool pub_revoking(int pub_id);
std::size_t revoke_topic(std::string_view pattern);
std::size_t revoke_all();

// ── Batch completion barriers ─────────────────────────────────────────────
// The active set is snapshotted at the call. The counted form returns the
// snapshot size; the timed form answers false when the deadline expires first.
// Both diagnose a snapshot that contains a frame the calling task is itself
// delivering (weave::fatal).
std::size_t wait_topic(std::string_view pattern);
bool wait_topic(std::string_view pattern, weave::duration timeout);
std::size_t wait_all();
bool wait_all(weave::duration timeout);

// Quiescence: wait until no matching active frame remains, including frames
// published while the caller is parked at a blocking point. The timed form
// returns false on the deadline; both diagnose a caller-owned frame
// (weave::fatal).
void quiesce_topic(std::string_view pattern);
bool quiesce_topic(std::string_view pattern, weave::duration timeout);
void quiesce_all();
bool quiesce_all(weave::duration timeout);

// ── Publication queries and completion tracking ───────────────────────────
bool pub_done(int pub_id);
long long pub_stat(int pub_id, PubStatKind kind);
std::string pub_error(int pub_id);
std::optional<PubLifecycle> pub_state(int pub_id);

// Ends the run through weave::fatal when the frame can never start because the
// task that awaits it is the task that holds its delivery chain. Called by an
// adapter's wait entry before it suspends, so a hung external process becomes a
// diagnosed death instead of a dead simulation.
void pub_check_self_blocked(int pub_id);

// Register an "on completion" callback (meaningful only while the pub is
// incomplete; must not block). There must be no blocking point between the
// pub_state()==running check and the registration, so no completion event can be
// missed.
void pub_on_complete(int pub_id, std::function<void()> fn);

}  // namespace shuttle::detail

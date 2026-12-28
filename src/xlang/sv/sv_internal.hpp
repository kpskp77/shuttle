#pragma once

// SV external interface internal header: included only by TUs under
// `src/xlang/sv/`; not visible outside.
//
// What lives here is "how the SV interface itself is implemented":
//   - scope fixing for our own package-level exports (SvScopeGuard);
//   - the C++→SV frame-byte pull channel (FrameContext + frame_len/frame_data);
//   - the SV language table declaration (`sv_language()`) and the SV-side
//     trigger/retry hooks;
//   - the SV FFI error channel (`set_last_error` / `last_error`).
//
// Broker orchestration shared by every external language lives in
// `xlang/broker_facade.hpp`; this directory keeps only DPI translation and the
// SV registry bridge. The broker core still knows the external language only
// through the `xlang/xlang.hpp` narrow port.
// The protocol definition is docs/xlang.md.

#include <svdpi.h>

#include <cstddef>
#include <string>
#include <vector>

#include "xlang/xlang.hpp"

// The package name can be overridden with -DSHUTTLE_SV_PACKAGE=. Only shuttle's
// own package needs it: weave's DPI backend fixes the svScope around each of its
// own imports, so nothing here switches scope for weave.
#ifndef SHUTTLE_SV_PACKAGE
#define SHUTTLE_SV_PACKAGE "shuttle_pkg"
#endif

namespace shuttle::detail {
namespace xlang {

// Look up the scope by package name (cached; the simulation thread is
// single-active, so no locking is needed).
inline svScope scope_for(const char* pkg) {
  static const char* cached_pkg = nullptr;
  static svScope cached = nullptr;
  if (cached_pkg != pkg) {
    cached = svGetScopeFromName(pkg);
    cached_pkg = pkg;
  }
  return cached;
}

// ── Scope fixing for package-level exports ────────────────────────────────
// Measured on VCS 2018.09 (minimal repro in ../dpi_probe): after an import
// returning a string (shuttle_c_last_error_) has been called within the same SV
// process, subsequent calls to package-level exports fail with
//   Error-[DPI-DXFNF] DPI export function not found
// The import call changes the current svScope, making the export invisible in
// the current scope. Therefore we explicitly switch the scope to shuttle's own
// SV package before entering each export of ours and restore it afterwards
// (weave handles the same problem for its own exports internally).
class SvScopeGuard {
public:
  explicit SvScopeGuard(const char* pkg = SHUTTLE_SV_PACKAGE) : prev_(svGetScope()) {
    if (svScope s = scope_for(pkg)) svSetScope(s);
  }
  ~SvScopeGuard() {
    if (prev_) svSetScope(prev_);
  }
  SvScopeGuard(const SvScopeGuard&) = delete;
  SvScopeGuard& operator=(const SvScopeGuard&) = delete;

private:
  svScope prev_;
};

// Byte stream of the frame currently being pulled: set before C++ calls the
// export; SV copies it in one go inside the export body via
// `shuttle_c_frame_len_` (how much to allocate) + `shuttle_c_frame_payload_` (an
// SV-owned open array the C++ side writes with one memcpy). The array lives on
// the SV side because VCS 2018.09's svdpi.h has no svCreateArray.
//
// One slot is enough for a reason narrower than "the simulation is not
// multithreaded": the only readers are `shuttle_c_frame_len_` /
// `shuttle_c_frame_payload_`, called by `shuttle_frame_bytes_` at the top of the
// `shuttle_sv_dispatch_[_nb]` / `shuttle_sv_revoke_` body, and this save/restore
// is LIFO-correct across it because nothing blocks between the FrameContext
// construction and that pull. Two delivery tasks may still interleave their
// frames: task A pulls, parks at a blocking point inside its sink, task B installs and pulls,
// then A resumes and its destructor restores B's predecessor — a pointer that
// is stale by then, but never dereferenced again. Do not add a frame read after
// a blocking point (that read would see the other task's bytes); state that must
// survive a blocking point — a revocation flag, for instance — is keyed per task
// instead of kept in a slot like this one.
inline const std::vector<std::byte>* g_frame = nullptr;

class FrameContext {
public:
  explicit FrameContext(const std::vector<std::byte>& bytes) : prev_(g_frame) { g_frame = &bytes; }
  ~FrameContext() { g_frame = prev_; }
  FrameContext(const FrameContext&) = delete;
  FrameContext& operator=(const FrameContext&) = delete;

private:
  const std::vector<std::byte>* prev_;
};

// Whole view of the frame byte stream: the SV side allocates one dynamic array
// of frame_len() bytes and frame_data() fills it (null when no frame is active).
int frame_len();
const std::byte* frame_data();

// The SV language table (bridge.cpp): dispatch / dispatch_nb / revoke plus the
// diagnostic name. The shared broker facade records it when registering an SV
// subscriber.
const Language& sv_language();

// Called from shuttle_c_sub_retired_ when the SV registry finds an in-flight
// target already removed; the bridge turns the flag into the `retired` return
// of the enclosing dispatch.
void sv_note_retired_delivery();

// Wait for an SV-side trigger condition (SHUTTLE_TRIG_SV) to hold: enters the package export
// `shuttle_sv_trigger_wait_`, which runs the trigger object's wait_ready() in this delivery process
// and returns when the condition holds or the trigger is fired. Called from the trigger lambda in
// the frame's delivery task, so the blocking point is this task's own (every other task keeps
// running). A released id is an error on the frame (`<trigger>`), not a silent pass.
void wait_sv_trigger(int trig_id);

}  // namespace xlang

// ── Protocol codes ───────────────────────────────────────────────────────
// SV asks for these with bare ints, so every family gets a name on this side
// too: the numbers are part of the DPI protocol (constant table in
// docs/xlang.md) and must not drift. Convert once at the boundary,
// compare enums inside. Codes with an enum on the C++ side
// (`NowPolicy`, internal `detail::Capability`) use that one instead of a second spelling — the
// protocol table pins their numeric values.

// Trigger kinds (SHUTTLE_TRIG_*): how a background frame waits for its release.
// `sv` is the one kind whose condition lives in SV: the wait is entered in the frame's own delivery
// process through the exported `shuttle_sv_trigger_wait_`, and `trig_arg` carries the SV-side
// registry id instead of a delay/count/name.
enum class TrigKind : int { none = 0, delay = 1, edge = 2, sv = 3 };

// Outcome of one blocking wait (shuttle_c_wait_pub_; SHUTTLE_WAIT_*):
// done -> ok, deadline won -> timeout, failure present or internal error -> failed.
enum class WaitStatus : int { ok = 0, timeout = 1, failed = 2, cancelled = 3 };

// The protocol carries ints, so the comparisons there read
// `code_of(WaitStatus::timeout)` instead of a bare 1. (Enums only: there is no
// reason to spell an int this way.)
template <class Code>
constexpr int code_of(Code code) noexcept {
  return static_cast<int>(code);
}

// ── SV FFI error channel ──────────────────────────────────────────────────
// Per-process most-recent error message (data source for
// shuttle_c_last_error_). Every DPI wrapper that reports an error code records
// its detailed reason here.

// Implementation lives in dpi.cpp.
void set_last_error(std::string msg);
const std::string& last_error();

}  // namespace shuttle::detail

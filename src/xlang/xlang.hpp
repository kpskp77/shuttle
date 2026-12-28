#pragma once

// Internal interface between the broker core (`src/broker/`) and every external
// language attached to it (`src/xlang/<lang>/`): the port that delivers a
// selected frame into a subscriber living in another language process. The
// broker knows an external language only through here.
//
// Shuttle has no simulation backend of its own: weave provides that
// (`weave::now()`, tasks, events, the kernel port), so no simulation-backend
// difference reaches this directory. What lives here is the external language
// boundary only — today SystemVerilog over DPI, later other languages the same
// way.
//
// Only enabled language implementations are compiled into the library; xmake's
// `xlang` option chooses them (the systemc backend enables none, svdpi
// defaults to `sv`). A language directory defines one `Language` table and
// passes it to the broker when its facade registers a subscriber, so the broker
// stores the table per `Subscriber` and routes each target through the table
// that owns its handle. Different languages coexist in one run and exchange
// frames through the ordinary broker paths (a publish from one language's
// facade selects matching subscribers of every language, C++ included).
//
// Language-specific implementation details — the frame-byte pull channel, the
// SV event registry, the DPI-C export surface, scope fixing — all stay inside
// `src/xlang/<lang>/` and do not enter this header. Adding a language =
// adding a directory; neither the broker nor this header changes (unless the
// new language cannot deliver through this port at all).
//
// "Now" is not part of this contract: simulation time is owned by weave
// (`weave::now()`, the port's only non-suspending primitive), so the broker
// reads it directly and no language channel can disagree about what time it
// is.
//
// Current implementations:
//   src/xlang/         broker_facade.hpp/.cpp (shared external→broker facade)
//   src/xlang/sv/      bridge.cpp (this port) + dpi.cpp (DPI-C surface) +
//                         sv_internal.hpp (the directory's private header)
//
// This header belongs to the external boundary, hence it lives in
// `src/xlang/`; `src/` is still the include root, so includers write
// `#include "xlang/xlang.hpp"`.

#include <cstddef>
#include <cstdint>
#include <string_view>
#include <vector>

namespace shuttle::detail {
namespace xlang {

// Per-language delivery operations. The broker stores a pointer to the table
// with each external subscriber at registration and calls the owning table's
// entry for every delivery; handles are only meaningful within that table.
struct Language {
  // Diagnostic name; external subscriber handles print `<name> sid <handle>`.
  const char* name;

  // Delivery for `serial` / `ordered` / `unordered`: called in a task context;
  // the channel runs the user callback inside the external process. `handle` is
  // the language-side number the subscriber received at registration; the
  // broker only passes it through without interpreting it. `topic_seq` / `stamp`
  // / `corr_id` are the frame header's fields, forwarded verbatim so that Meta
  // is identical in both languages. Returns true when the interface found the
  // target already unsubscribed and dropped the delivery (the in-flight
  // unsubscribe rule in AGENTS.md); the broker records it as retired.
  bool (*dispatch)(int handle, std::string_view topic_name, std::string_view type_tag,
                   std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                   const std::vector<std::byte>& payload);

  // Delivery for `publish_now`: called in the publisher's process context and
  // **must not block at all** (the call chain of a DPI import cannot suspend
  // inside an export task). Same retired return as `dispatch`.
  bool (*dispatch_nb)(int handle, std::string_view topic_name, std::string_view type_tag,
                      std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                      const std::vector<std::byte>& payload);

  // Revocation of one delivery that is running in the external process: drop
  // the staged frame and run the registration's cleanup hook (`shuttle_cleanup`
  // on the SV sink). Non-blocking, and must tolerate "nothing is staged" (the
  // export may have returned already) — the broker calls it synchronously from
  // the revoking process, before it cancels the delivery task. Returns 0 on
  // success; any nonzero value is a cleanup failure (reserved for future error
  // codes).
  int (*revoke)(int handle, std::string_view topic_name, std::string_view type_tag,
                std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                const std::vector<std::byte>& payload);
};

// Revocation probe: the one revocation fact an SV callback cannot observe for
// itself. It is not an exception the sink could catch (`CancelledError` unwinds
// C++, never an SV process) and the framework's own wait may not even be able to
// interrupt it, so the fact is published instead of inferred: Broker::deliver
// installs the frame's flag for the duration of the external dispatch, and an SV
// adapter asks it before publishing an answer — a revoked request is never
// answered. The target's terminal state does not come from here: the broker
// recorded it in the frame's own slot, so no declaration by the sink exists
// (AGENTS.md).
//
// The flag belongs to one delivery task, not to the process: deliveries
// parked at the same time each keep their own entry (the core keys it by
// `weave::current_task()`), so a callback resumed out of order still reads its
// own frame.
class FrameScope {
public:
  explicit FrameScope(const bool* revoked);  // nullptr = no frame in flight
  ~FrameScope();
  FrameScope(const FrameScope&) = delete;
  FrameScope& operator=(const FrameScope&) = delete;

private:
  const bool* prev_;
  int owner_ = -1;  // id of the task whose entry this scope owns
};

// Whether the frame of the delivery now in flight is revoked (false outside a
// dispatch, i.e. when the calling task has no active FrameScope).
bool frame_revoked();

}  // namespace xlang
}  // namespace shuttle::detail

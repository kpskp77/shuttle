#pragma once

// Internal framework interface: the **only** dependency surface between the
// broker core (`src/broker/`, backend-agnostic) and the simulation backend
// (`src/backend/<backend>/`). The broker knows a backend only through here.
//
// Backend-specific implementation details — the frame-byte pull channel, the
// SV event registry, the DPI-C export surface, scope fixing — all stay inside
// `src/backend/<backend>/` and do not enter this header. Adding a backend =
// adding a directory; neither the broker nor this header changes (unless the
// new backend cannot even provide delivery).
//
// "Now" is not part of this contract: simulation time is owned by weave
// (`weave::now()`, the port's only non-suspending primitive), so the broker
// reads it directly and no backend can disagree about what time it is.
//
// Current implementations:
//   src/backend/svdpi/    bridge.cpp (this interface) + facade.cpp (broker-side
//                         `ext_*` / `pub_*` calls) + dpi.cpp (DPI-C surface) +
//                         svdpi_internal.hpp (the directory's private header)
//   src/backend/systemc/  bridge.cpp (degraded: no external-subscriber channel)
//
// This header belongs to the backend boundary, hence it lives in
// `src/backend/`; `src/` is still the include root, so includers write
// `#include "backend/backend.hpp"`.

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace shuttle::detail {
namespace backend {

// Whether the current build has an external (SV) subscriber channel:
// svdpi = true, systemc = false.
bool available();

// Delivery for `serial` / `ordered`: called in a task context; the backend
// runs the user callback inside the external
// process. `handle` is the backend-side number the subscriber received at
// registration; the broker only passes it through without interpreting it.
// `topic_seq` / `stamp` / `corr_id` are the frame header's fields, forwarded
// verbatim so that Meta is identical in both languages.
void dispatch(int handle, std::string_view topic_name, std::string_view type_tag,
              std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
              const std::vector<std::byte>& payload);

// Delivery for `publish_now`: called in the publisher's process context and
// **must not block at all** (the call chain of a DPI import cannot suspend
// inside an export task).
void dispatch_nb(int handle, std::string_view topic_name, std::string_view type_tag,
                 std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                 const std::vector<std::byte>& payload);

// Revocation of one delivery that is running in the external process: drop the
// staged frame and run the registration's cleanup hook (`revoke` on the SV
// sink). Non-blocking, and must tolerate "nothing is staged" (the export may
// have returned already) — the broker calls it synchronously from the revoking
// process, before it cancels the delivery task. Returns 0 on success; any
// nonzero value is a cleanup failure (reserved for future error codes).
int revoke(int handle, std::string_view topic_name, std::string_view type_tag,
           std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
           const std::vector<std::byte>& payload);

// Unsubscribe feedback channel: when the backend finds during dispatch that
// the target has already unsubscribed (an in-flight delivery was dropped), it
// calls `note_retired_delivery()`; after the export returns, the broker calls
// `take_retired_delivery()` to record this delivery as retired (the
// in-flight-unsubscribe rule in AGENTS.md).
void note_retired_delivery();
bool take_retired_delivery();

// Revocation probe: the one revocation fact an SV callback cannot observe for
// itself. It is not an exception the sink could catch (`CancelledError` unwinds
// C++, never an SV process) and the framework's own wait may not even be able to
// interrupt it, so the fact is published instead of inferred: Broker::deliver
// installs the frame's flag for the duration of the backend dispatch, and an SV
// adapter asks it before publishing an answer — a revoked request is never
// answered. The target's terminal state does not come from here: the broker
// recorded it in the frame's own slot, so no declaration by the sink exists
// (AGENTS.md).
//
// The flag belongs to one delivery task, not to the process: deliveries
// parked at the same time each keep their own entry (a backend keys it by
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

}  // namespace backend
}  // namespace shuttle::detail

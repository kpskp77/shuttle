// SV external interface (DPI): the SV language table and its implementation of
// `detail::xlang` (the only interface face the broker knows for an external
// language).
//
// Frame payloads do not go through DPI arguments: before C++ calls the export,
// it puts the current frame's byte stream into the process-level context
// (FrameContext), and the SV side pulls it inside the export body via the
// imports shuttle_c_frame_len_ / shuttle_c_frame_payload_. The DPI-C export
// surface (shuttle_c_*) lives in dpi.cpp.

#include <svdpi.h>

#include <cstdint>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

#include "sv_internal.hpp"
#include "xlang/xlang.hpp"

// ── C prototypes of the SV-side exports (defined in sv/shuttle/shuttle_pkg.sv) ──────
extern "C" {
void shuttle_sv_dispatch_(int sv_sid, const char* topic_name, const char* type_tag,
                          long long topic_seq, long long stamp, unsigned int corr_id);
void shuttle_sv_dispatch_nb_(int sv_sid, const char* topic_name, const char* type_tag,
                             long long topic_seq, long long stamp, unsigned int corr_id);
int shuttle_sv_revoke_(int sv_sid, const char* topic_name, const char* type_tag,
                       long long topic_seq, long long stamp, unsigned int corr_id);
// Blocks the calling SV process (the frame's delivery task) until an SV-side trigger condition
// holds or is fired; status 1 = the trigger id was released, i.e. the SV trigger object is gone.
void shuttle_sv_trigger_wait_(int trig_id, int* status);
}

namespace shuttle::detail {
namespace xlang {

namespace {

// Whether the SV registry reported "target already unsubscribed" during this
// dispatch (see shuttle_c_sub_retired_ in dpi.cpp). One slot is enough: the
// export that sets it returns without blocking and the bridge consumes it right
// after the export returns, so the write and the read sit in one window with no
// blocking point between them. A flag that has to survive a blocking point cannot
// live in a slot.
bool g_retired_hit = false;

bool sv_dispatch(int handle, std::string_view topic_name, std::string_view type_tag,
                 std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                 const std::vector<std::byte>& payload) {
  SvScopeGuard scope;
  FrameContext ctx(payload);
  g_retired_hit = false;
  // The export table takes NUL-terminated C strings, and a Meta view is not
  // guaranteed to be one: materialize here (on the SV-delivery path only).
  const std::string topic{topic_name};
  const std::string tag{type_tag};
  shuttle_sv_dispatch_(handle, topic.c_str(), tag.c_str(), static_cast<long long>(topic_seq),
                       static_cast<long long>(stamp), corr_id);
  const bool retired = g_retired_hit;
  g_retired_hit = false;
  return retired;
}

bool sv_dispatch_nb(int handle, std::string_view topic_name, std::string_view type_tag,
                    std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                    const std::vector<std::byte>& payload) {
  SvScopeGuard scope;
  FrameContext ctx(payload);
  g_retired_hit = false;
  // Same materialization as sv_dispatch(): the view may not be NUL-terminated.
  const std::string topic{topic_name};
  const std::string tag{type_tag};
  shuttle_sv_dispatch_nb_(handle, topic.c_str(), tag.c_str(), static_cast<long long>(topic_seq),
                          static_cast<long long>(stamp), corr_id);
  const bool retired = g_retired_hit;
  g_retired_hit = false;
  return retired;
}

int sv_revoke(int handle, std::string_view topic_name, std::string_view type_tag,
              std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
              const std::vector<std::byte>& payload) {
  SvScopeGuard scope;
  // Same frame channel as dispatch: the SV export pulls the payload inside its
  // own body, so no byte array crosses the DPI argument list.
  FrameContext ctx(payload);
  const std::string topic{topic_name};
  const std::string tag{type_tag};
  return shuttle_sv_revoke_(handle, topic.c_str(), tag.c_str(), static_cast<long long>(topic_seq),
                            static_cast<long long>(stamp), corr_id);
}

}  // namespace

const Language& sv_language() {
  static const Language table{"sv", &sv_dispatch, &sv_dispatch_nb, &sv_revoke};
  return table;
}

void sv_note_retired_delivery() {
  g_retired_hit = true;
}

void wait_sv_trigger(int trig_id) {
  // Blocks this SV process with the C++ stack frozen inside the export — an in-weave blocking
  // point, so the other delivery tasks of the same publication keep running.
  SvScopeGuard scope;
  int status = 0;
  shuttle_sv_trigger_wait_(trig_id, &status);
  if (status != 0)
    throw std::invalid_argument("shuttle: unknown SV trigger id " + std::to_string(trig_id) +
                                " (released after the frame was created)");
}

int frame_len() {
  return g_frame ? static_cast<int>(g_frame->size()) : 0;
}

const std::byte* frame_data() {
  return (g_frame != nullptr && !g_frame->empty()) ? g_frame->data() : nullptr;
}

}  // namespace xlang
}  // namespace shuttle::detail

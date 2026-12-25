// svdpi backend: implementation of `detail::backend` (the only interface face
// the broker knows).
//
// Frame payloads do not go through DPI arguments: before C++ calls the export,
// it puts the current frame's byte stream into the process-level context
// (FrameContext), and the SV side pulls it inside the export body via the
// imports shuttle_c_frame_len_ / shuttle_c_frame_payload_. The DPI-C export
// surface (shuttle_c_*) lives in dpi.cpp.

#include <svdpi.h>

#include <cstdint>
#include <map>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>
#include <weave/task.hpp>

#include "backend/backend.hpp"
#include "svdpi_internal.hpp"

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
namespace backend {

namespace {

// Whether the SV registry reported "target already unsubscribed" during this
// dispatch (see shuttle_c_sub_retired_ in dpi.cpp). One slot is LIFO-safe here
// for the same reason as g_frame_revoked is not: the export that sets it
// returns without blocking and Broker::deliver consumes it right after, so the
// write and the read sit in one window with no blocking point between them. A
// flag that has to survive a blocking point cannot live in a slot.
bool g_retired_hit = false;
// Frames whose delivery is in flight, one entry per delivery task (see FrameScope),
// keyed by that task's id. A single active coroutine still leaves several
// deliveries parked at once — every blocking entry that has not returned yet
// from its export holds a stack frame in the SV simulator — and their resume
// order is neither LIFO nor FIFO, so a single current-frame pointer would report
// one delivery's flag to another. Task ids are unique and never recycled, so an
// entry left behind by a task that never unwound can never be read again.
std::map<int, const bool*> g_frame_revoked;

}  // namespace

bool available() {
  return true;
}

void dispatch(int handle, std::string_view topic_name, std::string_view type_tag,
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
}

void dispatch_nb(int handle, std::string_view topic_name, std::string_view type_tag,
                 std::uint64_t topic_seq, std::int64_t stamp, std::uint32_t corr_id,
                 const std::vector<std::byte>& payload) {
  SvScopeGuard scope;
  FrameContext ctx(payload);
  g_retired_hit = false;
  // Same materialization as dispatch(): the view may not be NUL-terminated.
  const std::string topic{topic_name};
  const std::string tag{type_tag};
  shuttle_sv_dispatch_nb_(handle, topic.c_str(), tag.c_str(), static_cast<long long>(topic_seq),
                          static_cast<long long>(stamp), corr_id);
}

int revoke(int handle, std::string_view topic_name, std::string_view type_tag,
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

void note_retired_delivery() {
  g_retired_hit = true;
}

bool take_retired_delivery() {
  const bool hit = g_retired_hit;
  g_retired_hit = false;
  return hit;
}

FrameScope::FrameScope(const bool* revoked) {
  // The scope lives on the delivery task's stack, so the task that owns it is the
  // task querying it; -1 is the simulation process itself (no task), which is
  // unique by construction when it is the caller.
  const std::optional<weave::Task> me = weave::current_task();
  owner_ = me ? me->id() : -1;
  const auto it = g_frame_revoked.find(owner_);
  prev_ = (it != g_frame_revoked.end()) ? it->second : nullptr;
  // A nullptr entry means "this task's innermost dispatch has no frame"; it is
  // stored rather than absent so the destructor restores the outer frame.
  g_frame_revoked[owner_] = revoked;
}

FrameScope::~FrameScope() {
  if (prev_ != nullptr)
    g_frame_revoked[owner_] = prev_;
  else
    g_frame_revoked.erase(owner_);
}

bool frame_revoked() {
  const std::optional<weave::Task> me = weave::current_task();
  const auto it = g_frame_revoked.find(me ? me->id() : -1);
  return it != g_frame_revoked.end() && it->second != nullptr && *it->second;
}

int frame_len() {
  return g_frame ? static_cast<int>(g_frame->size()) : 0;
}

const std::byte* frame_data() {
  return (g_frame != nullptr && !g_frame->empty()) ? g_frame->data() : nullptr;
}

}  // namespace backend
}  // namespace shuttle::detail

// Core half of the external language boundary: the per-delivery-task frame
// revocation scope shared by every external language. The language tables
// themselves stay in `src/xlang/<lang>/`.

#include "xlang/xlang.hpp"

#include <map>
#include <optional>
#include <weave/task.hpp>

namespace shuttle::detail {
namespace xlang {
namespace {

// Frames whose delivery is in flight, one entry per delivery task, keyed by
// that task's id. A single active coroutine still leaves several deliveries
// parked at once — every blocking entry that has not returned yet from its
// export holds a stack frame in the external process — and their resume order
// is neither LIFO nor FIFO, so a single current-frame pointer would report one
// delivery's flag to another. Task ids are unique and never recycled, so an
// entry left behind by a task that never unwound can never be read again.
std::map<int, const bool*> g_frame_revoked;

}  // namespace

FrameScope::FrameScope(const bool* revoked) {
  // The scope lives on the delivery task's stack, so the task that owns it is
  // the task querying it; -1 is the simulation process itself (no task), which
  // is unique by construction when it is the caller.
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

}  // namespace xlang
}  // namespace shuttle::detail

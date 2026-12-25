// Trigger factory implementations (declarations in trigger.hpp).
//
// A composite trigger with two or more operands is a recipe: its wait lambda
// creates the race state and the racer tasks when the frame enters its delivery
// task, never at construction. after_all arms all legs concurrently (the first
// failure cancels the rest); after_any races all legs and the first successful
// one cancels the rest. A failed leg only settles as a failure when every leg
// has failed (the first exception propagates); otherwise it leaves the wait
// pending. That wait requires a task context (provided by dispatch), not
// construction.

#include "detail/trigger.hpp"

#include <cstddef>
#include <exception>
#include <memory>
#include <shuttle/detail/trace.hpp>
#include <shuttle/trigger.hpp>
#include <utility>
#include <vector>
#include <weave/event.hpp>
#include <weave/sv.hpp>
#include <weave/task.hpp>
#include <weave/time.hpp>

namespace shuttle {

Trigger after(weave::Event& ev) {
  // std::function instantiates against a const target: forward the non-const wait() via shared_ptr
  auto evp = std::make_shared<weave::Event>(ev);
  return Trigger([evp]() { evp->wait(); });
}

Trigger after(weave::Pulse& p) {
  // Same const-target constraint as above: forward through shared_ptr (a Pulse is a shared pimpl,
  // so the copy is cheap).
  auto pp = std::make_shared<weave::Pulse>(p);
  return Trigger([pp]() { pp->wait(); });
}

Trigger after(weave::sv::Edge& e) {
  // Holding the Edge (not an id) keeps the name alive for the lifetime of the trigger and goes
  // through Edge::wait(), i.e. weave's own blocking-point path (cancellation injection, wait graph)
  // — waiting on a raw id would bypass both.
  auto ep = std::make_shared<weave::sv::Edge>(e);
  return Trigger([ep]() { ep->wait(); });
}

Trigger after(weave::duration d) {
  return Trigger([d]() { weave::sleep(d); });
}

Trigger after_all(std::vector<Trigger> trigs) {
  if (trigs.empty()) return Trigger();  // empty set: immediately satisfied
  if (trigs.size() == 1) return trigs.front();
  return Trigger([trigs = std::move(trigs)]() {
    struct State {
      weave::Event fired;
      std::vector<weave::Task> racers;
      std::size_t remaining = 0;
      bool settled = false;  // success or first failure has released the wait
      bool aborted = false;  // the waiter itself was cancelled
      std::exception_ptr error;

      void cancel_except(std::size_t self, const char* why) {
        for (std::size_t j = 0; j < racers.size(); ++j) {
          if (j == self) continue;
          weave::Task& racer = racers[j];
          if (racer.valid() && !racer.done()) racer.cancel(why);
        }
      }
    };
    auto st = std::make_shared<State>();
    st->remaining = trigs.size();
    st->racers.resize(trigs.size());
    detail::trace_trigger()->debug("after_all: racing {} sub-trigger(s)", trigs.size());
    for (std::size_t i = 0; i < trigs.size(); ++i) {
      Trigger leg = trigs[i];
      st->racers[i] = weave::create_task("shuttle-trig-all", [st, i, leg]() {
        try {
          leg.wait();
        } catch (...) {
          if (st->settled || st->aborted) return;  // cancelled by us or by the waiter
          st->settled = true;
          st->error = std::current_exception();
          detail::trace_trigger()->debug(
              "after_all: one sub-trigger failed, cancelling the other(s)");
          st->cancel_except(i, "after_all: another sub-trigger failed");
          st->fired.set();
          return;
        }
        if (st->settled || st->aborted) return;
        if (--st->remaining == 0) {
          st->settled = true;
          st->fired.set();
        }
      });
    }
    try {
      st->fired.wait();
    } catch (...) {
      st->aborted = true;
      st->cancel_except(st->racers.size(), "after_all: waiter cancelled");
      throw;
    }
    if (st->error) std::rethrow_exception(st->error);
  });
}

Trigger after_any(std::vector<Trigger> trigs) {
  if (trigs.empty()) return Trigger();  // empty set: immediately satisfied
  if (trigs.size() == 1) return trigs.front();
  return Trigger([trigs = std::move(trigs)]() {
    struct State {
      weave::Event fired;  // set when one leg succeeds or every leg has failed
      std::vector<weave::Task> racers;
      std::size_t remaining = 0;  // legs that have not failed yet
      bool settled = false;       // the race has a winner; losers must not re-enter
      bool aborted = false;       // the waiter itself was cancelled
      bool all_failed = false;    // every leg failed: propagate the first error
      std::exception_ptr first_error;

      void cancel_except(std::size_t self, const char* why) {
        for (std::size_t j = 0; j < racers.size(); ++j) {
          if (j == self) continue;
          weave::Task& racer = racers[j];
          if (racer.valid() && !racer.done()) racer.cancel(why);
        }
      }
    };
    auto st = std::make_shared<State>();
    st->remaining = trigs.size();
    st->racers.resize(trigs.size());
    detail::trace_trigger()->debug("after_any: racing {} sub-trigger(s)", trigs.size());
    for (std::size_t i = 0; i < trigs.size(); ++i) {
      Trigger leg = trigs[i];
      st->racers[i] = weave::create_task("shuttle-trig-any", [st, i, leg]() {
        try {
          leg.wait();
        } catch (...) {
          if (st->settled || st->aborted) return;  // lost the race, or the waiter was cancelled
          if (!st->first_error) st->first_error = std::current_exception();
          if (--st->remaining == 0) {
            st->settled = true;
            st->all_failed = true;
            detail::trace_trigger()->debug(
                "after_any: every sub-trigger failed, releasing the race as failure");
            st->fired.set();
          } else {
            detail::trace_trigger()->debug(
                "after_any: one sub-trigger failed, other leg(s) still pending");
          }
          return;
        }
        if (st->settled || st->aborted) return;  // lost the race, or the waiter was cancelled
        st->settled = true;
        detail::trace_trigger()->trace("after_any: one sub-trigger succeeded, releasing the race");
        st->cancel_except(i, "after_any: another sub-trigger succeeded first");
        st->fired.set();
      });
    }
    try {
      st->fired.wait();
    } catch (...) {
      st->aborted = true;
      st->cancel_except(st->racers.size(), "after_any: waiter cancelled");
      throw;
    }
    if (st->all_failed) std::rethrow_exception(st->first_error);
  });
}

}  // namespace shuttle

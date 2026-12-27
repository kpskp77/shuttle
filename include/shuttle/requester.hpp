#pragma once

// Request/response sugar: one request topic, one response topic, and a correlation id that
// travels in the frame header (`Meta::corr_id`), never in the payload. Built on the same
// subscription primitives as mailbox (mailbox.hpp), which is a sibling, not a dependency:
// a mailbox is one FIFO, while responses have to be demultiplexed by corr_id, so this file
// keeps its own corr_id -> request-handle table (see the note at the end of mailbox.hpp's header).
//
//   // responder side (any number of them, C++ or SV)
//   shuttle::serve<Req, Resp>("dev.req", "dev.resp",
//                             [](const Req& r, const shuttle::Meta&) {
//                               return Resp{business(r)};   // corr_id is filled in for you
//                             });
//
//   // requester side
//   shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
//   auto handle = client.send_serial(Req{21});
//   for (const auto& resp : handle.wait_for(1, 1_ms)) use(resp);
//
// ── Correlation ─────────────────────────────────────────────────────────
// `Meta::corr_id` is the *correlation id*: allocated by the Requester, echoed by
// whoever answers, used to route each response to its RequestHandle. It is the AMQP
// `correlation_id` idea, scoped to one simulation process.
//
// Nothing in the framework interprets corr_id: the broker copies it verbatim, and only
// Requester/serve give it meaning. A plain publish leaves it 0 (uncorrelated), and any
// subscriber may read it for logging. The public publish family is deliberately untouched —
// `Publisher::publish_now/publish_serial/publish_ordered/publish_unordered` take no corr_id
// and never will: corr_id is a request/response concept, so only the request/response objects
// (Requester::send_*, serve, and SV `shuttle_publisher::reply`) write it.
//
// ── Counting replies ────────────────────────────────────────────────────
// Nothing in the framework knows "how many replies to expect", so the count is
// explicit: wait_for(n, timeout) waits for up to n replies within one deadline,
// wait_for(n) waits until n replies or close(), recv() takes one, and
// try_recv() takes an already queued one without blocking. The request frame's
// subscriber_count() counts every target subscriber, including observers that
// never answer, so it is not a reply count.
//
// ── Lifetime and stale replies ──────────────────────────────────────────
// A RequestHandle holds the only reference to its slot; the Requester keeps a weak
// reference, so dropping the handle (or close()) frees the slot and any reply
// that arrives afterwards is counted in stale_responses() and discarded. This is
// also what makes a shared response topic harmless (still not recommended).
//
// ── Scope ───────────────────────────────────────────────────────────────
// This is C++-side sugar; SV has no responder interface or serve factory. The SV answer
// path is an ordinary subscription — register a plain `shuttle_sink` / `shuttle_sink_nb` /
// `shuttle_sink_with_cleanup` on the request topic and answer inside the callback with
// `shuttle_publisher::reply(resp, meta)`, which echoes meta.corr_id into the response frame
// (see docs/backends.md). Request and response topics must differ:
// a responder publishes the response from inside its request callback, and using the same
// topic would put that frame behind the very callback that publishes it.

#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <shuttle/detail/interface.hpp>
#include <shuttle/detail/trace.hpp>
#include <shuttle/detail/wait.hpp>
#include <shuttle/exception.hpp>
#include <shuttle/meta.hpp>
#include <shuttle/publication.hpp>
#include <shuttle/publisher.hpp>
#include <shuttle/subscription.hpp>
#include <shuttle/trigger.hpp>
#include <shuttle/types.hpp>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>
#include <weave/event.hpp>
#include <weave/sync.hpp>
#include <weave/task.hpp>
#include <weave/time.hpp>

namespace shuttle {

namespace detail {

inline std::uint32_t& corr_id_counter() {
  static std::uint32_t counter = 0;
  return counter;
}

// Next id to use; 0 never comes back (0 means "this frame is not correlated").
inline std::uint32_t take_corr_id() {
  std::uint32_t& counter = corr_id_counter();
  if (++counter == 0) counter = 1;
  return counter;
}

struct RequestAccess;  // named construction channel, defined below

// One outstanding request: the replies that already arrived for it.
template <typename TResp>
struct RequestState {
  std::deque<TResp> items;
  weave::Event wake;
  bool closed = false;
};

// Shared by the Requester and its request handles: one response subscription, the demux
// table (corr_id -> weak RequestState) and the stale counter. Weak entries are what make
// "drop the handle" free the slot: a response for an expired slot is stale.
template <typename TResp>
struct ResponseTable {
  std::map<std::uint32_t, std::weak_ptr<RequestState<TResp>>> inflight;
  std::uint64_t stale = 0;
  Subscription sub;

  void prune() {
    for (auto it = inflight.begin(); it != inflight.end();) {
      if (it->second.expired())
        it = inflight.erase(it);
      else
        ++it;
    }
  }

  // Delivery path (nonblocking entry): route one response to its request handle.
  void deliver(const TResp& resp, std::uint32_t corr_id) {
    auto it = inflight.find(corr_id);
    if (it == inflight.end()) {
      ++stale;  // response for a request that was closed or already dropped
      trace_requester()->trace("reply corr={} has no live request, discarding (stale {})", corr_id,
                               stale);
      return;
    }
    auto state = it->second.lock();
    if (!state) {
      ++stale;
      inflight.erase(it);
      trace_requester()->trace("reply corr={} belongs to a dropped request, discarding (stale {})",
                               corr_id, stale);
      return;
    }
    if (state->closed) {
      ++stale;
      trace_requester()->trace("reply corr={} belongs to a closed request, discarding (stale {})",
                               corr_id, stale);
      return;
    }
    trace_requester()->trace("reply corr={} routed to its request handle (queued {})", corr_id,
                             state->items.size() + 1);
    state->items.push_back(resp);
    state->wake.set();
  }
};

// Blocks until the request's queue is non-empty, the deadline passes, or the slot
// is closed. The queue is checked before waiting on the deadline, so a reply
// that is already there is never lost to a timeout.
template <typename TResp>
bool wait_reply(const std::shared_ptr<RequestState<TResp>>& state,
                std::optional<weave::time_point> deadline) {
  while (state->items.empty()) {
    if (state->closed) return false;
    if (!wait_wake(state->wake, deadline)) return false;
  }
  return true;
}

// `req_name` may be a pattern (serve() accepts one) while `resp_topic` is the
// concrete name the responder publishes to: the rule only needs the two to
// differ as strings, so one check serves both callers.
inline void check_topics(const std::string& req_topic, const std::string& resp_topic) {
  if (req_topic == resp_topic)
    throw std::invalid_argument(
        "shuttle: request and response topics must differ (the responder publishes the response "
        "from inside the request callback, so the same topic would deadlock the serial chain)");
  if (req_topic.empty() || resp_topic.empty())
    throw std::invalid_argument("shuttle: request/response needs two non-empty topic names");
}

}  // namespace detail

// Handle for one outstanding request: the replies that belong to it. revoke() is
// "this request is no longer wanted" in one step — the frame is revoked (so a
// parked responder is released and its answer withheld) and the handle stops
// accepting replies; close() keeps only the close half, for a caller that wants
// to stop listening while the responders still do their work.
template <typename TResp>
class RequestHandle {
public:
  RequestHandle() = default;

  [[nodiscard]] bool valid() const { return static_cast<bool>(state_); }
  [[nodiscard]] std::uint32_t corr_id() const { return corr_id_; }
  // The request frame (counters: subscriber_count() is every target subscriber,
  // not the reply count; failures() if a responder's handler threw)
  [[nodiscard]] Publication publication() const { return pub_; }
  // Replies that already arrived and are waiting to be taken
  [[nodiscard]] std::size_t queued() const { return state_ ? state_->items.size() : 0; }
  [[nodiscard]] bool closed() const { return !state_ || state_->closed; }

  // Next reply; blocks until one arrives (use the timed form unless a responder
  // is guaranteed to answer).
  std::optional<TResp> recv() {
    if (!state_) return std::nullopt;
    if (!detail::wait_reply(state_, std::nullopt)) return std::nullopt;
    return take();
  }

  // Next reply, giving up after `timeout` (nullopt = none arrived in time; the
  // slot stays alive, so a later reply is still accepted).
  std::optional<TResp> recv(weave::duration timeout) {
    if (!state_) return std::nullopt;
    if (!detail::wait_reply(state_, weave::now() + timeout)) {
      detail::trace_requester()->trace("request corr={} received no reply before the deadline",
                                       corr_id_);
      return std::nullopt;
    }
    return take();
  }

  // Oldest queued reply without blocking; nullopt when the queue is empty, the
  // handle is invalid, or it is closed.
  [[nodiscard]] std::optional<TResp> try_recv() {
    if (!state_ || state_->items.empty()) return std::nullopt;
    return take();
  }

  // Up to `n` replies; blocks until n replies arrive or the handle is closed or
  // revoked.
  std::vector<TResp> wait_for(std::size_t n) { return wait_for_impl(n, std::nullopt); }

  // Up to `n` replies, giving up after `timeout`. Fewer than n means some
  // responder did not answer (or answered later, which is a stale reply).
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout) {
    return wait_for_impl(n, weave::now() + timeout);
  }

  // Revoke the request frame and stop accepting replies: the composition a
  // caller would otherwise write by hand (`publication().revoke()` plus
  // `close()`), because the request's own frame inherits the caller's
  // decision and a reply to a frame nobody wants is not worth delivering. The
  // return value is what `revoke()` on the frame answered — false when the
  // frame was already terminal or already revoking; the handle is closed
  // either way.
  bool revoke() {
    const bool accepted = pub_.valid() && pub_.revoke();
    close();
    return accepted;
  }

  // Stop accepting replies: the slot is freed, later replies become stale, and
  // a blocked recv() returns nullopt.
  void close() {
    if (!state_ || state_->closed) return;
    detail::trace_requester()->debug("request corr={} closed ({} unread replies discarded)",
                                     corr_id_, state_->items.size());
    state_->closed = true;
    state_->items.clear();
    state_->wake.set();
    if (close_) close_();
  }

private:
  std::shared_ptr<detail::RequestState<TResp>> state_;
  std::function<void()> close_;  // erases the slot from the requester's table
  std::uint32_t corr_id_ = 0;
  Publication pub_;

  TResp take() {
    TResp msg = std::move(state_->items.front());
    state_->items.pop_front();
    // Clear the level flag when the queue runs dry, otherwise the next wait
    // returns immediately and spins.
    if (state_->items.empty()) state_->wake.clear();
    return msg;
  }

  std::vector<TResp> wait_for_impl(std::size_t n, std::optional<weave::time_point> deadline) {
    std::vector<TResp> out;
    if (!state_) return out;
    while (out.size() < n) {
      if (state_->closed) break;
      if (!detail::wait_reply(state_, deadline)) break;
      out.push_back(take());
    }
    if (out.size() < n)
      detail::trace_requester()->debug(
          "request corr={} got {} of {} expected replies{} (closed={})", corr_id_, out.size(), n,
          deadline.has_value() && !state_->closed ? " before the deadline" : "",
          state_->closed ? 1 : 0);
    return out;
  }

  RequestHandle(std::shared_ptr<detail::RequestState<TResp>> state, std::function<void()> close,
                std::uint32_t corr_id, Publication pub)
      : state_(std::move(state)),
        close_(std::move(close)),
        corr_id_(corr_id),
        pub_(std::move(pub)) {}

  friend struct detail::RequestAccess;
};

namespace detail {

struct RequestAccess {
  template <typename TResp>
  static RequestHandle<TResp> make(std::shared_ptr<RequestState<TResp>> state,
                                   std::function<void()> close, std::uint32_t corr_id,
                                   Publication pub) {
    return RequestHandle<TResp>(std::move(state), std::move(close), corr_id, std::move(pub));
  }
};

}  // namespace detail

// Request side: publishes on the request topic and demultiplexes the responses.
// CReq/CResp are optional byte codec types, defaulting to Codec<TReq>/Codec<TResp>: a type
// with a codec crosses an SV or byte boundary automatically, a type without one still works
// within C++. Neither codec sets the tag.
template <typename TReq, typename TResp, typename CReq = Codec<TReq>, typename CResp = Codec<TResp>>
class Requester {
public:
  Requester(std::string req_topic, std::string resp_topic)
      : req_topic_(std::move(req_topic)),
        resp_topic_(std::move(resp_topic)),
        table_(std::make_shared<detail::ResponseTable<TResp>>()) {
    detail::check_topics(req_topic_, resp_topic_);
    state_ = std::make_shared<State>(req_topic_, resp_topic_, table_);
  }

  [[nodiscard]] bool valid() const { return static_cast<bool>(state_); }
  [[nodiscard]] const std::string& req_topic() const { return req_topic_; }
  [[nodiscard]] const std::string& resp_topic() const { return resp_topic_; }
  // The corr_id the next send_*() will use (diagnostics / cross-language assertions)
  [[nodiscard]] std::uint32_t next_corr_id() const { return detail::corr_id_counter() + 1; }
  [[nodiscard]] std::size_t inflight() const {
    std::size_t n = 0;
    for (const auto& [corr_id, slot] : table_->inflight) {
      (void)corr_id;  // the slot alone decides liveness; the id is not needed here
      if (!slot.expired()) ++n;
    }
    return n;
  }
  // Responses whose corr_id belonged to no live request (closed / dropped handles)
  [[nodiscard]] std::uint64_t stale_responses() const { return table_->stale; }

  // Same four flavors and parameter shapes as Publisher: send_serial /
  // send_ordered / send_unordered / send_now map 1:1 onto publish_serial /
  // publish_ordered / publish_unordered / publish_now. The mode suffix is
  // never dropped: `serial` is the default delivery, not an unnamed special
  // case. The request is taken by value so a prvalue (`send_serial(Req{21})`) is
  // elided into the frame rather than copied.
  RequestHandle<TResp> send_serial(TReq req, Trigger trig = {}) const {
    return send_impl(std::move(req), [trig = std::move(trig)](const std::shared_ptr<State>& st,
                                                              TReq&& msg, std::uint32_t corr_id) {
      return detail::pub_serial(st->pub.topic(), std::make_shared<const TReq>(std::move(msg)),
                                detail::type_ops<TReq, CReq>(), trig, corr_id);
    });
  }
  RequestHandle<TResp> send_ordered(TReq req, Trigger trig = {}) const {
    return send_impl(std::move(req), [trig = std::move(trig)](const std::shared_ptr<State>& st,
                                                              TReq&& msg, std::uint32_t corr_id) {
      return detail::pub_ordered(st->pub.topic(), std::make_shared<const TReq>(std::move(msg)),
                                 detail::type_ops<TReq, CReq>(), trig, corr_id);
    });
  }
  RequestHandle<TResp> send_unordered(TReq req, Trigger trig = {}) const {
    return send_impl(std::move(req), [trig = std::move(trig)](const std::shared_ptr<State>& st,
                                                              TReq&& msg, std::uint32_t corr_id) {
      return detail::pub_unordered(st->pub.topic(), std::make_shared<const TReq>(std::move(msg)),
                                   detail::type_ops<TReq, CReq>(), trig, corr_id);
    });
  }
  // Synchronous flavor: only the nonblocking-entry responders run on the
  // publisher's stack; blocking ones end up on the background chain per policy.
  RequestHandle<TResp> send_now(TReq req, NowPolicy policy = NowPolicy::defer) const {
    return send_impl(std::move(req), [policy](const std::shared_ptr<State>& st, TReq&& msg,
                                              std::uint32_t corr_id) {
      return detail::pub_now(st->pub.topic(), std::make_shared<const TReq>(std::move(msg)),
                             detail::type_ops<TReq, CReq>(), policy, corr_id);
    });
  }

private:
  struct State {
    State(std::string req_topic, std::string resp_topic,
          std::shared_ptr<detail::ResponseTable<TResp>> table)
        : pub(std::move(req_topic)), table_(std::move(table)), resp_topic(std::move(resp_topic)) {
      // Weak capture: the subscription lives inside the table (table->sub), so a
      // strong capture would be a cycle.
      std::weak_ptr<detail::ResponseTable<TResp>> weak = table_;
      // `resp_topic` (the parameter) is already moved into the member above.
      table_->sub = detail::sub_typed(
          this->resp_topic, detail::type_ops<TResp, CResp>(),
          [weak](const void* payload, const Meta& meta) {
            auto t = weak.lock();
            if (!t) return;
            const TResp& msg = *static_cast<const TResp*>(payload);
            t->deliver(msg, meta.corr_id);  // correlation comes from the frame header
          },
          detail::Capability::nonblocking);
    }

    Publisher<TReq, CReq> pub;
    std::shared_ptr<detail::ResponseTable<TResp>> table_;
    std::string resp_topic;
  };

  template <typename Publish>
  RequestHandle<TResp> send_impl(TReq req, Publish&& publish) const {
    if (!state_) throw std::logic_error("shuttle: empty Requester handle");
    std::shared_ptr<State> st = state_;
    table_->prune();
    // The id must exist before the frame does: a responder reached synchronously
    // (send_now + nonblocking entry) may publish its response inside publish().
    const std::uint32_t corr_id = detail::take_corr_id();

    auto slot = std::make_shared<detail::RequestState<TResp>>();
    table_->inflight[corr_id] = slot;  // before publishing: a response may arrive inline
    detail::trace_requester()->trace("request corr={} on '{}' -> '{}'", corr_id, req_topic_,
                                     resp_topic_);
    Publication pub = publish(st, std::move(req), corr_id);
    auto table = table_;
    return detail::RequestAccess::make<TResp>(
        slot, [table, corr_id] { table->inflight.erase(corr_id); }, corr_id, pub);
  }

  std::string req_topic_;
  std::string resp_topic_;
  std::shared_ptr<detail::ResponseTable<TResp>> table_;
  std::shared_ptr<State> state_;
};

// Responder sugar: subscribe to the request topic and publish the handler's
// return value on the response topic, with the correlation id echoed from the
// request. The handler may throw: that is recorded as the request frame's
// delivery Failure. `serve` with an `on_cleanup` argument is the same registration
// plus the cleanup hook of the three-argument subscribe overload. On the SV side answer through a
// plain sink's task `shuttle_invoke` (blocking) or function `shuttle_invoke_nb` (nonblocking), plus
// `shuttle_publisher::reply` from inside the callback; a skeleton that answers
// asynchronously still writes the composition by hand and decodes the raw payload
// itself, because no framework object can decide when such a service is done.
//
// The entry is chosen exactly like subscribe(): a plain handler registers the
// blocking entry (a responder usually consumes simulation time), nb(handler) the
// nonblocking one. Deliberately no runtime entry flag: one registration =
// one entry, and the entry must be visible at the call site (on the SV side that is
// a task `shuttle_sink::shuttle_invoke` vs a function `shuttle_sink_nb::shuttle_invoke_nb`).
//
// The response goes out through publish_now with NowPolicy::skip, so with
// nb(handler) the whole round trip completes on the requester's stack: no task
// switch, no simulation time spent, and the requester holds the reply as soon
// as its send_now() returns. A blocking entry on the response topic is never a
// reply target (it is counted skipped); watch replies with nb() and tell them
// apart by Meta::corr_id.
namespace detail {

template <typename TReq, typename TResp, typename CReq, typename CResp, typename F>
auto serve_body(std::string resp_topic, F&& handler) {
  static_assert(
      std::is_invocable_r_v<TResp, F&, const TReq&, const Meta&>,
      "shuttle: serve handler signature should be TResp(const TReq&, const shuttle::Meta&)");
  auto resp_pub = std::make_shared<Publisher<TResp, CResp>>(std::move(resp_topic));
  return [resp_pub, fn = std::forward<F>(handler)](const TReq& req, const Meta& meta) mutable {
    TResp resp = fn(req, meta);
    // Same as resp_pub->publish_now(resp), plus the correlation id that the
    // public quartet has no parameter for. `skip` keeps every blocking entry off
    // the reply path for good: a reply is half of a rendezvous, and a copy
    // queued behind a blocking observer's chain is a reply in name only. Every
    // nonblocking subscriber (in particular the requester) is served inline, so
    // the reply exists before the publisher returns.
    detail::pub_now(resp_pub->topic(), std::make_shared<const TResp>(std::move(resp)),
                    detail::type_ops<TResp, CResp>(), NowPolicy::skip, meta.corr_id);
  };
}

}  // namespace detail

template <typename TReq, typename TResp, typename CReq = Codec<TReq>, typename CResp = Codec<TResp>,
          typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler) {
  detail::check_topics(req_pattern, resp_topic);
  const std::string req_name = req_pattern;  // diagnostics after the move
  const std::string resp_name = resp_topic;  // diagnostics after the move
  auto body =
      detail::serve_body<TReq, TResp, CReq, CResp>(std::move(resp_topic), std::forward<F>(handler));
  auto sub = subscribe<TReq, CReq>(std::move(req_pattern), std::move(body));
  detail::trace_requester()->debug("responder registered on '{}' -> '{}' (blocking entry)",
                                   req_name, resp_name);
  return sub;
}

template <typename TReq, typename TResp, typename CReq = Codec<TReq>, typename CResp = Codec<TResp>,
          typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, NonBlocking<F> handler) {
  detail::check_topics(req_pattern, resp_topic);
  const std::string req_name = req_pattern;  // diagnostics after the move
  const std::string resp_name = resp_topic;  // diagnostics after the move
  auto body =
      detail::serve_body<TReq, TResp, CReq, CResp>(std::move(resp_topic), std::move(handler.fn));
  auto sub = subscribe<TReq, CReq>(std::move(req_pattern), nb(std::move(body)));
  detail::trace_requester()->debug("responder registered on '{}' -> '{}' (nonblocking entry)",
                                   req_name, resp_name);
  return sub;
}

// serve() with a cleanup hook: the responder body and the reply plumbing are the same, the
// registration is the one the three-argument subscribe overload makes. `on_cleanup` receives the
// request the handler got and runs in the revoking process, before the handler is cancelled at its
// next in-weave blocking point — the target settles `revoked` whatever the handler then does,
// including returning normally. A nonblocking entry cannot carry a cleanup hook; reject
// `nb(handler)` with a dedicated deleted overload so the diagnostic names the actual restriction.
template <typename TReq, typename TResp, typename CReq = Codec<TReq>, typename CResp = Codec<TResp>,
          typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler, R&& on_cleanup) {
  detail::check_topics(req_pattern, resp_topic);
  const std::string req_name = req_pattern;  // diagnostics after the move
  const std::string resp_name = resp_topic;  // diagnostics after the move
  auto body =
      detail::serve_body<TReq, TResp, CReq, CResp>(std::move(resp_topic), std::forward<F>(handler));
  auto sub =
      subscribe<TReq, CReq>(std::move(req_pattern), std::move(body), std::forward<R>(on_cleanup));
  detail::trace_requester()->debug("responder registered on '{}' -> '{}' (blocking entry, cleanup)",
                                   req_name, resp_name);
  return sub;
}

template <typename TReq, typename TResp, typename CReq = Codec<TReq>, typename CResp = Codec<TResp>,
          typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic, NonBlocking<F> handler,
                   R&& on_cleanup) = delete;

}  // namespace shuttle

// Mailbox demo: "wait for the next frame" instead of "let a callback handle each
// frame" — a subscription with a queue attached to it (see include/shuttle/mailbox.hpp).
//
// The subscription callback only copies the frame into the queue, so it runs on
// the nonblocking entry: `publish_now` fills a mailbox synchronously on the
// publisher's stack, and `serial`/`ordered` fill it from their background
// units. Consuming the frames is then your own process line's business, which is
// what makes "collect N frames, then decide" possible at all.
//
// This is the C++ half of the demo; examples/shuttle_demo_mailbox.sv shows the SV API
// (shuttle_mailbox, pure SV — no DPI entry).
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_<subject>.sv):
// exposes void shuttle_demo_<subject>(), called in order by examples/shuttle_demo.cpp.

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <weave/weave.hpp>

using namespace weave::literals;

// ── Message type ─────────────────────────────────────────────────────────
// The payload field is called `data`, not `value`: MailboxItem exposes the payload
// as `.value`, so `item->value.data` stays readable.
struct MailSample {
  std::uint32_t ch = 0;
  std::uint32_t data = 0;
};
SHUTTLE_REFLECT(MailSample, ch, data)

void shuttle_demo_mailbox() {
  // ── A mailbox is an ordinary subscriber ────────────────────────────────
  // It joins the target set of every matching publication (so it shows up in
  // Publication::subscriber_count() and in topic subscriber counts) and honours
  // wildcards and retained replay like any other subscription. There is no
  // broker-side mailbox state and no third entry kind.
  auto box = shuttle::mailbox<MailSample>("mb.demo");
  shuttle::Publisher<MailSample> pub("mb.demo");
  for (std::uint32_t v = 1; v <= 3; ++v)
    pub.publish_now(MailSample{0, v}, shuttle::NowPolicy::skip);
  std::printf("[mailbox] publish_now filled it synchronously: size=%zu received=%llu\n", box.size(),
              static_cast<unsigned long long>(box.received()));
  if (box.size() != 3)
    throw std::logic_error("shuttle_demo_mailbox: publish_now must fill the queue inline");

  // ── The pull side: drain in your own process line ──────────────────────
  // recv(timeout) returns nullopt when nothing arrives in time and never loses a
  // frame (a late frame stays queued), so a drain loop is safe.
  std::size_t drained = 0;
  std::uint32_t sum = 0;
  while (auto item = box.recv(1_ms)) {
    ++drained;
    sum += item->value.data;
  }
  std::printf("[mailbox] drained %zu frame(s) (sum=%u), then recv(1ms) returned empty\n", drained,
              sum);
  if (drained != 3 || sum != 6)
    throw std::logic_error("shuttle_demo_mailbox: lost frames while draining");

  // ── Mailbox and Publication answer different questions ─────────────────
  // Publication::wait() = "every subscriber's callback has finished";
  // Mailbox::recv()     = "a frame arrived". Request/response usually needs both.
  pub.publish_serial(MailSample{0, 7}).wait();
  auto next = box.recv();  // already queued by the time wait() returned
  std::printf("[mailbox] recv() got data=%u seq=%llu\n", next.value.data,
              static_cast<unsigned long long>(next.meta.topic_seq));
  if (next.value.data != 7)
    throw std::logic_error("shuttle_demo_mailbox: recv() returned the wrong frame");

  // ── Bounded mailbox: the queue stops growing, the losses are counted ───
  // max_pending == 0 (the default) is unbounded. A bounded mailbox counts frames
  // that reached it and were then dropped in overflowed() — separate from
  // Subscription::dropped(), which counts frames that never reached it at all.
  auto capped = shuttle::mailbox<MailSample>(
      "mb.cap", shuttle::SubOptions{2, shuttle::OverflowPolicy::drop_oldest});
  shuttle::Publisher<MailSample> cap_pub("mb.cap");
  for (std::uint32_t v = 1; v <= 5; ++v)
    cap_pub.publish_now(MailSample{0, v}, shuttle::NowPolicy::skip);
  auto kept_first = capped.try_recv();
  auto kept_second = capped.try_recv();
  // received() counts frames *accepted into the queue*, so under drop_oldest it
  // includes the ones that were later evicted (5 accepted, 3 evicted here);
  // overflowed() is the eviction count. Do not derive one from the other.
  std::printf("[capped] drop_oldest: capacity=2 received=%llu overflowed=%llu survivors=%u,%u\n",
              static_cast<unsigned long long>(capped.received()),
              static_cast<unsigned long long>(capped.overflowed()), kept_first->value.data,
              kept_second->value.data);
  if (capped.size() != 0 || capped.received() != 5 || capped.overflowed() != 3 ||
      kept_first->value.data != 4 || kept_second->value.data != 5)
    throw std::logic_error("shuttle_demo_mailbox: drop_oldest accounting is wrong");

  // drop_newest instead refuses the incoming frame, so the two counters differ:
  // with the same capacity and the same burst, received() == 2 but overflowed() == 3,
  // and the survivors are the *oldest* two.
  auto newest = shuttle::mailbox<MailSample>(
      "mb.cap2", shuttle::SubOptions{2, shuttle::OverflowPolicy::drop_newest});
  shuttle::Publisher<MailSample> cap2_pub("mb.cap2");
  for (std::uint32_t v = 1; v <= 5; ++v)
    cap2_pub.publish_now(MailSample{0, v}, shuttle::NowPolicy::skip);
  auto newest_first = newest.try_recv();
  auto newest_second = newest.try_recv();
  std::printf("[capped] drop_newest: capacity=2 received=%llu overflowed=%llu survivors=%u,%u\n",
              static_cast<unsigned long long>(newest.received()),
              static_cast<unsigned long long>(newest.overflowed()), newest_first->value.data,
              newest_second->value.data);
  if (newest.received() != 2 || newest.overflowed() != 3 || newest_first->value.data != 1 ||
      newest_second->value.data != 2)
    throw std::logic_error("shuttle_demo_mailbox: drop_newest accounting is wrong");

  // ── OverflowPolicy::reject: the overflow becomes a normal delivery Failure ──
  // No new accounting channel: the frame did not reach this subscriber, so it is
  // reported like any other callback failure.
  auto strict = shuttle::mailbox<MailSample>(
      "mb.reject", shuttle::SubOptions{1, shuttle::OverflowPolicy::reject});
  shuttle::Publisher<MailSample> strict_pub("mb.reject");
  strict_pub.publish_serial(MailSample{0, 1}).wait();  // fills the only slot
  auto rejected_pub = strict_pub.publish_serial(MailSample{0, 2});
  rejected_pub.wait();
  for (const auto& f : rejected_pub.failures()) {
    std::string text = "<non-std exception>";
    try {
      if (f.error) std::rethrow_exception(f.error);
    } catch (const std::exception& e) {
      text = e.what();
    } catch (...) {
    }
    std::printf("[reject] subscriber %s -> %s\n", f.subscriber.c_str(), text.c_str());
  }
  if (rejected_pub.failures().size() != 1)
    throw std::logic_error("shuttle_demo_mailbox: reject must surface as one delivery Failure");

  // ── reject via publish_now: the overflow exception is rethrown to the caller ──
  // publish_now delivers on the publisher's stack, so the mailbox's overflow — thrown by its
  // nonblocking entry — propagates back to the publishing process as the concrete type, instead
  // of being recorded as a delivery Failure (which is what the background flavors do).
  auto strict_now = shuttle::mailbox<MailSample>(
      "mb.reject.now", shuttle::SubOptions{1, shuttle::OverflowPolicy::reject});
  shuttle::Publisher<MailSample> strict_now_pub("mb.reject.now");
  strict_now_pub.publish_now(MailSample{0, 1}, shuttle::NowPolicy::skip);  // fills the only slot
  bool caught_overflow = false;
  try {
    strict_now_pub.publish_now(MailSample{0, 2}, shuttle::NowPolicy::skip);
  } catch (const shuttle::MailboxOverflowError& e) {
    caught_overflow = true;
    std::printf("[reject-now] overflow rethrown to the caller: %s\n", e.what());
  }
  if (!caught_overflow || strict_now.size() != 1)
    throw std::logic_error("shuttle_demo_mailbox: publish_now must rethrow MailboxOverflowError");

  // ── OverflowPolicy::block cannot be honoured ───────────────────────────
  // The callback may run inside publish_now; blocking the deliverer there would
  // deadlock the publisher. Rejected at construction, not at delivery time.
  try {
    auto bad = shuttle::mailbox<MailSample>("mb.block",
                                            shuttle::SubOptions{1, shuttle::OverflowPolicy::block});
    (void)bad;
    throw std::logic_error(
        "shuttle_demo_mailbox: a bounded mailbox accepted OverflowPolicy::block");
  } catch (const std::invalid_argument& e) {
    std::printf("[block] rejected at construction: %s\n", e.what());
  }

  // ── Copies share one queue ─────────────────────────────────────────────
  auto alias = box;
  pub.publish_now(MailSample{0, 9}, shuttle::NowPolicy::skip);
  auto taken = alias.try_recv();
  std::printf("[alias] a copy reads the same queue (data=%u, %zu left in the original)\n",
              taken->value.data, box.size());
  if (!taken || taken->value.data != 9 || box.size() != 0)
    throw std::logic_error("shuttle_demo_mailbox: copies must share one queue");

  // ── close(): queued frames stay readable, then MailboxClosed ───────────
  pub.publish_now(MailSample{0, 11}, shuttle::NowPolicy::skip);
  box.close();
  if (!box.closed()) throw std::logic_error("shuttle_demo_mailbox: closed() must report the close");
  auto after_close = box.try_recv();  // still readable: close() stops new frames only
  std::string closed_text;
  try {
    (void)box.recv(1_ms);
  } catch (const shuttle::MailboxClosed& e) {
    closed_text = e.what();
  }
  std::printf("[close] drains to %u, then recv() throws: %s\n", after_close->value.data,
              closed_text.c_str());
  if (!after_close || closed_text.empty())
    throw std::logic_error("shuttle_demo_mailbox: close() must keep queued frames readable");

  // ── Minimal request/response without a correlation id ──────────────────
  // The pattern from mailbox.hpp's header comment: one request topic, one resp
  // topic, one responder, one request outstanding at a time. This is enough for a
  // fixed pair of components — reach for shuttle::Requester (requester.hpp) once
  // several requests can be in flight, because the responses then need a
  // correlation id to be told apart (Requester puts it in the frame header for you).
  auto resps = shuttle::mailbox<MailSample>("mb.resp");
  shuttle::Publisher<MailSample> resp_pub("mb.resp");
  auto responder =
      shuttle::subscribe<MailSample>("mb.req", [&](const MailSample& s, const shuttle::Meta&) {
        resp_pub.publish_serial(MailSample{s.ch, s.data * 2});
      });
  shuttle::Publisher<MailSample> req_pub("mb.req");
  req_pub.publish_serial(MailSample{3, 21}).wait();  // the responder's callback has returned
  auto resp = resps.recv(1_ms);
  if (!resp) throw std::logic_error("shuttle_demo_mailbox: no reply arrived");
  std::printf("[rpc] request data=21 -> reply ch=%u data=%u\n", resp->value.ch, resp->value.data);
  if (resp->value.data != 42) throw std::logic_error("shuttle_demo_mailbox: wrong reply");
}

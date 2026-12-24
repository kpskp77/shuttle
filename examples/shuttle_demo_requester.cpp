// Request/response demo: two components that never share a C++ object with each
// other — the device models register responders at construction time, the test
// driver (a separate component, created later) sends queries and collects the
// answers.
//
// This is the pattern to use when the responder side is decoupled from the
// requester side: the rendezvous is the framework's, not the application's —
//   · responder: serve<Req, Resp>(req_topic, resp_topic, handler) copies the
//     request's correlation id (Meta::corr_id) into the response frame and
//     publishes it;
//   · requester: Requester<Req, Resp>(req_topic, resp_topic) allocates the
//     corr_id before publishing, hands it to the broker as frame header data,
//     and demultiplexes the resps back to the call that waited for them.
//
// Same public headers as any user; built for both backends (systemc locally,
// svdpi inside the simulator).
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_<subject>.sv):
// exposes void shuttle_demo_<subject>(), called in order by examples/shuttle_demo.cpp.

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>
#include <weave/weave.hpp>

using namespace weave::literals;

// ── Message types ────────────────────────────────────────────────────────
// Pure domain data: the correlation id is NOT a payload field. It rides in the
// frame header (shuttle::Meta::corr_id), so any type can be used as a request or
// response — including a third-party struct you cannot modify — and the
// encoding of your payload stays exactly the fields you declared.
struct RegReq {
  std::uint32_t addr = 0;
};
SHUTTLE_REFLECT(RegReq, addr)

struct RegResp {
  std::uint32_t status = 0;
  std::uint32_t value = 0;
};
SHUTTLE_REFLECT(RegResp, status, value)

// ── Responder component: a register block ────────────────────────────────
// It only knows its own address window and its own topics. It does not know who
// asks, how many askers there are, or when. Declaring the subscription in the
// constructor is the usual shape: the component is constructed at init and stays
// registered for the whole simulation.
class RegisterBlock {
public:
  RegisterBlock(std::string req_topic, std::string resp_topic, std::uint32_t base)
      : req_topic_(std::move(req_topic)),
        resp_topic_(std::move(resp_topic)),
        base_(base),
        // serve() registers on the blocking entry (a responder usually consumes
        // simulation time) and echoes the request's corr_id into the resp.
        responder_(shuttle::serve<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>(
            req_topic_, resp_topic_, [this](const RegReq& req, const shuttle::Meta&) {
              RegResp resp;
              const bool hit = (req.addr >= base_ && req.addr < base_ + 0x100);
              resp.status = hit ? 0 : 1;  // 0 = decoded, 1 = outside this window
              resp.value = hit ? 0x1000 + (req.addr - base_) : 0;
              return resp;
            })) {}

  ~RegisterBlock() = default;  // the Subscription member unsubscribes

  [[nodiscard]] const std::string& req_topic() const { return req_topic_; }
  [[nodiscard]] const std::string& resp_topic() const { return resp_topic_; }

private:
  // Declaration order matters: `responder_` is destroyed first, so the callback
  // can never run after `this` is gone.
  std::string req_topic_;
  std::string resp_topic_;
  std::uint32_t base_;
  shuttle::Subscription responder_;
};

// ── Requester component: a test driver ───────────────────────────────────
// It never sees the responders: it publishes on the request topic and waits for
// resps on the resp topic.
class TestDriver {
public:
  TestDriver(std::string req_topic, std::string resp_topic)
      : client_(std::move(req_topic), std::move(resp_topic)) {}

  [[nodiscard]] shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>& client() { return client_; }

  // wait_all() uses the "every target replies once" convention, i.e. it waits
  // for publication().subscriber_count() resps. That is the responder count
  // only when nothing else subscribes to the request topic (see the observer
  // case below, and use wait_for(n) when the two differ).
  [[nodiscard]] std::vector<RegResp> query(std::uint32_t addr, weave::duration timeout) {
    auto call = client_.send_serial(RegReq{addr});
    auto resps = call.wait_all(timeout);
    std::printf("[driver] addr=0x%02x corr_id=%u -> %zu resp(s), %zu target(s)\n", addr,
                call.corr_id(), resps.size(), call.publication().subscriber_count());
    for (const auto& r : resps)
      std::printf("[driver]   status=%u value=0x%05x\n", r.status, r.value);
    return resps;
  }

private:
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> client_;
};

void shuttle_demo_requester() {
  // ── Two responder components, one topic pair ──────────────────────────
  // Each block covers a different address window; both are targets of every
  // request, so a query gets one resp per block.
  RegisterBlock low_block("reg.req", "reg.resp", 0x0000);
  RegisterBlock high_block("reg.req", "reg.resp", 0x0100);

  // The driver is created afterwards — it shares no object with the blocks.
  TestDriver driver("reg.req", "reg.resp");

  // ── One request, two resps ───────────────────────────────────────────
  auto resps = driver.query(0x0004, 1_ms);
  if (resps.size() != 2)
    throw std::logic_error("shuttle_demo_requester: expected one reply per responder");
  // The two blocks answered the same request with different verdicts.
  if (resps[0].status + resps[1].status != 1)
    throw std::logic_error("shuttle_demo_requester: exactly one block should decode the address");

  // ── Two requests in flight at once ─────────────────────────────────────
  // Nothing serialises the calls: send both, then wait for each. The resp
  // demultiplexing is what keeps them apart, so the answers stay paired with
  // their request even though they travel on the same resp topic.
  auto call_a = driver.client().send_serial(RegReq{0x0006});
  auto call_b = driver.client().send_serial(RegReq{0x0102});
  if (call_a.corr_id() == call_b.corr_id())
    throw std::logic_error("shuttle_demo_requester: each call needs its own corr_id");

  auto resps_b = call_b.wait_all(1_ms);
  auto resps_a = call_a.wait_all(1_ms);  // deliberately taken out of order
  if (resps_a.size() != 2 || resps_b.size() != 2)
    throw std::logic_error("shuttle_demo_requester: both calls should get both replies");
  // Call A asked for 0x0006 (low window): the low block answers 0x1006, the high
  // block reports "outside". Demultiplexing must not swap the two answers.
  std::uint32_t a_decoded = 0, b_decoded = 0;
  for (const auto& r : resps_a)
    if (r.status == 0) a_decoded = r.value;
  for (const auto& r : resps_b)
    if (r.status == 0) b_decoded = r.value;
  if (a_decoded != 0x1006 || b_decoded != 0x1002)
    throw std::logic_error("shuttle_demo_requester: replies were not paired with their request");
  std::printf("[driver] demux ok: A=0x%05x B=0x%05x\n", a_decoded, b_decoded);

  // ── A subscriber that only observes ────────────────────────────────────
  // It counts requests on the request topic and answers nothing. It is still a
  // target of the request, so subscriber_count() becomes 3 while only two
  // resps will ever arrive — wait_all() would burn its whole timeout waiting
  // for the observer. wait_for(<responders>) is the right tool here.
  std::size_t observed = 0;
  auto observer = shuttle::subscribe<RegReq, shuttle::Codec<RegReq>>(
      "reg.req", [&](const RegReq&, const shuttle::Meta&) { ++observed; });
  auto observed_call = driver.client().send_serial(RegReq{0x0007});
  auto observed_resps = observed_call.wait_for(2, 1_ms);
  observer.unsubscribe();
  std::printf("[driver] observer: %zu resp(s), %zu target(s), observed=%zu\n",
              observed_resps.size(), observed_call.publication().subscriber_count(), observed);
  if (observed_resps.size() != 2 || observed != 1 ||
      observed_call.publication().subscriber_count() != 3)
    throw std::logic_error("shuttle_demo_requester: the observer must not eat replies");

  // ── Nobody answers: the timeout returns an empty result, no hang ───────
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> lonely("reg.orphan.req", "reg.orphan.resp");
  auto orphan = lonely.send_serial(RegReq{0x42});
  auto nothing = orphan.wait_all(1_ms);
  std::printf("[driver] no responder: %zu resp(s), subscribers=%zu\n", nothing.size(),
              orphan.publication().subscriber_count());
  if (!nothing.empty())
    throw std::logic_error("shuttle_demo_requester: an orphan request cannot receive replies");

  // ── A responder whose handler throws is reported, not swallowed ────────
  auto broken = shuttle::serve<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>(
      "reg.broken.req", "reg.broken.resp", [](const RegReq&, const shuttle::Meta&) -> RegResp {
        throw std::runtime_error("device is not responding");
      });
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> broken_client("reg.broken.req", "reg.broken.resp");
  auto broken_call = broken_client.send_serial(RegReq{0x1});
  broken_call.publication().wait();
  auto broken_resps = broken_call.wait_all(1_ms);
  for (const auto& f : broken_call.publication().failures()) {
    std::string text = "<non-std exception>";
    try {
      if (f.error) std::rethrow_exception(f.error);
    } catch (const std::exception& e) {
      text = e.what();
    } catch (...) {
    }
    std::printf("[driver] responder %s failed: %s\n", f.subscriber.c_str(), text.c_str());
  }
  if (!broken_resps.empty() || broken_call.publication().failures().size() != 1)
    throw std::logic_error(
        "shuttle_demo_requester: a throwing responder must surface as a failure");
  (void)broken;

  // ── Remaining background flavors: send_now, send_ordered and send_unordered ───────
  // send_now maps onto publish_now: with a nonblocking responder the reply is
  // already queued when it returns (single recv() reads it); send_ordered gives
  // each responder its own chain and send_unordered its own unchained task, so a
  // request that fans out gets its replies interleaved.
  auto nb_resp = shuttle::serve<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>(
      "reg.nb.req", "reg.nb.resp", shuttle::nb([](const RegReq& req, const shuttle::Meta&) {
        RegResp r;
        r.status = 0;
        r.value = req.addr + 0x9000;
        return r;
      }));
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> nb_client("reg.nb.req", "reg.nb.resp");
  auto now_call = nb_client.send_now(RegReq{0x40});
  auto now_first = now_call.recv();  // nonblocking responder answered on this stack
  if (!now_first || now_first->value != 0x9040)
    throw std::logic_error("shuttle_demo_requester: send_now must queue the reply inline");
  std::printf("[driver] send_now: corr_id=%u reply value=0x%05x queued inline\n",
              now_call.corr_id(), now_first->value);

  // send_ordered: the same two register blocks, one unit per target.
  auto conc_call = driver.client().send_ordered(RegReq{0x0042});
  auto conc_resps = conc_call.wait_all(1_ms);
  if (conc_resps.size() != 2)
    throw std::logic_error("shuttle_demo_requester: send_ordered must reach both responders");
  std::printf("[driver] send_ordered: %zu reply/replies\n", conc_resps.size());

  // send_unordered: one independent task per responder, no chain.
  auto unord_call = driver.client().send_unordered(RegReq{0x0043});
  auto unord_resps = unord_call.wait_all(1_ms);
  if (unord_resps.size() != 2)
    throw std::logic_error("shuttle_demo_requester: send_unordered must reach both responders");
  std::printf("[driver] send_unordered: %zu reply/replies\n", unord_resps.size());

  // ── next_corr_id / inflight / stale_responses ──────────────────────────
  // next_corr_id() previews the id the next send will draw (the counter is
  // shared across every Requester, C++ and SV alike); inflight() counts calls
  // whose handle is still alive; stale_responses() counts replies whose call
  // was cancelled or dropped before they arrived.
  const auto id_before = nb_client.next_corr_id();
  auto probe = nb_client.send_serial(RegReq{0x1});
  if (probe.corr_id() != id_before || nb_client.inflight() == 0)
    throw std::logic_error("shuttle_demo_requester: corr_id / inflight accounting is wrong");
  probe.cancel();  // drop the handle: the reply (if it arrives later) becomes stale
  auto stale_probe = nb_client.send_serial(RegReq{0x2});
  stale_probe.wait_all(1_ms);
  if (nb_client.stale_responses() == 0)
    throw std::logic_error("shuttle_demo_requester: a reply to a cancelled call must be stale");
  std::printf("[driver] next_corr_id=%u, then inflight=%zu; cancelled call frees its slot\n",
              id_before, nb_client.inflight());

  // ── Call::revoke() and Call::cancel() ─────────────────────────────────
  // A responder that never answers (it blocks forever): revoke() stops the
  // frame and the call in one verb — the target settles revoked, no reply.
  auto stuck = shuttle::serve<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>("reg.stuck.req", "reg.stuck.resp",
                                               [](const RegReq&, const shuttle::Meta&) -> RegResp {
                                                 weave::sleep(10_ms);  // way past the revoke below
                                                 return RegResp{};
                                               });
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> stuck_client("reg.stuck.req", "reg.stuck.resp");
  auto stuck_call = stuck_client.send_serial(RegReq{0x5});
  weave::sleep(1_ms);  // let the responder enter its sleep
  if (!stuck_call.revoke())
    throw std::logic_error("shuttle_demo_requester: revoke() must accept an in-flight call");
  if (!stuck_call.cancelled())
    throw std::logic_error("shuttle_demo_requester: revoke() must also cancel the call");
  stuck_call.publication().wait();  // the cancelled delivery unit settles before revoke() returns
  auto stuck_replies = stuck_call.wait_all(1_ms);
  if (!stuck_replies.empty())
    throw std::logic_error("shuttle_demo_requester: a revoked request must not answer");
  if (stuck_call.publication().revoked() != 1)
    throw std::logic_error("shuttle_demo_requester: the stuck target must settle revoked");
  std::printf("[driver] Call::revoke() cancelled the call and revoked the frame\n");

  // ── serve() cleanup overload: a responder that must release resources ──
  // The cleanup hook runs synchronously in the revoking process, before the
  // handler is cancelled at its next blocking point — the request/response twin
  // of the three-argument subscribe overload.
  int handler_entered = 0, cleaned = 0;
  auto clean_svc = shuttle::serve<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>>(
      "reg.clean.req", "reg.clean.resp",
      [&](const RegReq&, const shuttle::Meta&) -> RegResp {
        ++handler_entered;
        weave::sleep(10_ms);
        return RegResp{};
      },
      [&](const RegReq&, const shuttle::Meta&) { ++cleaned; });
  shuttle::Requester<RegReq, RegResp, shuttle::Codec<RegReq>, shuttle::Codec<RegResp>> clean_client("reg.clean.req", "reg.clean.resp");
  auto clean_call = clean_client.send_serial(RegReq{0x6});
  while (handler_entered == 0) weave::sleep(1_us);
  if (!clean_call.revoke())
    throw std::logic_error("shuttle_demo_requester: the cleanup responder must be revocable");
  if (cleaned != 1)
    throw std::logic_error("shuttle_demo_requester: serve with cleanup must run the hook");
  std::printf("[driver] serve with cleanup: hook ran once, handler was cancelled\n");
  (void)stuck;
  (void)clean_svc;
}

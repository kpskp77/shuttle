// Request/response sugar self-checks: Requester/RequestHandle on the caller side, serve()
// on the responder side — correlation carried in the frame header, demultiplexing,
// resp counting, timeouts, closed handles and stale resps.
//
// The payload types deliberately hold no handshake field: the corr_id lives in
// shuttle::Meta, so a third-party type can be used as-is.
//
// Independent namespace (rq.*), shared broker singleton.

// Suite entry: void shuttle_tests_requester() is called by tests/shuttle_tests.cpp, which owns the
// only WEAVE_TEST and the suite order; the [PASS] label is the function name.
#include <cstdint>
#include <memory>
#include <optional>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

#include "shuttle_tests_runner.hpp"

using namespace weave::literals;
using shuttle_test::expect;
using shuttle_test::expect_eq;
using shuttle_test::report;
using shuttle_test::run_case;

// ── Test message types (SHUTTLE_REFLECT can only be used at global scope) ──
struct RqReq {
  std::uint32_t op = 0;
};
SHUTTLE_REFLECT(RqReq, op)

struct RqResp {
  std::uint32_t data = 0;
};
SHUTTLE_REFLECT(RqResp, data)

void shuttle_tests_requester() {
  // case1: one responder round trip. The requester allocates the corr_id, serve() copies it into
  // the response frame, and wait_for(1, ...) takes the single expected resp
  run_case(__func__, "case1", [] {
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.basic.req", "rq.basic.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op * 2}; });

    shuttle::Requester<RqReq, RqResp> client("rq.basic.req", "rq.basic.resp");
    auto call = client.send_serial(RqReq{21});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 1,
              "the request targets the single responder");
    expect(call.corr_id() != 0, "the requester allocated a corr_id before publishing");

    auto resps = call.wait_for(1, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 1, "one resp");
    expect_eq(static_cast<long long>(resps.at(0).data), 42, "the responder's answer");
    expect(call.publication().done(), "the request frame completed");
    expect_eq(static_cast<long long>(call.queued()), 0, "the resp was taken out of the slot");

    // A dropped handle frees its slot: the table only holds weak references.
    const std::size_t baseline = client.inflight();
    {
      auto abandoned = client.send_serial(RqReq{1});
      expect_eq(static_cast<long long>(client.inflight()), static_cast<long long>(baseline) + 1,
                "the live handle owns a slot");
      (void)abandoned;
    }
    expect_eq(static_cast<long long>(client.inflight()), static_cast<long long>(baseline),
              "dropping the handle releases the slot");
  });

  // case2: several requests on one Requester — distinct corr_ids, resps demultiplexed to their own
  // RequestHandle handles even though both travel on the same resp topic
  run_case(__func__, "case2", [] {
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.demux.req", "rq.demux.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 100}; });

    shuttle::Requester<RqReq, RqResp> client("rq.demux.req", "rq.demux.resp");
    auto a = client.send_serial(RqReq{1});
    auto b = client.send_serial(RqReq{2});
    expect(a.corr_id() != b.corr_id(), "each request gets its own corr_id");

    // Take them out of order on purpose: each handle only ever sees its own resp.
    auto rb = b.wait_for(1, 1_ms);
    auto ra = a.wait_for(1, 1_ms);
    expect_eq(static_cast<long long>(rb.size()), 1, "second request got exactly one resp");
    expect_eq(static_cast<long long>(ra.size()), 1, "first request got exactly one resp");
    expect_eq(static_cast<long long>(rb.at(0).data), 102, "b's resp belongs to b");
    expect_eq(static_cast<long long>(ra.at(0).data), 101, "a's resp belongs to a");
    expect_eq(static_cast<long long>(client.stale_responses()), 0,
              "no resp was orphaned by the demultiplexing");
  });

  // case3: two responders — wait_for(2) collects both, in completion order (concurrent resps)
  run_case(__func__, "case3", [] {
    auto first = shuttle::serve<RqReq, RqResp>(
        "rq.multi.req", "rq.multi.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op * 10}; });
    auto second = shuttle::serve<RqReq, RqResp>(
        "rq.multi.req", "rq.multi.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op * 10 + 1}; });

    shuttle::Requester<RqReq, RqResp> client("rq.multi.req", "rq.multi.resp");
    auto call = client.send_serial(RqReq{3});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 2,
              "two responders are targets");
    auto resps = call.wait_for(2, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 2, "both responders answered");
    std::uint32_t sum = 0;
    for (const auto& r : resps) sum += r.data;
    expect_eq(static_cast<long long>(sum), 61, "both answers arrived (30 + 31)");
  });

  // case4: no responder — recv/wait_for time out without hanging, and the handle stays usable
  run_case(__func__, "case4", [] {
    shuttle::Requester<RqReq, RqResp> client("rq.none.req", "rq.none.resp");
    auto call = client.send_serial(RqReq{5});
    expect(!call.recv(200_us).has_value(), "recv times out when nobody answers");
    expect(call.wait_for(1, 100_us).empty(), "wait_for times out with no replies");
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 0,
              "zero targets: the request frame completes immediately");
  });

  // case5: close() frees the slot; a resp arriving afterwards is counted as stale and never
  // reaches the handle
  run_case(__func__, "case5", [] {
    weave::Event gate;
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.close.req", "rq.close.resp", [&gate](const RqReq& req, const shuttle::Meta&) {
          gate.wait();  // answer only once the test opens the gate
          return RqResp{req.op};
        });

    shuttle::Requester<RqReq, RqResp> client("rq.close.req", "rq.close.resp");
    auto call = client.send_serial(RqReq{9});
    expect_eq(static_cast<long long>(client.inflight()), 1, "one request in flight");
    call.close();
    expect(call.closed(), "close() marks the handle");
    expect_eq(static_cast<long long>(client.inflight()), 0, "the slot is released");
    expect(!call.recv(100_us).has_value(), "a closed handle never receives");

    gate.set();  // the responder answers now: the resp has no live handle
    auto pub = call.publication();
    pub.wait();
    for (int i = 0; i < 50 && client.stale_responses() == 0; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(client.stale_responses()), 1,
              "the reply for the closed handle is counted as stale");
    (void)server;
  });

  // case6: a responder whose handler throws is recorded as a delivery failure on the request frame
  run_case(__func__, "case6", [] {
    auto bad = shuttle::serve<RqReq, RqResp>("rq.throw.req", "rq.throw.resp",
                                             [](const RqReq&, const shuttle::Meta&) -> RqResp {
                                               throw std::runtime_error("responder failed");
                                             });

    shuttle::Requester<RqReq, RqResp> client("rq.throw.req", "rq.throw.resp");
    auto call = client.send_serial(RqReq{1});
    call.publication().wait();
    expect_eq(static_cast<long long>(call.publication().failures().size()), 1,
              "the throwing responder is recorded as a failure");
    expect(call.wait_for(1, 200_us).empty(), "no reply from the failing responder");
    (void)bad;
  });

  // case7: a nonblocking responder works with the synchronous flavor (send_now): the resp is
  // queued by the time send_now returns, because the nonblocking entry runs on the publisher's
  // stack
  run_case(__func__, "case7", [] {
    auto fast = shuttle::serve<RqReq, RqResp>(
        "rq.now.req", "rq.now.resp",
        shuttle::nb([](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 1}; }));

    shuttle::Requester<RqReq, RqResp> client("rq.now.req", "rq.now.resp");
    auto call = client.send_now(RqReq{41}, shuttle::NowPolicy::skip);
    auto resp = call.recv(1_ms);
    expect(resp.has_value(), "the nonblocking responder answered");
    expect(resp.has_value() && resp->data == 42, "answer content");
  });

  // case8: the corr_id never touches the payload — the responder reads meta.corr_id, so a
  // third-party payload type (no handshake field, not ours to change) works unmodified
  run_case(__func__, "case8", [] {
    std::uint32_t seen = 0;
    std::string seen_topic;
    auto server = shuttle::serve<RqReq, RqResp>("rq.header.req", "rq.header.resp",
                                                [&](const RqReq& req, const shuttle::Meta& meta) {
                                                  seen = meta.corr_id;
                                                  seen_topic = meta.topic_name;
                                                  return RqResp{req.op * 3};
                                                });

    shuttle::Requester<RqReq, RqResp> client("rq.header.req", "rq.header.resp");
    auto call = client.send_serial(RqReq{7});
    auto resps = call.wait_for(1, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 1, "resp received");
    expect_eq(static_cast<long long>(resps.at(0).data), 21, "answer content");
    expect_eq(static_cast<long long>(seen), static_cast<long long>(call.corr_id()),
              "the responder saw the caller's corr_id in the frame header");
    expect(seen_topic == "rq.header.req", "the rest of the header is untouched");
    (void)server;
  });

  // case9: the corr_id counter is process-wide, so two independent Requesters sharing one resp
  // topic can never collide, and the value is exposed for diagnostics
  run_case(__func__, "case9", [] {
    shuttle::Requester<RqReq, RqResp> one("rq.ctr1.req", "rq.ctr.resp");
    shuttle::Requester<RqReq, RqResp> two("rq.ctr2.req", "rq.ctr.resp");
    const std::uint32_t first = one.next_corr_id();
    auto a = one.send_serial(RqReq{1});
    expect_eq(static_cast<long long>(a.corr_id()), static_cast<long long>(first),
              "next_corr_id() predicts the next allocation");
    auto b = two.send_serial(RqReq{2});
    expect_eq(static_cast<long long>(b.corr_id()), static_cast<long long>(first) + 1,
              "a second Requester draws from the same counter");
  });

  // case10: request and resp topics must differ (same-topic resps would sit behind the callback
  // that publishes them)
  run_case(__func__, "case10", [] {
    bool threw = false;
    try {
      shuttle::Requester<RqReq, RqResp> bad("rq.same", "rq.same");
      (void)bad;
    } catch (const std::invalid_argument& e) {
      threw = std::string(e.what()).find("must differ") != std::string::npos;
    }
    expect(threw, "a Requester with identical request/response topics throws");

    shuttle::Requester<RqReq, RqResp> client("rq.diag.req", "rq.diag.resp");
    auto call = client.send_serial(RqReq{1});
    expect(call.corr_id() != 0, "every request carries a corr_id");
    expect(client.req_topic() == "rq.diag.req" && client.resp_topic() == "rq.diag.resp",
           "topic accessors");
  });

  // case11: a nonblocking responder answers on the requester's stack — send_now() returns with the
  // resp already in the RequestHandle (no task switch, no simulation time spent)
  run_case(__func__, "case11", [] {
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.sync.req", "rq.sync.resp",
        shuttle::nb([](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 1}; }));
    (void)server;

    shuttle::Requester<RqReq, RqResp> client("rq.sync.req", "rq.sync.resp");
    const std::int64_t before = weave::now().time_since_epoch().count();
    auto call = client.send_now(RqReq{41});
    expect_eq(static_cast<long long>(call.queued()), 1,
              "the resp is already in the RequestHandle when send_now returns");
    expect_eq(static_cast<long long>(weave::now().time_since_epoch().count()),
              static_cast<long long>(before),
              "no simulation time was spent: the round trip ran on the caller's stack");
    expect(call.publication().done(), "the request frame is complete on return");
    auto resp = call.recv();
    expect(resp.has_value() && resp->data == 42, "recv() takes it without waiting");
    expect_eq(static_cast<long long>(call.queued()), 0, "the resp was taken out of the slot");
  });

  // case12: a response topic is an ordinary topic with one delivery rule — a blocking entry on it
  // registers fine (wildcard included) but is never a reply target: the skip is counted in its
  // dropped(), while nonblocking watchers receive every reply and tell it apart by corr_id
  run_case(__func__, "case12", [] {
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.mark.req", "rq.mark.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op}; });
    (void)server;

    // Blocking observers register without complaint — the response topic is not special at
    // registration — but replies never reach them.
    std::size_t blocking_seen = 0;
    auto blocking = shuttle::subscribe<RqResp>(
        "rq.mark.resp", [&blocking_seen](const RqResp&, const shuttle::Meta&) { ++blocking_seen; });
    auto wildcard = shuttle::subscribe<RqResp>(
        "rq.>", [&blocking_seen](const RqResp&, const shuttle::Meta&) { ++blocking_seen; });

    // The nonblocking form is the supported way to watch responses; corr_id marks a reply.
    std::size_t seen = 0;
    bool reply_corr = false;
    auto watcher = shuttle::subscribe<RqResp>(
        "rq.mark.resp", shuttle::nb([&seen, &reply_corr](const RqResp&, const shuttle::Meta& meta) {
          ++seen;
          reply_corr = meta.corr_id != 0;
        }));

    shuttle::Requester<RqReq, RqResp> client("rq.mark.req", "rq.mark.resp");
    auto call = client.send_serial(RqReq{7});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 1,
              "the request still targets only the responder");
    auto resps = call.wait_for(1, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 1, "the resp still arrives");
    expect_eq(static_cast<long long>(seen), 1, "the nonblocking watcher saw the reply");
    expect(reply_corr, "the reply carries a corr_id, a hand-published frame would carry 0");
    expect_eq(static_cast<long long>(blocking_seen), 0,
              "the blocking observer never saw the reply");
    expect_eq(static_cast<long long>(blocking.dropped()), 1,
              "the skipped reply is counted for the observer");
    expect_eq(static_cast<long long>(wildcard.dropped()), 1,
              "and for the wildcard observer covering the topic");
  });

  // case13: serve() cleanup overload — the hook belongs to the responder's registration, runs in
  // the revoking process with the unpacked request, and the parked handler is cancelled instead of
  // answering (the request target settles revoked, not delivered, and no failure is recorded)
  run_case(__func__, "case13", [] {
    weave::Event entered;
    weave::Event gate;
    std::size_t hook_count = 0;
    std::uint32_t hook_op = 0;
    std::uint64_t hook_seq = 0;

    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.clean.req", "rq.clean.resp",
        [&entered, &gate](const RqReq& req, const shuttle::Meta&) {
          entered.set();
          gate.wait();  // never opened: the revocation must cancel this wait
          return RqResp{req.op * 2};
        },
        [&hook_count, &hook_op, &hook_seq](const RqReq& req, const shuttle::Meta& meta) {
          ++hook_count;
          hook_op = req.op;
          hook_seq = meta.topic_seq;
        });

    shuttle::Requester<RqReq, RqResp> client("rq.clean.req", "rq.clean.resp");
    auto call = client.send_serial(RqReq{5});
    entered.wait();  // the handler is now parked at gate.wait()'s blocking point
    auto pub = call.publication();
    expect(!pub.done(), "the request frame is still running");
    expect(pub.revoke(), "revocation accepted while the responder is parked");
    expect_eq(static_cast<long long>(hook_count), 1, "the hook ran for the active target");
    expect_eq(static_cast<long long>(hook_op), 5, "the hook saw the unpacked request");
    expect(hook_seq != 0, "the hook saw the frame metadata");
    pub.wait();
    expect_eq(static_cast<long long>(pub.revoked()), 1, "the target settled revoked");
    expect(pub.failures().empty(), "a cancelled handler is not a failure");
    expect(call.wait_for(1, 200_us).empty(), "the cancelled responder published no reply");
    expect(!pub.revoke(), "a second revoke is refused");
    (void)server;
  });

  // case14: RequestHandle::revoke() — one verb for "this request is no longer wanted": the frame is
  // revoked (so a parked responder is released and its answer withheld) and the handle stops
  // accepting replies, which is what composing publication().revoke() with close() used to take
  run_case(__func__, "case14", [] {
    weave::Event entered;
    weave::Event gate;
    std::size_t hook_count = 0;

    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.close.req", "rq.close.resp",
        [&entered, &gate](const RqReq& req, const shuttle::Meta&) {
          entered.set();
          gate.wait();  // never opened: the revocation must cancel this wait
          return RqResp{req.op};
        },
        [&hook_count](const RqReq&, const shuttle::Meta&) { ++hook_count; });

    shuttle::Requester<RqReq, RqResp> client("rq.close.req", "rq.close.resp");
    auto call = client.send_serial(RqReq{7});
    entered.wait();
    expect(!call.closed(), "an in-flight handle is not closed yet");
    expect(call.revoke(), "revoke() revokes the frame");
    expect(call.closed(), "and closes the handle in the same step");
    expect_eq(static_cast<long long>(hook_count), 1, "the responder's hook ran");
    auto pub = call.publication();
    pub.wait();
    expect_eq(static_cast<long long>(pub.revoked()), 1, "the request target settled revoked");
    expect(pub.failures().empty(), "a released responder is not a failure");
    expect(call.wait_for(1, 200_us).empty(), "the released responder published no reply");
    expect(!call.revoke(), "a second revoke() is refused");

    // A finished frame cannot be revoked any more; the handle half still applies, and a reply that
    // is already queued is dropped rather than handed to a caller who gave up
    auto nb_server = shuttle::serve<RqReq, RqResp>(
        "rq.close.nb.req", "rq.close.nb.resp",
        shuttle::nb([](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 1}; }));
    shuttle::Requester<RqReq, RqResp> nb_client("rq.close.nb.req", "rq.close.nb.resp");
    auto done = nb_client.send_now(RqReq{1});
    expect_eq(static_cast<long long>(done.queued()), 1, "a nonblocking responder answers inline");
    expect(!done.revoke(), "revoke() on a finished frame is refused");
    expect(done.closed(), "the handle is closed anyway");
    expect(done.wait_for(1, 200_us).empty(), "the dropped reply is not handed out");
    (void)server;
    (void)nb_server;
  });

  // case15: send_ordered — one delivery process per responder, so both enter before either is
  // released (serial would run the first responder to completion before the second starts)
  run_case(__func__, "case15", [] {
    weave::Event gate;
    weave::Event both_entered;
    int entered = 0;
    auto responder = [&](std::uint32_t off) {
      return shuttle::serve<RqReq, RqResp>(
          "rq.conc.req", "rq.conc.resp",
          [&gate, &both_entered, &entered, off](const RqReq& req, const shuttle::Meta&) {
            if (++entered == 2) both_entered.set();
            gate.wait();
            return RqResp{req.op + off};
          });
    };
    auto first = responder(100);
    auto second = responder(200);

    shuttle::Requester<RqReq, RqResp> client("rq.conc.req", "rq.conc.resp");
    auto call = client.send_ordered(RqReq{3});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 2,
              "two responders are targets");
    both_entered.wait();
    expect_eq(static_cast<long long>(entered), 2,
              "both responders entered before either was released");
    gate.set();
    auto resps = call.wait_for(2, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 2, "both responders answered");
    std::uint32_t sum = 0;
    for (const auto& r : resps) sum += r.data;
    expect_eq(static_cast<long long>(sum), 306, "both answers arrived (103 + 203)");
    (void)first;
    (void)second;
  });

  // case16: send_unordered — one independent task per responder, no chain
  run_case(__func__, "case16", [] {
    weave::Event gate;
    weave::Event both_entered;
    int entered = 0;
    auto responder = [&](std::uint32_t off) {
      return shuttle::serve<RqReq, RqResp>(
          "rq.unord.req", "rq.unord.resp",
          [&gate, &both_entered, &entered, off](const RqReq& req, const shuttle::Meta&) {
            if (++entered == 2) both_entered.set();
            gate.wait();
            return RqResp{req.op + off};
          });
    };
    auto first = responder(100);
    auto second = responder(200);
    shuttle::Requester<RqReq, RqResp> client("rq.unord.req", "rq.unord.resp");
    auto call = client.send_unordered(RqReq{3});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 2,
              "two responders are targets");
    both_entered.wait();
    expect_eq(static_cast<long long>(entered), 2, "both responders entered before release");
    gate.set();
    auto resps = call.wait_for(2, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 2, "both responders answered");
    std::uint32_t sum = 0;
    for (const auto& r : resps) sum += r.data;
    expect_eq(static_cast<long long>(sum), 306, "both answers arrived (103 + 203)");
    (void)first;
    (void)second;
  });

  // case17: requester and responder can use native request and response types through their default
  // Codec<T> codec types
  run_case(__func__, "case17", [] {
    auto server = shuttle::serve<std::int32_t, std::int32_t>(
        "rq.native.req", "rq.native.resp",
        [](const std::int32_t& req, const shuttle::Meta&) { return req * 2; });
    shuttle::Requester<std::int32_t, std::int32_t> client("rq.native.req", "rq.native.resp");
    auto call = client.send_serial(21);
    auto resps = call.wait_for(1, 1_ms);
    expect_eq(static_cast<long long>(resps.size()), 1, "native int responder answered");
    expect(!resps.empty() && resps.at(0) == 42, "native int response value");
  });

  // case18: try_recv() takes the oldest queued reply without blocking; empty, invalid and closed
  // calls have none
  run_case(__func__, "case18", [] {
    shuttle::RequestHandle<RqResp> invalid;
    expect(!invalid.try_recv().has_value(), "an invalid handle has no queued reply");

    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.try.req", "rq.try.resp",
        shuttle::nb([](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 1}; }));
    shuttle::Requester<RqReq, RqResp> client("rq.try.req", "rq.try.resp");
    auto call = client.send_now(RqReq{21});
    expect_eq(static_cast<long long>(call.queued()), 1, "the inline reply is queued");
    auto reply = call.try_recv();
    expect(reply.has_value() && reply->data == 22, "try_recv takes the queued reply");
    expect(!call.try_recv().has_value(), "the queue is empty after try_recv");

    auto closed = client.send_now(RqReq{3});
    closed.close();
    expect(!closed.try_recv().has_value(), "close discards the queued reply");
    (void)server;
  });

  // case19: untimed wait_for(n) waits until n replies arrive, and close wakes it with the replies
  // already collected
  run_case(__func__, "case19", [] {
    auto first = shuttle::serve<RqReq, RqResp>(
        "rq.wf.req", "rq.wf.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 100}; });
    auto second = shuttle::serve<RqReq, RqResp>(
        "rq.wf.req", "rq.wf.resp",
        [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 200}; });
    shuttle::Requester<RqReq, RqResp> client("rq.wf.req", "rq.wf.resp");
    auto call = client.send_ordered(RqReq{3});
    auto resps = call.wait_for(2);
    expect_eq(static_cast<long long>(resps.size()), 2, "untimed wait_for collects both replies");
    std::uint32_t sum = 0;
    for (const auto& r : resps) sum += r.data;
    expect_eq(static_cast<long long>(sum), 306, "both answers arrived (103 + 203)");

    weave::Event gate;
    auto held = shuttle::serve<RqReq, RqResp>("rq.wf.close.req", "rq.wf.close.resp",
                                              [&gate](const RqReq& req, const shuttle::Meta&) {
                                                gate.wait();
                                                return RqResp{req.op};
                                              });
    shuttle::Requester<RqReq, RqResp> closing("rq.wf.close.req", "rq.wf.close.resp");
    auto pending = closing.send_serial(RqReq{5});
    int finished = 0;
    std::vector<RqResp> partial;
    auto waiter = weave::create_task("rq-untimed-wait", [&] {
      partial = pending.wait_for(2);
      finished = 1;
    });
    weave::sleep(10_us);
    expect_eq(finished, 0, "untimed wait_for stays blocked until the replies or close arrive");
    pending.close();
    waiter.await();
    expect_eq(finished, 1, "close woke the blocked wait_for");
    expect(partial.empty(), "close returns only the replies already collected");
    gate.set();
    pending.publication().wait();
    (void)first;
    (void)second;
    (void)held;
  });

  // case20: a default RequestHandle exposes the empty state without touching the requester
  run_case(__func__, "case20", [] {
    shuttle::RequestHandle<RqResp> empty;
    expect(!empty.valid(), "a default request handle is invalid");
    expect_eq(static_cast<long long>(empty.corr_id()), 0,
              "an invalid handle has no correlation id");
    expect(!empty.publication().valid(), "an invalid handle has no publication");
    expect_eq(static_cast<long long>(empty.queued()), 0, "an invalid handle has nothing queued");
    expect(empty.closed(), "a default handle is reported closed");
    expect(!empty.try_recv().has_value(), "try_recv on an invalid handle is empty");
    expect(!empty.recv().has_value(), "recv on an invalid handle is empty");
    expect(!empty.recv(1_ms).has_value(), "timed recv on an invalid handle is empty");
    expect(empty.wait_for(1).empty(), "untimed wait_for on an invalid handle is empty");
    expect(empty.wait_for(2, 1_ms).empty(), "timed wait_for on an invalid handle is empty");
    expect(!empty.revoke(), "revoke on an invalid handle is refused");
    empty.close();
    expect(empty.closed(), "close on an invalid handle is a no-op");
  });

  // case21: untimed recv takes a queued reply without blocking, and close wakes a parked recv
  run_case(__func__, "case21", [] {
    auto server = shuttle::serve<RqReq, RqResp>(
        "rq.recv.req", "rq.recv.resp",
        shuttle::nb([](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op + 5}; }));
    shuttle::Requester<RqReq, RqResp> client("rq.recv.req", "rq.recv.resp");
    auto call = client.send_now(RqReq{37});
    auto got = call.recv();
    expect(got.has_value() && got->data == 42, "untimed recv takes an already queued reply");

    shuttle::Requester<RqReq, RqResp> idle("rq.recv.idle.req", "rq.recv.idle.resp");
    auto pending = idle.send_serial(RqReq{1});
    bool woke = false;
    std::optional<RqResp> received;
    auto waiter = weave::create_task("rq-untimed-recv", [&] {
      received = pending.recv();
      woke = true;
    });
    weave::sleep(10_us);
    expect(!woke, "untimed recv blocks while the handle is open and empty");
    pending.close();
    waiter.await();
    expect(woke && !received.has_value(), "close wakes an untimed recv with nullopt");
    expect(pending.publication().done(), "the unanswered frame still completes");
    (void)server;
  });

  // case22: close() then revoke() still revokes the in-flight request frame in C++
  run_case(__func__, "case22", [] {
    weave::Event entered;
    weave::Event gate;
    auto server =
        shuttle::serve<RqReq, RqResp>("rq.closerev.req", "rq.closerev.resp",
                                      [&entered, &gate](const RqReq& req, const shuttle::Meta&) {
                                        entered.set();
                                        gate.wait();
                                        return RqResp{req.op};
                                      });

    shuttle::Requester<RqReq, RqResp> client("rq.closerev.req", "rq.closerev.resp");
    auto call = client.send_serial(RqReq{4});
    entered.wait();
    call.close();
    expect(call.closed(), "close marks the handle before the frame is terminal");
    expect(call.revoke(), "revoke after close still revokes the in-flight frame");
    auto pub = call.publication();
    pub.wait();
    expect_eq(static_cast<long long>(pub.revoked()), 1, "the request target settled revoked");
    expect(pub.failures().empty(), "a revoked handler is not a failure");
    expect(call.wait_for(1, 100_us).empty(), "the closed handle hands out no reply");
    (void)server;
  });

  // case23: constructor and serve validation reject empty, same, malformed and conflicting topics
  run_case(__func__, "case23", [] {
    auto expect_invalid = [](const char* what, auto&& fn) {
      bool threw = false;
      try {
        fn();
      } catch (const std::invalid_argument&) {
        threw = true;
      }
      expect(threw, what);
    };
    auto expect_pattern = [](const char* what, auto&& fn) {
      bool threw = false;
      try {
        fn();
      } catch (const shuttle::TopicPatternError&) {
        threw = true;
      }
      expect(threw, what);
    };
    auto expect_type = [](const char* what, auto&& fn) {
      bool threw = false;
      try {
        fn();
      } catch (const shuttle::TypeMismatchError&) {
        threw = true;
      }
      expect(threw, what);
    };

    expect_invalid("same request and response topics throw",
                   [] { shuttle::Requester<RqReq, RqResp> bad("rq.val.same", "rq.val.same"); });
    expect_invalid("empty request topic throws",
                   [] { shuttle::Requester<RqReq, RqResp> bad("", "rq.val.resp"); });
    expect_invalid("empty response topic throws",
                   [] { shuttle::Requester<RqReq, RqResp> bad("rq.val.req", ""); });
    expect_pattern("malformed request pattern throws TopicPatternError",
                   [] { shuttle::Requester<RqReq, RqResp> bad("rq.val..req", "rq.val.resp"); });
    expect_pattern("malformed response pattern throws TopicPatternError",
                   [] { shuttle::Requester<RqReq, RqResp> bad("rq.val.req2", "rq.val..resp"); });
    shuttle::Publisher<RqReq> occupied("rq.val.conflict.resp");
    expect_type("a conflicting response topic type throws TypeMismatchError", [] {
      shuttle::Requester<RqReq, RqResp> bad("rq.val.conflict.req", "rq.val.conflict.resp");
    });
    expect_pattern("serve rejects a malformed request pattern", [] {
      auto bad = shuttle::serve<RqReq, RqResp>(
          "rq.val..serve", "rq.val.serve.resp",
          [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op}; });
      (void)bad;
    });
    expect_pattern("serve rejects a malformed response pattern", [] {
      auto bad = shuttle::serve<RqReq, RqResp>(
          "rq.val.serve2", "rq.val..serve.resp",
          [](const RqReq& req, const shuttle::Meta&) { return RqResp{req.op}; });
      (void)bad;
    });
  });

  report(__func__);
}

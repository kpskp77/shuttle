// Behavior self-checks of the four publish flavors:
//   `publish_now()`       — synchronous callbacks to nonblocking entries on the publisher's
//   stack; never suspends `publish_serial()`      — one background weave task per topic, in-order
//   callbacks, per-topic FIFO `publish_ordered()`  — one background weave task per subscriber,
//   parallel across subscribers, FIFO per (topic, subscriber)
//   `publish_unordered()` — one independent background task per target, no chain, no order
// plus their waiting semantics (wait / wait(timeout) / done / result / failures).

// Suite entry: void shuttle_tests_publish() is called by tests/shuttle_tests.cpp, which owns the
// only WEAVE_TEST and the suite order; the [PASS] label is the function name.

#include <cstdint>
#include <memory>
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

// ── Message types (private to shuttle_tests_publish): SHUTTLE_REFLECT must be used at global
// scope; the type name is the cross-language type_tag, so each test file uses distinct names to
// avoid ODR conflicts.
struct PubMsg {
  std::uint32_t v = 0;
};
SHUTTLE_REFLECT(PubMsg, v)

// Another type, used to verify "type not in the target set" (a different type_tag is not a target
// of this frame)
struct PubMsgOther {
  std::uint32_t v = 0;
};
SHUTTLE_REFLECT(PubMsgOther, v)

void shuttle_tests_publish() {
  // case1: `publish_now` is synchronous — the nb callback has already run before publish_now
  // returns (the publisher never suspends)
  run_case(__func__, "case1", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.sync");
    std::vector<std::uint32_t> order;
    auto s1 = shuttle::subscribe<PubMsg>(
        "pub.now.sync",
        shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) { order.push_back(m.v + 100); }));
    auto s2 = shuttle::subscribe<PubMsg>(
        "pub.now.sync",
        shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) { order.push_back(m.v + 200); }));

    pub.publish_now(PubMsg{1});
    expect_eq(static_cast<long long>(order.size()), 2,
              "all callbacks finished by the time publish_now returns");
    expect(order[0] == 101 && order[1] == 201, "synchronous callbacks in subscription order");
  });

  // case2: default policy = defer — blocking-entry subscribers move to the background serial chain;
  // the publisher is not suspended
  run_case(__func__, "case2", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.blk");
    std::size_t blocking_frames = 0;
    auto s = shuttle::subscribe<PubMsg>(
        "pub.now.blk", [&](const PubMsg&, const shuttle::Meta&) { ++blocking_frames; });

    auto h = pub.publish_now(PubMsg{1});  // does not throw
    expect(h.valid(), "the default policy returns a handle");
    expect_eq(static_cast<long long>(h.deferred()), 1,
              "only the blocking-entry subscriber is deferred");
    expect_eq(static_cast<long long>(blocking_frames), 0, "defer does not block the publisher");
    h.wait();
    expect_eq(static_cast<long long>(blocking_frames), 1,
              "the frame arrives after control is yielded");
    expect(h.done(), "the handle completes once the deferred part finishes");
  });

  // case3: skip policy — subscribers with only a blocking entry are skipped, no exception, and the
  // skip is countable
  run_case(__func__, "case3", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.skip");
    std::size_t blocking_frames = 0;
    auto s = shuttle::subscribe<PubMsg>(
        "pub.now.skip", [&](const PubMsg&, const shuttle::Meta&) { ++blocking_frames; });
    std::size_t nb_frames = 0;
    auto n = shuttle::subscribe<PubMsg>(
        "pub.now.skip", shuttle::nb([&](const PubMsg&, const shuttle::Meta&) { ++nb_frames; }));

    auto h = pub.publish_now(PubMsg{1}, shuttle::NowPolicy::skip);
    expect_eq(static_cast<long long>(blocking_frames), 0,
              "skip skips subscribers with only a blocking entry");
    expect_eq(static_cast<long long>(nb_frames), 1,
              "the nonblocking-entry subscriber is still delivered");
    expect_eq(static_cast<long long>(h.skipped()), 1, "skip counts into skipped");
    // A target removed by policy is not a frame-level target (not in subscriber_count), but must be
    // countable at subscriber level: skipped is one of the three dropped components. The
    // difference between the two views is written at the top of publication.hpp.
    expect_eq(static_cast<long long>(s.dropped()), 1,
              "a skipped target counts into that subscriber dropped (skipped component)");
    expect_eq(static_cast<long long>(n.dropped()), 0, "a delivered subscriber has no dropped");
  });

  // case4: reject / defer — reject errors and delivers partially to no one; defer does not block
  // the publisher
  run_case(__func__, "case4", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.defer");
    std::size_t frames = 0;
    auto s = shuttle::subscribe<PubMsg>("pub.now.defer",
                                        [&](const PubMsg&, const shuttle::Meta&) { ++frames; });

    bool threw = false;
    try {
      pub.publish_now(PubMsg{0}, shuttle::NowPolicy::reject);
    } catch (const shuttle::CapabilityError&) {
      threw = true;
    }
    expect(threw, "the reject policy must error instead of silently dropping the frame");
    expect_eq(static_cast<long long>(frames), 0, "no partial delivery on error");

    pub.publish_now(PubMsg{1}, shuttle::NowPolicy::defer);
    expect_eq(static_cast<long long>(frames), 0, "defer does not block the publisher");
    for (int i = 0; i < 50 && frames == 0; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(frames), 1,
              "the subscriber receives the frame after control is yielded");
  });

  // case5: `publish_serial` per-topic FIFO — three consecutive frames arrive in publish order
  run_case(__func__, "case5", [] {
    shuttle::Publisher<PubMsg> pub("pub.seq.fifo");
    std::vector<std::uint32_t> seen;
    std::vector<std::uint64_t> seqs;
    auto s =
        shuttle::subscribe<PubMsg>("pub.seq.fifo", [&](const PubMsg& m, const shuttle::Meta& meta) {
          seen.push_back(m.v);
          seqs.push_back(meta.topic_seq);
          weave::sleep(50_us);  // deliberately slow: does not change the ordering guarantee
        });

    pub.publish_serial(PubMsg{1});
    pub.publish_serial(PubMsg{2});
    pub.publish_serial(PubMsg{3});
    auto last = pub.publish_serial(PubMsg{4});
    last.wait();

    expect_eq(static_cast<long long>(seen.size()), 4, "all four frames arrived");
    for (std::uint32_t i = 0; i < 4; ++i) {
      expect_eq(static_cast<long long>(seen.at(i)), i + 1, "publish_serial keeps topic-level FIFO");
    }
    expect(seqs[0] < seqs[1] && seqs[1] < seqs[2] && seqs[2] < seqs[3],
           "seq consistent with delivery order");
  });

  // case6: `publish_serial` snapshot semantics — subscribers added after the publish call do not
  // join this publication
  run_case(__func__, "case6", [] {
    shuttle::Publisher<PubMsg> pub("pub.seq.snap");
    std::size_t first = 0;
    auto s1 = shuttle::subscribe<PubMsg>("pub.seq.snap", [&](const PubMsg&, const shuttle::Meta&) {
      ++first;
      weave::sleep(200_us);  // widen the window: let the new subscriber register mid-delivery
    });

    auto h = pub.publish_serial(PubMsg{1});
    expect_eq(static_cast<long long>(h.subscriber_count()), 1,
              "the snapshot is locked at publish time");

    std::size_t late = 0;
    auto s2 = shuttle::subscribe<PubMsg>("pub.seq.snap",
                                         [&](const PubMsg&, const shuttle::Meta&) { ++late; });
    h.wait();

    expect_eq(static_cast<long long>(first), 1, "the existing subscriber receives");
    expect_eq(static_cast<long long>(late), 0,
              "a subscriber added after the publish does not receive this frame");

    // The target set of the *next* frame is computed at its publish time, so it includes the
    // subscriber that registered in between.
    auto h2 = pub.publish_serial(PubMsg{2});
    expect_eq(static_cast<long long>(h2.subscriber_count()), 2,
              "the next publish sees the subscriber registered in between");
    h2.wait();
    expect_eq(static_cast<long long>(late), 1, "the late subscriber receives the next frame");
  });

  // case7: `publish_serial` failure aggregation — one subscriber throwing does not affect the
  // others; result() rethrows
  run_case(__func__, "case7", [] {
    shuttle::Publisher<PubMsg> pub("pub.seq.fail");
    std::size_t ok = 0;
    auto bad = shuttle::subscribe<PubMsg>("pub.seq.fail", [](const PubMsg&, const shuttle::Meta&) {
      throw std::runtime_error("subscriber failing on purpose");
    });
    auto good = shuttle::subscribe<PubMsg>("pub.seq.fail",
                                           [&](const PubMsg&, const shuttle::Meta&) { ++ok; });

    auto h = pub.publish_serial(PubMsg{1});
    h.wait();
    expect(h.done(), "all subscriber callbacks finished (failures included)");
    expect_eq(static_cast<long long>(h.finished()), 2, "finished == subscriber_count");
    expect_eq(static_cast<long long>(ok), 1, "a failure does not block the remaining subscribers");
    expect_eq(static_cast<long long>(h.failures().size()), 1,
              "failures are aggregated per subscriber");
    expect(!h.failures().at(0).subscriber.empty(),
           "the failure record carries a subscriber description");
    // The failure is recorded as failed at both subscriber and topic level (the third dropped
    // component;
    expect_eq(static_cast<long long>(bad.dropped()), 1, "the failed subscriber records dropped");
    expect_eq(static_cast<long long>(good.dropped()), 0,
              "the successful subscriber records no dropped");
    const auto info = shuttle::broker::topic_info("pub.seq.fail");
    expect(info.has_value(), "topic is introspectable");
    expect_eq(static_cast<long long>(info->failed), 1, "topic-level failed recorded");
    expect_eq(static_cast<long long>(info->retired), 0, "no unsubscribes");
    expect_eq(static_cast<long long>(info->skipped), 0, "no policy skips");
    expect_eq(static_cast<long long>(info->dropped), 1,
              "topic-level dropped == retired + skipped + failed + revoked");

    bool threw = false;
    std::string what;
    try {
      h.result();
    } catch (const std::exception& e) {
      threw = true;
      what = e.what();
    }
    expect(threw, "result() must rethrow the failure");
    expect(what.find("subscriber failing on purpose") != std::string::npos,
           "the rethrown exception is identifiable");
  });

  // case8: `publish_ordered` — each subscriber gets its own callback process; complete only
  // after all arrive
  run_case(__func__, "case8", [] {
    shuttle::Publisher<PubMsg> pub("pub.par.all");
    std::size_t a = 0, b = 0, c = 0;
    auto sa = shuttle::subscribe<PubMsg>("pub.par.all", [&](const PubMsg&, const shuttle::Meta&) {
      ++a;
      weave::sleep(20_us);
    });
    auto sb = shuttle::subscribe<PubMsg>("pub.par.all", [&](const PubMsg&, const shuttle::Meta&) {
      ++b;
      weave::sleep(40_us);
    });
    auto sc = shuttle::subscribe<PubMsg>("pub.par.all",
                                         [&](const PubMsg&, const shuttle::Meta&) { ++c; });

    auto h = pub.publish_ordered(PubMsg{7});
    expect_eq(static_cast<long long>(h.subscriber_count()), 3, "delivered to three subscribers");
    expect_eq(static_cast<long long>(a + b + c), 0,
              "publish_ordered returns immediately without blocking the publisher");

    h.wait();
    expect_eq(static_cast<long long>(a), 1, "subscriber A completed");
    expect_eq(static_cast<long long>(b), 1, "subscriber B completed");
    expect_eq(static_cast<long long>(c), 1, "subscriber C completed");
    expect(h.done(), "done() is true once all complete");
  });

  // case9: publishing with zero subscribers — completes immediately, does not hang
  run_case(__func__, "case9", [] {
    shuttle::Publisher<PubMsg> pub("pub.empty");
    auto h = pub.publish_serial(PubMsg{1});
    expect_eq(static_cast<long long>(h.subscriber_count()), 0, "no subscribers");
    h.wait();
    expect(h.done(), "a publication with zero subscribers completes immediately");

    auto p = pub.publish_ordered(PubMsg{2});
    p.wait();
    expect(p.done(), "publish_ordered with zero subscribers also completes immediately");
  });

  // case10: wait(timeout) returns false on timeout and does not swallow the later completion
  run_case(__func__, "case10", [] {
    shuttle::Publisher<PubMsg> pub("pub.timeout");
    auto s = shuttle::subscribe<PubMsg>(
        "pub.timeout", [](const PubMsg&, const shuttle::Meta&) { weave::sleep(20_ms); });

    auto h = pub.publish_serial(PubMsg{1});
    expect(!h.wait(1_us), "timeout returns false");
    h.wait();  // keep waiting; must be able to complete
    expect(h.done(), "still able to wait to completion after the timeout");
    expect(h.failures().empty(), "no failures");
  });

  // case11: entry selection — `now` only uses the nonblocking entry; `serial`/`ordered` deliver
  // to all (each subscriber on the entry it registered)
  run_case(__func__, "case11", [] {
    shuttle::Publisher<PubMsg> pub("pub.once");
    std::size_t blocking_frames = 0;
    std::size_t nb_frames = 0;
    auto sb = shuttle::subscribe<PubMsg>(
        "pub.once", [&](const PubMsg&, const shuttle::Meta&) { ++blocking_frames; });
    auto sn = shuttle::subscribe<PubMsg>(
        "pub.once", shuttle::nb([&](const PubMsg&, const shuttle::Meta&) { ++nb_frames; }));

    pub.publish_now(PubMsg{1}, shuttle::NowPolicy::skip);  // only hits the nonblocking entry
    expect_eq(static_cast<long long>(nb_frames), 1, "publish_now hits the nonblocking entry");
    expect_eq(static_cast<long long>(blocking_frames), 0,
              "publish_now skip does not hit the blocking entry");

    // The target set of `serial`/`ordered` is "all matching subscribers": each receives one
    // frame
    auto hp = pub.publish_ordered(PubMsg{2});
    hp.wait();
    expect_eq(static_cast<long long>(blocking_frames), 1,
              "publish_ordered hits the blocking entry");
    expect_eq(static_cast<long long>(nb_frames), 2,
              "publish_ordered also hits the nonblocking entry");
    expect_eq(static_cast<long long>(hp.subscriber_count()), 2,
              "publish_ordered target count = all subscribers");

    auto hs = pub.publish_serial(PubMsg{3});
    hs.wait();
    expect_eq(static_cast<long long>(blocking_frames), 2, "publish_serial hits the blocking entry");
    expect_eq(static_cast<long long>(nb_frames), 3,
              "publish_serial also hits the nonblocking entry");
    expect_eq(static_cast<long long>(hs.subscriber_count()), 2,
              "publish_serial target count = all subscribers");
  });

  // case12: visibility counters — the handle returned by publish_now(defer) covers both the
  // nonblocking and the deferred parts
  run_case(__func__, "case12", [] {
    shuttle::Publisher<PubMsg> pub("pub.vis");
    std::size_t blk = 0;
    std::size_t nbh = 0;
    auto sb =
        shuttle::subscribe<PubMsg>("pub.vis", [&](const PubMsg&, const shuttle::Meta&) { ++blk; });
    auto sn = shuttle::subscribe<PubMsg>(
        "pub.vis", shuttle::nb([&](const PubMsg&, const shuttle::Meta&) { ++nbh; }));

    auto h = pub.publish_now(PubMsg{1}, shuttle::NowPolicy::defer);
    expect_eq(static_cast<long long>(h.subscriber_count()), 2,
              "targets include both the nonblocking and the deferred parts");
    expect_eq(static_cast<long long>(h.deferred()), 1, "deferred count is 1");
    expect_eq(static_cast<long long>(h.skipped()), 0, "defer skips no one");
    expect_eq(static_cast<long long>(nbh), 1,
              "the nonblocking part is done when publish_now returns");
    expect_eq(static_cast<long long>(blk), 0, "the deferred part has not started yet");
    expect(!h.done(), "deferred not finished → the handle is not done");
    h.wait();
    expect(h.done(), "the handle completes once the deferred part finishes");
    expect_eq(static_cast<long long>(blk), 1, "the deferred subscriber eventually receives");
    expect_eq(static_cast<long long>(h.finished()), 2, "finished covers both parts");

    auto skip_h = pub.publish_now(PubMsg{2}, shuttle::NowPolicy::skip);
    expect_eq(static_cast<long long>(skip_h.skipped()), 1, "skip counts into skipped");
    expect_eq(static_cast<long long>(skip_h.deferred()), 0, "skip does not count into deferred");

    auto info = shuttle::broker::topic_info("pub.vis");
    expect(info.has_value(), "topic exists");
    expect_eq(static_cast<long long>(info->deferred), 1, "topic-level cumulative deferred counter");
  });

  // case13: defer shares the same serial chain as publish_serial → background delivery order ==
  // publish order
  run_case(__func__, "case13", [] {
    shuttle::Publisher<PubMsg> pub("pub.defer.order");
    std::vector<std::uint32_t> order;
    auto sb =
        shuttle::subscribe<PubMsg>("pub.defer.order", [&](const PubMsg& m, const shuttle::Meta&) {
          order.push_back(m.v);
          weave::sleep(20_us);
        });

    pub.publish_now(PubMsg{1},
                    shuttle::NowPolicy::defer);  // skeleton: goes through the background chain
    pub.publish_serial(PubMsg{2});
    pub.publish_now(PubMsg{3}, shuttle::NowPolicy::defer);
    auto last = pub.publish_serial(PubMsg{4});
    last.wait();

    expect_eq(static_cast<long long>(order.size()), 4,
              "all four frames delivered in the background");
    for (std::size_t i = 0; i < order.size(); ++i)
      expect_eq(static_cast<long long>(order.at(i)), static_cast<long long>(i + 1),
                "mixed defer and serial still keeps publication order");
  });

  // case14: a failure in the synchronous section of `publish_now` — the remaining nonblocking
  // targets are still attempted, the defer section still enters the chain, and the first
  // exception is thrown to the caller only after all attempts (no more "pub_complete first, throw
  // later").
  run_case(__func__, "case14", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.throw");
    std::size_t second = 0, blocking_hits = 0;
    auto s1 = shuttle::subscribe<PubMsg>(
        "pub.now.throw",
        shuttle::nb([](const PubMsg&, const shuttle::Meta&) { throw std::runtime_error("boom"); }));
    auto s2 = shuttle::subscribe<PubMsg>(
        "pub.now.throw", shuttle::nb([&](const PubMsg&, const shuttle::Meta&) { ++second; }));
    auto s3 = shuttle::subscribe<PubMsg>(
        "pub.now.throw", [&](const PubMsg&, const shuttle::Meta&) { ++blocking_hits; });

    bool threw = false;
    try {
      pub.publish_now(PubMsg{1});  // default defer
    } catch (const std::exception&) {
      threw = true;
    }
    expect(threw, "a synchronous-section exception still propagates to the caller");
    expect_eq(
        static_cast<long long>(second), 1,
        "the remaining nonblocking targets are still attempted after the first subscriber fails");
    weave::sleep(20_us);
    expect_eq(static_cast<long long>(blocking_hits), 1,
              "a synchronous-section failure does not affect the defer-section delivery");
    auto info = shuttle::broker::topic_info("pub.now.throw");
    expect(info.has_value(), "topic exists");
    expect_eq(static_cast<long long>(info->published), 1, "the frame was published");
    expect_eq(static_cast<long long>(info->deferred), 1,
              "the defer section still entered the chain");
  });

  // case15: a type outside the target set — a wildcard subscriber is a target only for frames
  // matching "name ∩ type"; type-disjoint frames are not even targets: subscriber_count() is 0,
  // completes immediately, no delivery unit, no counters at all
  run_case(__func__, "case15", [] {
    shuttle::Publisher<PubMsg> pub_a("pub.filter.a");
    shuttle::Publisher<PubMsgOther> pub_b("pub.filter.b");
    std::size_t got = 0;
    auto s = shuttle::subscribe<PubMsg>("pub.filter.*",
                                        [&](const PubMsg&, const shuttle::Meta&) { ++got; });

    auto ha = pub_a.publish_serial(PubMsg{1});
    ha.wait();
    expect_eq(static_cast<long long>(got), 1, "a matching type is still delivered");
    expect_eq(static_cast<long long>(ha.subscriber_count()), 1, "a target when matching");

    auto hb = pub_b.publish_serial(PubMsgOther{2});
    hb.wait();
    expect_eq(static_cast<long long>(got), 1, "a type-disjoint frame never enters the callback");
    expect_eq(static_cast<long long>(hb.subscriber_count()), 0, "type-disjoint means not a target");
    expect_eq(static_cast<long long>(hb.finished()), 0, "zero targets");
    expect(hb.done(), "zero targets complete immediately");
    expect_eq(static_cast<long long>(hb.retired()), 0,
              "not a target means nothing lands in retired either");
    expect_eq(static_cast<long long>(s.dropped()), 0,
              "no subscriber-level dropped either (it was never a target)");

    // Same publish flavor, same topic entry: reject of `now` also counts only blocking subscribers
    // in the target set
    auto hc = pub_b.publish_now(PubMsgOther{3}, shuttle::NowPolicy::defer);
    hc.wait();
    expect_eq(static_cast<long long>(hc.subscriber_count()), 0,
              "publish_now also counts by the target set");
  });

  // case16: `publish_serial` with zero targets completes immediately; a `reject`ed frame is never
  // published (consumes no seq/published)
  run_case(__func__, "case16", [] {
    shuttle::Publisher<PubMsg> pub("pub.now.empty");
    auto h = pub.publish_serial(PubMsg{1});
    expect(h.done(), "zero targets complete immediately, no delivery unit created");
    expect_eq(static_cast<long long>(h.subscriber_count()), 0, "zero targets");
    expect_eq(static_cast<long long>(h.finished()), 0, "completed with zero counts");

    shuttle::Publisher<PubMsg> p2("pub.now.reject2");
    std::size_t hits = 0;
    auto s = shuttle::subscribe<PubMsg>("pub.now.reject2",
                                        [&](const PubMsg&, const shuttle::Meta&) { ++hits; });
    bool threw = false;
    try {
      p2.publish_now(PubMsg{1}, shuttle::NowPolicy::reject);
    } catch (const shuttle::CapabilityError&) {
      threw = true;
    }
    expect(threw, "reject throws CapabilityError");
    auto info = shuttle::broker::topic_info("pub.now.reject2");
    expect(info.has_value(), "topic exists");
    expect_eq(static_cast<long long>(info->published), 0,
              "a rejected frame was never published (consumes no seq)");
    expect_eq(static_cast<long long>(hits), 0, "no callback was invoked at all");
  });

  // case17: a publish_now cycle is stopped by the reentrancy bound instead of blowing the stack
  // (A's nonblocking subscriber publishes to B, B's publishes back to A)
  run_case(__func__, "case17", [] {
    shuttle::Publisher<PubMsg> pa("pub.cycle.a");
    shuttle::Publisher<PubMsg> pb("pub.cycle.b");
    std::size_t a_hits = 0;
    std::size_t b_hits = 0;
    auto sa = shuttle::subscribe<PubMsg>("pub.cycle.a",
                                         shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) {
                                           ++a_hits;
                                           pb.publish_now(PubMsg{m.v});
                                         }));
    auto sb = shuttle::subscribe<PubMsg>("pub.cycle.b",
                                         shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) {
                                           ++b_hits;
                                           pa.publish_now(PubMsg{m.v});
                                         }));

    bool threw = false;
    try {
      pa.publish_now(PubMsg{1});
    } catch (const shuttle::PublishError& e) {
      threw = std::string(e.what()).find("nested deeper than") != std::string::npos;
    }
    expect(threw, "a publish_now cycle is refused with PublishError");
    expect(a_hits > 1 && b_hits > 1, "the cycle really ran before the bound stopped it");
  });

  // case18: `publish_ordered` is FIFO per (topic, subscriber) — under the old "no ordering at
  // all" contract a slow frame could be overtaken by the next frame inside the same subscriber
  run_case(__func__, "case18", [] {
    shuttle::Publisher<PubMsg> pub("pub.par.fifo");
    std::string slow_order;
    std::string fast_order;
    auto slow =
        shuttle::subscribe<PubMsg>("pub.par.fifo", [&](const PubMsg& m, const shuttle::Meta&) {
          if (m.v == 1)
            weave::sleep(50_us);  // frame 1 stalls: without a per-subscriber chain the
                                  // later frames run straight past it
          slow_order += std::to_string(m.v);
        });
    auto fast = shuttle::subscribe<PubMsg>(
        "pub.par.fifo",
        [&](const PubMsg& m, const shuttle::Meta&) { fast_order += std::to_string(m.v); });

    std::vector<shuttle::Publication> hs;
    for (std::uint32_t v = 1; v <= 6; ++v) hs.push_back(pub.publish_ordered(PubMsg{v}));
    for (auto& h : hs) h.wait();

    expect(slow_order == "123456", "a subscriber sees its own frames in publish order");
    expect(fast_order == "123456", "the other subscriber sees publish order too");
    expect(hs.back().done(), "every frame reaches a terminal state");
  });

  // case19: the per-subscriber chain serializes only that subscriber — a slow subscriber does not
  // delay another subscriber's callbacks (parallel across subscribers is preserved)
  run_case(__func__, "case19", [] {
    shuttle::Publisher<PubMsg> pub("pub.par.indep");
    std::size_t slow_done = 0;
    std::size_t fast_done = 0;
    auto slow =
        shuttle::subscribe<PubMsg>("pub.par.indep", [&](const PubMsg&, const shuttle::Meta&) {
          weave::sleep(100_us);
          ++slow_done;
        });
    auto fast = shuttle::subscribe<PubMsg>(
        "pub.par.indep", [&](const PubMsg&, const shuttle::Meta&) { ++fast_done; });

    auto h1 = pub.publish_ordered(PubMsg{1});
    auto h2 = pub.publish_ordered(PubMsg{2});
    // Frame 1 sleeps 100us, frame 2 is queued behind it for the slow subscriber, while the fast
    // subscriber already finished both.
    weave::sleep(20_us);
    expect_eq(static_cast<long long>(fast_done), 2, "the fast subscriber is not held back");
    expect_eq(static_cast<long long>(slow_done), 0, "the slow subscriber is still on frame 1");
    h1.wait();
    h2.wait();
    expect_eq(static_cast<long long>(slow_done), 2, "the queued frame runs after the first");
    expect_eq(static_cast<long long>(fast_done), 2, "no duplicate deliveries");
  });

  // case20: the same publish from a callback is legal when it does not wait — the diagnosis must
  // not fire on fire-and-forget (publishing on your own topic is a normal relay). The waiting
  // variant cannot live here: it ends the run (weave::fatal), see tests/shuttle_tests_fatal.cpp
  run_case(__func__, "case20", [] {
    shuttle::Publisher<PubMsg> pub("pub.selfpub");
    std::string order;
    std::vector<shuttle::Publication> inner;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.selfpub", [&](const PubMsg& m, const shuttle::Meta&) {
          order += std::to_string(m.v);
          if (m.v == 1) inner.push_back(pub.publish_serial(PubMsg{2}));
        });
    auto outer = pub.publish_serial(PubMsg{1});
    outer.wait();
    for (auto& h : inner) h.wait();
    expect(order == "12", "fire-and-forget publishing from a callback is not a deadlock");
  });

  // case21: a frame still queued behind the topic chain is revoked without ever running its
  // callback — the target is counted revoked, and a second revoke changes nothing
  run_case(__func__, "case21", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.queued");
    weave::Event gate;
    std::vector<std::uint32_t> seen;
    bool entered = false;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.queued", [&](const PubMsg& m, const shuttle::Meta&) {
          entered = true;
          seen.push_back(m.v);
          gate.wait();
        });
    auto first = pub.publish_serial(PubMsg{1});
    auto second = pub.publish_serial(PubMsg{2});
    while (!entered) weave::sleep(1_us);  // frame 1 is now inside its callback
    expect(!second.done(), "the queued frame is not finished while frame 1 holds the chain");
    expect(second.revoke(), "a queued frame can be revoked before it starts");
    expect(second.done(), "a revoked queued frame is terminal immediately");
    expect_eq(static_cast<long long>(second.revoked()), 1, "the target is counted revoked");
    expect_eq(static_cast<long long>(second.finished()), 1, "revocation is a terminal state");
    expect(second.failures().empty(), "revocation is not a failure");
    expect(second.revoke_requested(), "the frame remembers the decision");
    expect(!second.revoke(), "revocation is idempotent");
    const auto info = shuttle::broker::topic_info("pub.rev.queued");
    expect(info.has_value(), "the revoked topic is introspectable");
    expect_eq(static_cast<long long>(info->revoked), 1, "topic-level revoked recorded");
    expect_eq(static_cast<long long>(info->dropped), 1, "the revoked target counts as dropped");
    expect_eq(static_cast<long long>(info->dropped),
              static_cast<long long>(info->retired + info->skipped + info->failed + info->revoked),
              "topic-level dropped == retired + skipped + failed + revoked");
    gate.set();
    first.wait();
    expect(seen.size() == 1 && seen[0] == 1, "the revoked frame's callback never ran");
  });

  // case22: revoking a finished frame is a no-op — nothing changes, nothing is recounted
  run_case(__func__, "case22", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.done");
    std::size_t hits = 0;
    auto sub = shuttle::subscribe<PubMsg>("pub.rev.done",
                                          [&](const PubMsg&, const shuttle::Meta&) { ++hits; });
    auto h = pub.publish_serial(PubMsg{3});
    h.wait();
    expect(h.done(), "the frame completed");
    expect(!h.revoke(), "a completed frame cannot be revoked");
    expect(!h.revoke_requested(), "no revocation was recorded");
    expect_eq(static_cast<long long>(h.revoked()), 0, "no target is counted revoked");
    expect_eq(static_cast<long long>(hits), 1, "the delivered target stays delivered");
    expect_eq(static_cast<long long>(h.finished()), 1, "finished is unchanged");
  });

  // case23: revoking a frame whose callback is already running — the cleanup hook runs
  // synchronously with the payload the callback got, then the unit is cancelled at its blocking
  // point, so the target ends revoked and no Failure is recorded
  run_case(__func__, "case23", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.active");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    int completed = 0;
    int hook_calls = 0;
    std::uint32_t hook_v = 0;
    std::string hook_topic;
    auto sub = shuttle::subscribe<PubMsg>(
        "pub.rev.active",
        [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
          ++completed;
        },
        [&](const PubMsg& m, const shuttle::Meta& meta) {
          ++hook_calls;
          hook_v = m.v;
          hook_topic = std::string(meta.topic_name);
        });
    auto h = pub.publish_serial(PubMsg{7});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "an in-flight frame can be revoked");
    expect_eq(hook_calls, 1, "the cleanup hook runs synchronously inside revoke()");
    expect_eq(static_cast<long long>(hook_v), 7, "the hook sees the payload the callback got");
    expect(hook_topic == "pub.rev.active", "the hook sees the frame's metadata");
    expect(h.revoke_requested(), "the frame remembers the decision");
    h.wait();
    expect_eq(cancelled, 1, "the callback saw the cancellation at its blocking point");
    expect_eq(completed, 0, "the callback never finished");
    expect_eq(static_cast<long long>(h.revoked()), 1, "the cancelled target is counted revoked");
    expect(h.failures().empty(), "revocation leaves no Failure behind");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame reached a terminal state");
    expect(!h.revoke(), "a revoked frame cannot be revoked again");
  });

  // case24: a cleanup hook that throws is a failure, not a clean revocation — the target is
  // settled failed, the cancellation of the unit still happens
  run_case(__func__, "case24", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.hookfail");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    auto sub = shuttle::subscribe<PubMsg>(
        "pub.rev.hookfail",
        [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
        },
        [&](const PubMsg&, const shuttle::Meta&) { throw std::runtime_error("hook blew up"); });
    auto h = pub.publish_serial(PubMsg{4});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "the frame is revoked even though the hook throws");
    h.wait();
    expect_eq(cancelled, 1, "the unit is cancelled regardless of the hook");
    expect_eq(static_cast<long long>(h.failures().size()), 1, "the hook failure is recorded");
    expect(h.failures()[0].subscriber.rfind("cpp sub ", 0) == 0,
           "the Failure names the subscriber handle");
    expect_eq(static_cast<long long>(h.revoked()), 0,
              "a half-released target is not a clean revocation");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame still terminates");
  });

  // case25: revoke_topic matches the concrete topic of every in-flight frame — a second call
  // returns 0, and frames outside the pattern are untouched
  run_case(__func__, "case25", [] {
    shuttle::Publisher<PubMsg> pub_a("pub.rev.batch.alpha");
    shuttle::Publisher<PubMsg> pub_b("pub.rev.batch.beta");
    shuttle::Publisher<PubMsg> pub_c("pub.rev.other");
    weave::Event gate;
    int entered = 0;
    auto blocker = [&](const PubMsg&, const shuttle::Meta&) {
      ++entered;
      gate.wait();
    };
    auto sa = shuttle::subscribe<PubMsg>("pub.rev.batch.alpha", blocker);
    auto sb = shuttle::subscribe<PubMsg>("pub.rev.batch.beta", blocker);
    auto sc = shuttle::subscribe<PubMsg>("pub.rev.other", blocker);
    auto ha = pub_a.publish_serial(PubMsg{1});
    auto hb = pub_b.publish_serial(PubMsg{2});
    auto hc = pub_c.publish_serial(PubMsg{3});
    weave::sleep(1_us);
    while (entered < 3) weave::sleep(1_us);
    expect_eq(static_cast<long long>(shuttle::revoke_topic("pub.rev.batch.*")), 2,
              "both matching in-flight frames are revoked");
    expect_eq(static_cast<long long>(shuttle::revoke_topic("pub.rev.batch.*")), 0,
              "an already revoked set revokes nothing new");
    ha.wait();
    hb.wait();
    expect(ha.done() && hb.done(), "both revoked frames are terminal");
    expect_eq(static_cast<long long>(ha.revoked()), 1, "alpha counts its target revoked");
    expect_eq(static_cast<long long>(hb.revoked()), 1, "beta counts its target revoked");
    gate.set();
    hc.wait();
    expect(hc.done(), "the frame outside the pattern delivered normally");
    expect_eq(static_cast<long long>(hc.revoked()), 0,
              "the frame outside the pattern was not revoked");
  });

  // case26: publish_now(defer) hands its blocking targets to a background chain frame; the handle
  // covers both halves, so revoking it reaches the deferred half and merges the count back
  run_case(__func__, "case26", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.defer");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.defer", [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
        });
    auto h = pub.publish_now(PubMsg{9});  // default policy: defer
    expect_eq(static_cast<long long>(h.subscriber_count()), 1,
              "the blocking target belongs to the frame");
    expect_eq(static_cast<long long>(h.deferred()), 1, "its delivery is deferred");
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "a publish_now frame is revocable while its deferred half runs");
    h.wait();
    expect_eq(cancelled, 1, "the deferred delivery was cancelled");
    expect_eq(static_cast<long long>(h.revoked()), 1,
              "the deferred half's revoked count is merged back");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the handle covers both halves");
    expect(h.failures().empty(), "no Failure is recorded for a clean revocation");
  });

  // case27: revoking queued frames must not strand the topic chain — the revoked units reach a
  // terminal state, release the tail, and a later frame is delivered normally
  run_case(__func__, "case27", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.chain");
    weave::Event gate;
    bool entered = false;
    std::vector<std::uint32_t> seen;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.chain", [&](const PubMsg& m, const shuttle::Meta&) {
          seen.push_back(m.v);
          if (m.v == 1) {
            entered = true;
            gate.wait();
          }
        });
    auto first = pub.publish_serial(PubMsg{1});
    auto second = pub.publish_serial(PubMsg{2});
    auto third = pub.publish_serial(PubMsg{3});
    while (!entered) weave::sleep(1_us);
    expect(second.revoke(), "frame 2 is revoked while queued");
    expect(third.revoke(), "frame 3 is revoked while queued");
    gate.set();
    first.wait();
    second.wait();
    third.wait();
    auto fourth = pub.publish_serial(PubMsg{4});
    fourth.wait();
    expect(seen.size() == 2 && seen[0] == 1 && seen[1] == 4,
           "revoked frames never ran and did not stall the chain");
    expect_eq(static_cast<long long>(second.revoked() + third.revoked()), 2,
              "both revoked frames counted their target");
  });

  // case28: a running plain callback (no cleanup hook) is revoked all the same — Task::cancel
  // reaches its blocking point, the callback's own catch rethrows, and the target ends revoked
  // with no Failure. The hook adds out-of-band cleanup; it is not a precondition for revocation.
  run_case(__func__, "case28", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.plain");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    int completed = 0;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.plain", [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;  // the only cleanup a non-revocable callback has is its own frame
          }
          ++completed;
        });
    auto h = pub.publish_serial(PubMsg{5});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "a frame running a plain callback can be revoked");
    h.wait();
    expect_eq(cancelled, 1, "the cancellation reached the callback at its blocking point");
    expect_eq(completed, 0, "the callback never finished");
    expect_eq(static_cast<long long>(h.revoked()), 1,
              "the target is counted revoked without a cleanup hook");
    expect_eq(static_cast<long long>(sub.revoked()), 1,
              "the subscriber counts the revoked delivery");
    expect(h.failures().empty(), "a clean revocation records no Failure");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame reached a terminal state");
    expect(!h.revoke(), "a revoked frame cannot be revoked again");
  });

  // case29: revocation never cancels through a shield — the callback unwinds at the proxy await
  // and its target ends revoked, while the shielded span keeps running to completion
  run_case(__func__, "case29", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.shield");
    weave::Event gate;
    bool span_entered = false;
    int span_done = 0;
    int cancelled = 0;
    weave::Task span;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.shield", [&](const PubMsg&, const shuttle::Meta&) {
          span = weave::create_task("shielded span", [&] {
            span_entered = true;
            gate.wait();
            ++span_done;
          });
          weave::Task proxy = weave::shield(span);
          try {
            proxy.await();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
        });
    auto h = pub.publish_serial(PubMsg{6});
    while (!span_entered) weave::sleep(1_us);
    expect(h.revoke(), "a frame whose callback awaits a shielded span is revocable");
    h.wait();
    expect_eq(cancelled, 1, "the callback is interrupted at the proxy await");
    expect_eq(static_cast<long long>(h.revoked()), 1, "the interrupted target is counted revoked");
    expect_eq(span_done, 0, "the shielded span is still running when the frame lands");
    gate.set();
    span.await();
    expect_eq(span_done, 1, "the shielded span ran to completion on its own");
  });

  // case30: a callback that swallows CancelledError and returns still counts revoked —
  // revocation outranks completion: the cleanup hook already ran, so the callback may have read
  // its effects as "we are being torn down" and returned early. The broker settles the target from
  // the slot it marked at revocation time, never from how (or whether) the callback stopped.
  run_case(__func__, "case30", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.refuse");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    int completed = 0;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.rev.refuse", [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;  // refusal: swallow it and run on
          }
          ++completed;
        });
    auto h = pub.publish_serial(PubMsg{8});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "the frame is revoked while the callback runs");
    h.wait();
    expect_eq(cancelled, 1, "the cancellation was delivered at the blocking point");
    expect_eq(completed, 1, "the callback refused it and ran to completion");
    expect_eq(static_cast<long long>(sub.received()), 0,
              "a target revoked while active is not a delivered one");
    expect_eq(static_cast<long long>(h.revoked()), 1,
              "revocation outranks the callback's normal return");
    expect_eq(static_cast<long long>(sub.revoked()), 1,
              "the subscriber counts the revoked delivery, not a received one");
    expect(h.failures().empty(), "refusing a cancellation is not a failure");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame reached a terminal state");
  });

  // case31: the revocation settles the target it caught, not the first slot of the frame — an
  // earlier target that finished before the revocation stays delivered while the one that was
  // active is revoked, even though it swallowed the cancellation and returned normally.
  run_case(__func__, "case31", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.slot");
    weave::Event gate;
    bool entered = false;
    int first_done = 0;
    int second_done = 0;
    auto first = shuttle::subscribe<PubMsg>(
        "pub.rev.slot", [&](const PubMsg&, const shuttle::Meta&) { ++first_done; });
    auto second =
        shuttle::subscribe<PubMsg>("pub.rev.slot", [&](const PubMsg&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            // swallow it: the target still settles revoked, and only that target
          }
          ++second_done;
        });
    auto h = pub.publish_serial(PubMsg{9});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "the frame is revoked while its second target runs");
    h.wait();
    expect_eq(first_done, 1, "the target that finished before the revocation ran");
    expect_eq(second_done, 1, "the caught target ran on after swallowing the cancellation");
    expect_eq(static_cast<long long>(first.received()), 1,
              "the target that finished before the revocation is counted received");
    expect_eq(static_cast<long long>(second.received()), 0,
              "the target the revocation caught is not counted received");
    expect_eq(static_cast<long long>(h.revoked()), 1,
              "only the target the revocation caught is revoked");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "both targets reached a terminal state");
    expect_eq(static_cast<long long>(second.revoked()), 1,
              "the revoked count lands on the caught subscriber, not on the frame's first slot");
    expect(h.failures().empty(), "swallowing the cancellation is not a failure");
  });

  // case32: revoke_all reaches every in-flight frame across topics — a second call returns 0, and
  // frames that are not in flight are unaffected
  run_case(__func__, "case32", [] {
    shuttle::Publisher<PubMsg> pub_a("pub.rev.all.alpha");
    shuttle::Publisher<PubMsg> pub_b("pub.rev.all.beta");
    weave::Event gate;
    int entered = 0;
    auto blocker = [&](const PubMsg&, const shuttle::Meta&) {
      ++entered;
      gate.wait();
    };
    auto sa = shuttle::subscribe<PubMsg>("pub.rev.all.alpha", blocker);
    auto sb = shuttle::subscribe<PubMsg>("pub.rev.all.beta", blocker);
    auto ha = pub_a.publish_serial(PubMsg{1});
    auto hb = pub_b.publish_serial(PubMsg{2});
    while (entered < 2) weave::sleep(1_us);
    expect_eq(static_cast<long long>(shuttle::revoke_all()), 2,
              "revoke_all revokes every in-flight frame");
    expect_eq(static_cast<long long>(shuttle::revoke_all()), 0,
              "an already revoked set revokes nothing new");
    ha.wait();
    hb.wait();
    expect(ha.done() && hb.done(), "both revoked frames are terminal");
    expect_eq(static_cast<long long>(ha.revoked()), 1, "alpha counts its target revoked");
    expect_eq(static_cast<long long>(hb.revoked()), 1, "beta counts its target revoked");
  });

  // case33: Meta::stamp carries the simulation time at publish (weave::now()), visible to a
  // nonblocking entry on the publisher's own stack
  run_case(__func__, "case33", [] {
    shuttle::Publisher<PubMsg> pub("pub.stamp");
    weave::time_point seen{};
    auto sub = shuttle::subscribe<PubMsg>(
        "pub.stamp",
        shuttle::nb([&](const PubMsg&, const shuttle::Meta& meta) { seen = meta.stamp; }));
    weave::sleep(10_us);
    auto h = pub.publish_now(PubMsg{1});
    expect(h.done(), "the synchronous frame completed");
    expect(seen == weave::now(), "meta.stamp is the simulation time at publish");
    expect(seen.time_since_epoch().count() > 0, "the frame was stamped with a positive time");
  });

  // case34: revoking a frame parked at its trigger wait's blocking point — the wait is interrupted,
  // the target is settled revoked at once (never delivered), and the pending trigger never held the
  // topic chain, so a trigger-free frame overtakes it and later frames still run
  run_case(__func__, "case34", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.trigger");
    weave::Event never;  // deliberately never set
    std::vector<std::uint32_t> seen;
    auto sub = shuttle::subscribe<PubMsg>(
        "pub.rev.trigger", [&](const PubMsg& m, const shuttle::Meta&) { seen.push_back(m.v); });
    auto pending = pub.publish_serial(PubMsg{1}, shuttle::after(never));
    weave::sleep(0_us);  // hand over scheduling: the delivery unit runs and blocks in trig.wait()
    expect(!pending.done(), "an un-fired trigger keeps the frame pending");
    expect(sub.received() == 0, "the callback has not run while the trigger is pending");
    auto plain = pub.publish_serial(PubMsg{2});
    plain.wait();
    expect(seen.size() == 1 && seen[0] == 2,
           "a trigger-pending frame does not hold the topic chain");
    expect(pending.revoke(), "a frame parked at its trigger wait's blocking point can be revoked");
    expect(pending.done(), "revocation is terminal immediately, not at trigger time");
    expect(pending.wait(100_us), "waiting on a revoked frame returns at once");
    expect(pending.revoke_requested(), "the revocation is latched");
    expect_eq(static_cast<long long>(pending.revoked()), 1, "the target is counted revoked");
    expect_eq(static_cast<long long>(pending.finished()),
              static_cast<long long>(pending.subscriber_count()),
              "every target reached a terminal state");
    expect(pending.failures().empty(), "an interrupted trigger wait is not a failure");
    expect_eq(static_cast<long long>(sub.revoked()), 1,
              "the subscriber counts the revoked delivery");
    expect(seen.size() == 1, "the callback never ran for the revoked frame");
    auto later = pub.publish_serial(PubMsg{3});
    later.wait();
    expect(seen.size() == 2 && seen[0] == 2 && seen[1] == 3,
           "the chain is still usable after the revocation");
  });

  // case35: a nonblocking callback revokes the frame it is part of. publish_now runs on the
  // publisher's stack and tracks its frame in the broker's active set before the target loop, so
  // a bulk revocation issued from inside a callback reaches its own frame: the revoking target
  // settles revoked (never delivered) and the target behind it never runs, though it keeps its
  // subscription. The publisher never sees a second call — publish_now returning is the whole
  // revocation.
  run_case(__func__, "case35", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.selfnow");
    std::vector<std::uint32_t> seen;
    std::size_t swept = 0;
    auto first = shuttle::subscribe<PubMsg>("pub.rev.selfnow",
                                            shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) {
                                              seen.push_back(m.v + 100);
                                              swept = shuttle::revoke_topic("pub.rev.selfnow");
                                            }));
    auto second = shuttle::subscribe<PubMsg>(
        "pub.rev.selfnow",
        shuttle::nb([&](const PubMsg& m, const shuttle::Meta&) { seen.push_back(m.v + 200); }));
    auto h = pub.publish_now(PubMsg{1});
    expect_eq(static_cast<long long>(swept), 1,
              "a bulk revocation called from a callback finds the frame it is part of");
    expect(seen.size() == 1 && seen[0] == 101, "the target behind the revoking one never ran");
    expect(h.done(), "the synchronous frame is terminal when publish_now returns");
    expect(h.revoke_requested(), "the frame remembers the self-revocation");
    expect_eq(static_cast<long long>(h.revoked()), 2,
              "the revoking target and the skipped one both settle revoked");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "finished reaches the target count");
    expect(h.failures().empty(), "a self-revocation is not a failure");
    expect_eq(static_cast<long long>(first.received()), 0,
              "the revoking target is not counted delivered");
    expect_eq(static_cast<long long>(second.received()), 0,
              "the skipped target is not counted delivered");
    expect_eq(static_cast<long long>(first.revoked()), 1, "the revoking subscriber counts revoked");
    expect_eq(static_cast<long long>(second.revoked()), 1, "the skipped subscriber counts revoked");
    const auto info = shuttle::broker::topic_info("pub.rev.selfnow");
    expect(info.has_value(), "the topic is introspectable after the revocation");
    expect_eq(static_cast<long long>(info->revoked), 2, "topic-level revoked counts both targets");
  });

  // case36: a background callback revokes the frame it is delivering, through the handle of its
  // own frame (publish_serial returns it before the delivery unit runs). The cleanup hook of the
  // revoking target runs synchronously inside that revoke() call, the unit is cancelled at the
  // blocking point the callback reaches next, and the target behind it never runs.
  run_case(__func__, "case36", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.selfbg");
    weave::Event gate;  // never set: the self-cancellation is what ends the callback
    shuttle::Publication self;
    std::vector<std::uint32_t> seen;
    bool entered = false;
    bool accepted = false;
    bool hook_ran_in_revoke = false;
    int hook_calls = 0;
    int cancelled = 0;
    int completed = 0;
    auto first = shuttle::subscribe<PubMsg>(
        "pub.rev.selfbg",
        [&](const PubMsg& m, const shuttle::Meta&) {
          seen.push_back(m.v);
          entered = true;
          accepted = self.revoke();  // the very frame this callback belongs to
          hook_ran_in_revoke = (hook_calls == 1);
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
          ++completed;
        },
        [&](const PubMsg&, const shuttle::Meta&) { ++hook_calls; });
    auto second = shuttle::subscribe<PubMsg>(
        "pub.rev.selfbg",
        [&](const PubMsg& m, const shuttle::Meta&) { seen.push_back(m.v + 100); });
    self = pub.publish_serial(PubMsg{1});
    while (!entered) weave::sleep(1_us);  // hand over scheduling: the unit enters the callback
    self.wait();
    expect(accepted, "the callback's handle reaches the frame it is part of");
    expect_eq(hook_calls, 1, "the cleanup hook runs once for the revoking target");
    expect(hook_ran_in_revoke, "the hook ran before revoke() returned, not after a cancel");
    expect_eq(cancelled, 1, "the unit is cancelled at the callback's blocking point");
    expect_eq(completed, 0, "the callback never ran past the cancellation");
    expect(seen.size() == 1 && seen[0] == 1, "the target behind the revoking one never ran");
    expect(self.revoke_requested(), "the frame remembers the self-revocation");
    expect_eq(static_cast<long long>(self.revoked()), 2,
              "the revoking target and the skipped one both settle revoked");
    expect_eq(static_cast<long long>(self.finished()),
              static_cast<long long>(self.subscriber_count()), "finished reaches the target count");
    expect(self.failures().empty(), "a self-revocation is not a failure");
    expect_eq(static_cast<long long>(first.received()), 0,
              "the revoking target is not counted delivered");
    expect_eq(static_cast<long long>(first.revoked()), 1, "the revoking subscriber counts revoked");
    expect_eq(static_cast<long long>(second.revoked()), 1, "the skipped subscriber counts revoked");
    expect(!self.revoke(), "a frame revoked from its own callback cannot be revoked twice");
    // The cancelled unit released the topic chain: the topic still serves later frames.
    first.unsubscribe();
    second.unsubscribe();
    std::vector<std::uint32_t> later_seen;
    auto later_sub = shuttle::subscribe<PubMsg>(
        "pub.rev.selfbg",
        [&](const PubMsg& m, const shuttle::Meta&) { later_seen.push_back(m.v); });
    auto later = pub.publish_serial(PubMsg{2});
    later.wait();
    expect(later_seen.size() == 1 && later_seen[0] == 2,
           "the chain is usable after the self-revocation");
  });

  // case37: wait_topic is a completion barrier over the active snapshot; a frame
  // published after the snapshot is not waited for, and a frame that completes
  // normally satisfies the wait
  run_case(__func__, "case37", [] {
    shuttle::Publisher<PubMsg> pub("pub.wait.snap");
    weave::Event gate_a;
    weave::Event gate_b;
    std::size_t a_done = 0;
    std::size_t b_done = 0;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.wait.snap", [&](const PubMsg& m, const shuttle::Meta&) {
          if (m.v == 1) {
            gate_a.wait();
            ++a_done;
          } else {
            gate_b.wait();
            ++b_done;
          }
        });
    const auto a = pub.publish_serial(PubMsg{1});
    shuttle::Publication b;
    auto bg = weave::create_task("wait-snapshot-publisher", [&] {
      weave::sleep(10_us);
      b = pub.publish_serial(PubMsg{2});
      gate_a.set();  // release the first frame only after the second is active
    });
    expect_eq(static_cast<long long>(shuttle::wait_topic("pub.wait.snap")), 1,
              "wait_topic returns the snapshot size");
    expect_eq(static_cast<long long>(a_done), 1, "the snapshotted frame completed");
    expect(b.valid() && !b.done(),
           "a frame published while waiting is outside the wait_topic snapshot");
    gate_b.set();
    b.wait();
    bg.await();
    expect_eq(static_cast<long long>(b_done), 1, "the later frame completes on its own");
    expect_eq(static_cast<long long>(shuttle::wait_topic("pub.wait.none")), 0,
              "an empty active set completes immediately");
  });

  // case38: wait_all covers every active frame across topics; a timed wait gives
  // up without cancelling or revoking the frame
  run_case(__func__, "case38", [] {
    shuttle::Publisher<PubMsg> pub_a("pub.wait.all.a");
    shuttle::Publisher<PubMsg> pub_b("pub.wait.all.b");
    std::size_t done = 0;
    auto sub_a = shuttle::subscribe<PubMsg>("pub.wait.all.a",
                                            [&](const PubMsg&, const shuttle::Meta&) { ++done; });
    auto sub_b =
        shuttle::subscribe<PubMsg>("pub.wait.all.b", [&](const PubMsg&, const shuttle::Meta&) {
          weave::sleep(100_us);
          ++done;
        });
    const auto a = pub_a.publish_serial(PubMsg{1});
    const auto b = pub_b.publish_serial(PubMsg{2});
    expect_eq(static_cast<long long>(shuttle::wait_all()), 2,
              "wait_all snapshots both active frames");
    expect(a.done() && b.done(), "both frames completed");
    expect_eq(static_cast<long long>(done), 2, "both callbacks ran");

    weave::Event gate;
    std::size_t slow_done = 0;
    shuttle::Publisher<PubMsg> pub_slow("pub.wait.all.slow");
    auto sub_slow =
        shuttle::subscribe<PubMsg>("pub.wait.all.slow", [&](const PubMsg&, const shuttle::Meta&) {
          gate.wait();
          ++slow_done;
        });
    auto slow = pub_slow.publish_serial(PubMsg{3});
    // The slow frame is on a different topic from `done` above; wait_all sees it
    // and must time out without touching it.
    expect(!shuttle::wait_all(1_us), "a timed wait_all reports the expired deadline");
    gate.set();
    slow.wait();
    expect(slow.done(), "a timed-out batch wait does not cancel or revoke the frame");
    expect_eq(static_cast<long long>(slow_done), 1, "the late frame still completed");
    (void)sub_a;
    (void)sub_b;
    (void)sub_slow;
  });

  // case39: a batch wait inside a callback is legal when the snapshot does not
  // contain the frame being delivered; only the caller's own topic is rejected
  run_case(__func__, "case39", [] {
    shuttle::Publisher<PubMsg> pub_other("pub.wait.unrelated");
    shuttle::Publisher<PubMsg> pub_self("pub.wait.self");
    weave::Event gate;
    auto other_sub = shuttle::subscribe<PubMsg>(
        "pub.wait.unrelated", [&](const PubMsg&, const shuttle::Meta&) { gate.wait(); });
    auto other = pub_other.publish_serial(PubMsg{1});
    std::size_t seen = 0;
    auto self_sub =
        shuttle::subscribe<PubMsg>("pub.wait.self", [&](const PubMsg&, const shuttle::Meta&) {
          gate.set();  // let the unrelated frame finish while this callback waits
          seen = shuttle::wait_topic("pub.wait.unrelated");
        });
    auto self = pub_self.publish_serial(PubMsg{2});
    self.wait();
    other.wait();
    expect_eq(static_cast<long long>(seen), 1,
              "a callback may batch-wait for a topic other than its own");
    (void)other_sub;
    (void)self_sub;
  });

  // case40: a quiesce is not a snapshot; a frame published while it waits is
  // picked up by the next pass and the call returns only when the topic is quiet
  run_case(__func__, "case40", [] {
    shuttle::Publisher<PubMsg> pub("pub.quiesce.chain");
    weave::Event gate_a;
    weave::Event gate_b;
    std::size_t a_done = 0;
    std::size_t b_done = 0;
    shuttle::Publication b_handle;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.quiesce.chain", [&](const PubMsg& m, const shuttle::Meta&) {
          if (m.v == 1) {
            gate_a.wait();
            ++a_done;
          } else {
            gate_b.wait();
            ++b_done;
          }
        });
    auto a = pub.publish_serial(PubMsg{1});
    auto bg = weave::create_task("quiesce-publisher", [&] {
      weave::sleep(10_us);
      b_handle = pub.publish_serial(PubMsg{2});  // joins the chain behind frame 1
      b_handle.wait();
    });
    auto releaser = weave::create_task("quiesce-releaser", [&] {
      weave::sleep(20_us);
      gate_a.set();
      weave::sleep(30_us);
      gate_b.set();
    });
    shuttle::quiesce_topic("pub.quiesce.chain");
    expect_eq(static_cast<long long>(a_done), 1, "the first frame completed");
    expect(b_handle.valid() && b_handle.done(), "the frame published during the quiesce completed");
    expect_eq(static_cast<long long>(b_done), 1,
              "quiesce waits for a frame published after its first snapshot");
    expect(a.done(), "the original frame is still done");
    bg.await();
    releaser.await();
    shuttle::quiesce_all();  // nothing remains active
    expect(shuttle::quiesce_all(1_us), "an empty active set quiesces immediately");
    (void)sub;
  });

  // case41: a timed quiesce reports the deadline without cancelling or revoking
  // the frame; the untimed form completes once the frame is released
  run_case(__func__, "case41", [] {
    shuttle::Publisher<PubMsg> pub("pub.quiesce.timed");
    weave::Event gate;
    std::size_t done = 0;
    auto sub =
        shuttle::subscribe<PubMsg>("pub.quiesce.timed", [&](const PubMsg&, const shuttle::Meta&) {
          gate.wait();
          ++done;
        });
    auto h = pub.publish_serial(PubMsg{1});
    expect(!shuttle::quiesce_topic("pub.quiesce.timed", 1_us),
           "a timed quiesce reports the expired deadline");
    expect(!h.done(), "a timed-out quiesce does not cancel or revoke the frame");
    gate.set();
    shuttle::quiesce_topic("pub.quiesce.timed");
    expect(h.done(), "the untimed quiesce returns after the frame completes");
    expect_eq(static_cast<long long>(done), 1, "the callback ran exactly once");
    expect(shuttle::quiesce_all(1_us), "quiesce_all sees an empty active set");
    (void)sub;
  });

  // case42: publish_unordered starts one independent task per target without a chain
  run_case(__func__, "case42", [] {
    shuttle::Publisher<PubMsg> pub("pub.unordered.overlap");
    weave::Event first_started;
    weave::Event release_first;
    std::size_t first_count = 0;
    std::size_t second_for_first = 0;
    std::size_t second_for_second = 0;
    auto first = shuttle::subscribe<PubMsg>("pub.unordered.overlap",
                                            [&](const PubMsg& m, const shuttle::Meta&) {
                                              if (m.v == 1) {
                                                ++first_count;
                                                first_started.set();
                                                release_first.wait();
                                              } else if (m.v == 2) {
                                                ++second_for_first;
                                              }
                                            });
    auto second = shuttle::subscribe<PubMsg>("pub.unordered.overlap",
                                             [&](const PubMsg& m, const shuttle::Meta&) {
                                               if (m.v == 2) ++second_for_second;
                                             });

    auto h1 = pub.publish_unordered(PubMsg{1});
    first_started.wait();
    auto h2 = pub.publish_unordered(PubMsg{2});
    expect(h2.wait(1_ms), "second unordered frame completes before the first is released");
    expect_eq(static_cast<long long>(second_for_first), 1, "second frame reached target one");
    expect_eq(static_cast<long long>(second_for_second), 1, "second frame reached target two");
    expect(!h1.done(), "the first frame is still blocked in its target");
    release_first.set();
    h1.wait();
    expect(h1.done() && h2.done(), "both unordered frames complete");
    expect_eq(static_cast<long long>(first_count), 1, "first callback ran once");
    (void)first;
    (void)second;
  });

  // case43: an unordered frame waiting on a trigger does not hold serial's topic chain
  run_case(__func__, "case43", [] {
    shuttle::Publisher<PubMsg> pub("pub.unordered.trigger");
    std::size_t triggered = 0;
    std::size_t serial_seen = 0;
    auto sub = shuttle::subscribe<PubMsg>("pub.unordered.trigger",
                                          [&](const PubMsg& m, const shuttle::Meta&) {
                                            if (m.v == 1) {
                                              ++triggered;
                                            } else if (m.v == 2) {
                                              ++serial_seen;
                                            }
                                          });
    auto hu = pub.publish_unordered(PubMsg{1}, shuttle::after(50_us));
    auto hs = pub.publish_serial(PubMsg{2});
    expect(hs.wait(20_us),
           "an unordered frame waiting on its trigger does not hold serial's chain");
    expect_eq(static_cast<long long>(serial_seen), 1, "serial frame delivered first");
    expect_eq(static_cast<long long>(triggered), 0, "unordered trigger still holds its target");
    expect(!hu.done(), "unordered frame is not complete before its trigger");
    expect(hu.wait(1_ms), "unordered frame delivers once its trigger holds");
    expect_eq(static_cast<long long>(triggered), 1, "unordered callback ran once");
    (void)sub;
  });

  // case44: an unordered callback may publish to its own topic and wait for that frame — no chain
  run_case(__func__, "case44", [] {
    shuttle::Publisher<PubMsg> pub("pub.unordered.self");
    std::size_t outer_done = 0;
    std::size_t inner_seen = 0;
    auto sub = shuttle::subscribe<PubMsg>("pub.unordered.self",
                                          [&](const PubMsg& m, const shuttle::Meta&) {
                                            if (m.v == 1) {
                                              auto inner = pub.publish_unordered(PubMsg{2});
                                              inner.wait();
                                              ++outer_done;
                                            } else if (m.v == 2) {
                                              ++inner_seen;
                                            }
                                          });
    auto h = pub.publish_unordered(PubMsg{1});
    expect(h.wait(1_ms), "self-publishing unordered callback completes without self-wait");
    expect_eq(static_cast<long long>(outer_done), 1, "outer callback completed");
    expect_eq(static_cast<long long>(inner_seen), 1,
              "inner frame delivered to the same subscriber");
    (void)sub;
  });

  // case45: a byte subscription with a cleanup hook gets the same encoded bytes in both the
  // callback and the hook; revoking while active runs the hook synchronously and cancels the
  // blocking unit
  run_case(__func__, "case45", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.bytes.active");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    int completed = 0;
    int hook_calls = 0;
    std::vector<std::byte> callback_bytes;
    std::vector<std::byte> hook_bytes;
    std::uint64_t hook_seq = 0;
    std::string hook_topic;
    auto sub = shuttle::subscribe_bytes(
        "pub.rev.bytes.active",
        [&](const std::vector<std::byte>& bytes, const shuttle::Meta&) {
          callback_bytes = bytes;
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
          ++completed;
        },
        [&](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          ++hook_calls;
          hook_bytes = bytes;
          hook_seq = meta.topic_seq;
          hook_topic = std::string(meta.topic_name);
        });
    auto h = pub.publish_serial(PubMsg{7});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "an in-flight frame with a byte cleanup hook can be revoked");
    expect_eq(hook_calls, 1, "the byte cleanup hook runs synchronously inside revoke()");
    expect(!callback_bytes.empty() && hook_bytes == callback_bytes,
           "the hook gets the same encoded bytes the byte callback got");
    expect_eq(static_cast<long long>(hook_seq), 1, "the hook sees the frame's metadata");
    expect(hook_topic == "pub.rev.bytes.active", "the hook sees the topic name");
    h.wait();
    expect_eq(cancelled, 1, "the callback saw cancellation at its blocking point");
    expect_eq(completed, 0, "the callback never finished");
    expect_eq(static_cast<long long>(h.revoked()), 1, "the cancelled target is counted revoked");
    expect(h.failures().empty(), "revocation leaves no Failure behind");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame reached a terminal state");
  });

  // case46: a throwing byte cleanup hook settles the target failed and records the Failure,
  // while the blocking unit is still cancelled
  run_case(__func__, "case46", [] {
    shuttle::Publisher<PubMsg> pub("pub.rev.bytes.hookfail");
    weave::Event gate;
    bool entered = false;
    int cancelled = 0;
    auto sub = shuttle::subscribe_bytes(
        "pub.rev.bytes.hookfail",
        [&](const std::vector<std::byte>&, const shuttle::Meta&) {
          entered = true;
          try {
            gate.wait();
          } catch (const weave::CancelledError&) {
            ++cancelled;
            throw;
          }
        },
        [&](const std::vector<std::byte>&, const shuttle::Meta&) {
          throw std::runtime_error("byte hook blew up");
        });
    auto h = pub.publish_serial(PubMsg{4});
    while (!entered) weave::sleep(1_us);
    expect(h.revoke(), "the frame is revoked even though the byte hook throws");
    h.wait();
    expect_eq(cancelled, 1, "the unit is cancelled regardless of the byte hook");
    expect_eq(static_cast<long long>(h.failures().size()), 1, "the byte hook failure is recorded");
    expect_eq(static_cast<long long>(h.revoked()), 0,
              "a half-released target is not a clean revocation");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "the frame still terminates");
  });

  // case47: publisher and subscriber take the codec token separately, so a native value type can
  // cross the wire without a reflected message class around it
  run_case(__func__, "case47", [] {
    shuttle::Publisher<std::int32_t, shuttle::I32> pub("pub.native.int");
    std::vector<std::int32_t> got;
    auto sub = shuttle::subscribe<std::int32_t, shuttle::I32>(
        "pub.native.int", [&](const std::int32_t& v, const shuttle::Meta&) { got.push_back(v); });
    auto h = pub.publish_serial(21);
    expect(h.wait(1_ms), "native int frame completes");
    expect_eq(static_cast<long long>(got.size()), 1, "native int subscriber ran once");
    expect(!got.empty() && got[0] == 21, "native int payload survives encode/decode");
    expect_eq(static_cast<long long>(h.finished()), static_cast<long long>(h.subscriber_count()),
              "native int target finished");
  });

  report(__func__);
}

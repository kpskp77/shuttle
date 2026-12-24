// Cross-language round-trip self-checks (svdpi backend only): C++ → SV and SV → C++
// publish/subscribe interoperability.
//
// Paired with the cross-language tasks in tests/shuttle_tests.sv (forked concurrently on the SV
// side). Every case pair rendezvouses through xlang_barrier("<case>") before touching business
// topics: each side republishes a marker on its own handshake topic until the peer's arrives, so
// adding a case needs no call-list timing. A ready subscriber registers before the barrier; its
// publisher sends the ready frame only after the barrier proves both sides are registered. Cases:
//   1. case1 waits for the SV-side ready signal on "xlang.sv_ready";
//   2. case2 publishes 3 frames in order on "xlang.cpp2sv", waiting for each — completion means
//   all 3 SV-side callbacks have already finished (that is exactly the Publication completion
//   semantics);
//   3. once the SV side confirms the 3 frames, it publishes 3 frames on "xlang.sv2cpp";
//   4. the C++ side waits for and validates these 3 frames (content, type_tag, monotonic seq);
//   5. case6 covers the one shape that used to break: a *mixed* target set on a single topic — an
//   SV blocking subscriber registered first, then blocking C++ subscribers that consume time. The
//   SV callback publishes a nested frame and suspends, so the simulator runs a nested C++ frame in
//   the middle of the outer delivery; older weave builds came back from it with no current task
//   and the next blocking C++ callback threw "weave: blocking primitive outside task context"
//   (fixed by keying task identity per simulation process).
//   6. case7 covers nested message types (struct XPoint inside struct XTrack): C++ → SV decode via
//   the SV-side three-piece macros, SV → C++ decode via Codec<XTrack> recursing Codec<XPoint>.
//   7. case8 covers an inheritance chain (XHead → XMid → XChain) registered with
//   SHUTTLE_REFLECT_DERIVED: each level delegates its base subobject to the base codec, so both
//   directions exercise the delegated encoding against the SV `shuttle_base chain.
//   8. case9 covers a message type declared inside a C++ namespace, registered through a global
//   unqualified alias so its type_tag stays an SV-legal name ("XNsMsg") and matches the SV class
//   of the same name. Reflecting the qualified name would tag the frames "xlang_ns::XNsMsg",
//   which no SV class can declare.
//   9. case10 covers request/response in the *other* direction: an SV Requester calls a C++
//   serve() responder. The SV side mints its corr_id through the shared counter
//   (shuttle_c_take_corr_id_), serve() echoes it back, and the reply (published with
//   NowPolicy::skip) never reaches the blocking C++ observer on the response topic — the skip
//   shows up in its dropped().
//  10. case12 covers two blocking SV sinks in out-of-weave blocking in their callbacks at the same
//  time, with the
//   frame of the *earlier* one revoked: the revocation probe has to answer per delivery task, not
//   per process. With one current-frame pointer the first sink to resume read the second frame's
//   flag and answered a request that had already been revoked.
//
// After both sides finish their assertions, run_cpp_tests in tests/shuttle_tests.sv renders the
// verdict.
//

// Suite entry: void shuttle_tests_xlang() is called last by tests/shuttle_tests.cpp and exists only
// in the svdpi build (xmake defines SHUTTLE_TESTS_XLANG there): the SV peer registers its responder
// in the first SV case, so this suite cannot run on the systemc backend at all.
#include <cstdint>
#include <cstdio>
#include <exception>
#include <memory>
#include <shuttle/shuttle.hpp>
#include <string>
#include <vector>
#include <weave/weave.hpp>

#include "shuttle_tests_runner.hpp"

// Compiled only into the svdpi backend's test target: this file calls the SV bridge entries
// directly, which do not exist under the systemc backend (no SHUTTLE_BACKEND_* macros — backends
// are selected by directory).

using namespace weave::literals;
using shuttle_test::expect;
using shuttle_test::expect_eq;
using shuttle_test::report;
using shuttle_test::run_case;

// Handshake marker for the per-case rendezvous: one byte, no asserted fields. The SV mirror is
// class XHs in tests/shuttle_tests_runner.sv; both sides only care that a frame arrives.
struct XHs {
  std::uint8_t v = 0;
};
SHUTTLE_REFLECT(XHs, v)

// Request/response payloads for the Requester ↔ SV-responder case (the SV mirror is
// SvRqReq/SvRqResp in tests/shuttle_tests.sv; the type_tag must match the SHUTTLE_REFLECT
// names). Only domain data here: the correlation id rides in the frame header, so neither side
// needs a handshake field in its payload.
struct XRqReq {
  std::uint32_t op = 0;
};
SHUTTLE_REFLECT(XRqReq, op)

struct XRqResp {
  std::uint32_t data = 0;
};
SHUTTLE_REFLECT(XRqResp, data)

// Message type (SHUTTLE_REFLECT must be used at global scope).
// Byte-for-byte counterpart of `class XMsg` in tests/shuttle_tests.sv:
//   {>>{addr, data}} — two unsigned 32-bit values, big-endian; both tags are "XMsg".
struct XMsg {
  std::uint32_t addr = 0;
  std::uint32_t data = 0;
};
SHUTTLE_REFLECT(XMsg, addr, data)

// Message type for case11: a single-field payload whose C++ subscriber is only ever registered as
// a *wildcard* (so it never declares the topic). Used to prove that a frame the broker could not
// materialize as a C++ object (raw_ops) and that reaches a typed subscriber is a PublishError, not
// a silent drop. Mirror: class XRawMsg in tests/shuttle_tests_fixtures.sv.
struct XRawMsg {
  std::uint32_t v = 0;
};
SHUTTLE_REFLECT(XRawMsg, v)

// Nested message types for case7: a track is two points plus an id. SHUTTLE_REFLECT recurses
// per field (Codec<XTrack> delegates to Codec<XPoint> for the point fields), so the byte layout
// is fields in declaration order with the nested structs expanded inline — no length prefix. The
// SV mirror is class XPoint/XTrack in tests/shuttle_tests.sv, registered through the three-piece
// macros with `shuttle_field(origin, XPoint)`: the field's codec is the nested class itself.
struct XPoint {
  std::int32_t x = 0;
  std::int32_t y = 0;
};
SHUTTLE_REFLECT(XPoint, x, y)

struct XTrack {
  std::uint32_t id = 0;
  XPoint origin;
  XPoint dest;
};
SHUTTLE_REFLECT(XTrack, id, origin, dest)

// Inheritance chain for case8: each level lists only its own fields and delegates its base
// subobject to Codec<Base> via SHUTTLE_REFLECT_DERIVED, so the byte layout is the base encoding
// followed by the own fields (here 4 + 2 + 1 bytes). The SV mirror is class
// XHead/XMid/XChain in tests/shuttle_tests.sv, which reaches the same layout through
// `shuttle_base. The middle level carries a signed field to pin the sign convention.
struct XHead {
  std::uint32_t seq = 0;
};
struct XMid : XHead {
  std::int16_t level = 0;
};
struct XChain : XMid {
  std::uint8_t flag = 0;
};
SHUTTLE_REFLECT(XHead, seq)
SHUTTLE_REFLECT_DERIVED(XMid, XHead, level)
SHUTTLE_REFLECT_DERIVED(XChain, XMid, flag)

// Namespaced message type for case9: SHUTTLE_REFLECT can only run at global scope (it reopens
// namespace shuttle), so a type declared inside a namespace is registered through a global
// unqualified alias. The macro's first argument is also the type tag, so the alias spelling
// "XNsMsg" is what class XNsMsg in tests/shuttle_tests_fixtures.sv declares as type_tag. Had the
// qualified name been reflected, the tag would be "xlang_ns::XNsMsg" and the SV subscriber would
// never match the frame — silently, since a tag mismatch only removes it from the target set.
namespace xlang_ns {
struct XNsMsg {
  std::uint32_t code = 0;
  std::int16_t delta = 0;
};
}  // namespace xlang_ns

using XNsMsg = xlang_ns::XNsMsg;
SHUTTLE_REFLECT(XNsMsg, code, delta)

namespace {

constexpr const char* kReadyTopic = "xlang.sv_ready";      // SV → C++ ready frame
constexpr const char* kToSvTopic = "xlang.cpp2sv";         // C++ → SV
constexpr const char* kFromSvTopic = "xlang.sv2cpp";       // SV → C++
constexpr const char* kMixedTopic = "xlang.mixed.tx";      // mixed target set: SV sink + C++ subs
constexpr const char* kMixedMonTopic = "xlang.mixed.mon";  // published by the SV sink itself
constexpr const char* kMixedReadyTopic = "xlang.mixed.ready";    // SV → C++ ready frame
constexpr const char* kNestReadyTopic = "xlang.nest.ready";      // SV → C++ ready frame
constexpr const char* kNestToSvTopic = "xlang.nest.cpp2sv";      // C++ → SV, nested types
constexpr const char* kNestFromSvTopic = "xlang.nest.sv2cpp";    // SV → C++, nested types
constexpr const char* kInhReadyTopic = "xlang.inherit.ready";    // SV → C++ ready frame
constexpr const char* kInhToSvTopic = "xlang.inherit.cpp2sv";    // C++ → SV, inheritance chain
constexpr const char* kInhFromSvTopic = "xlang.inherit.sv2cpp";  // SV → C++, inheritance chain
constexpr const char* kNsReadyTopic = "xlang.ns.ready";          // SV → C++ ready frame
constexpr const char* kNsToSvTopic = "xlang.ns.cpp2sv";          // C++ → SV, namespaced C++ type
constexpr const char* kNsFromSvTopic = "xlang.ns.sv2cpp";        // SV → C++, namespaced C++ type
constexpr const char* kRqSvReadyTopic = "xlang.rqsv.ready";      // C++ → SV ready frame
constexpr const char* kRqSvReqTopic = "xlang.rqsv.req";          // SV requester → C++ responder
constexpr const char* kRqSvRespTopic = "xlang.rqsv.resp";        // C++ responder → SV requester
// Concurrent revocations (case12): two blocking SV sinks, one answer topic. The sinks differ only
// in how long they stay in out-of-weave blocking, so the earlier frame's callback resumes first,
// while the later one's delivery is still out of weave.
constexpr const char* kRevTopicA = "xlang.rev.a";            // revoked frame's topic (10ns sink)
constexpr const char* kRevTopicB = "xlang.rev.b";            // live frame's topic (50ns sink)
constexpr const char* kRevAnswerTopic = "xlang.rev.answer";  // what an unrevoked sink answers on

// Per-case rendezvous with the SV side (the mirror task is xlang_barrier in tests/
// shuttle_tests_runner.sv): register the marker subscriber on "xlang.hs.sv.<name>" first, then
// republish our mark on "xlang.hs.cpp.<name>" until the SV marker arrives, and publish one
// confirmation after seeing it. The subscriber must exist before the SV side can publish, so a
// marker is sent only after the local subscriber is registered; repeated sends cover an SV
// registration that happens after an early marker. A new cross-language case needs exactly one
// xlang_barrier("<case>") on each side. Chained cases need no barrier of their own: case2/3/4
// pair with the same SV task as case1, whose barrier already proves that task passed its
// registration point.
void xlang_barrier(const char* name) {
  weave::Event ev;
  shuttle::Subscription peer = shuttle::subscribe_bytes(
      "xlang.hs.sv." + std::string(name),
      [&ev](const std::vector<std::byte>&, const shuttle::Meta&) { ev.set(); });
  shuttle::Publisher<XHs, shuttle::Codec<XHs>> mine("xlang.hs.cpp." + std::string(name));
  bool seen = false;
  for (int i = 0; i < 2000 && !seen; ++i) {
    mine.publish_serial(XHs{1}).wait();
    for (int j = 0; j < 10 && !ev.is_set(); ++j) weave::sleep(100_us);
    seen = ev.is_set();
  }
  if (seen) mine.publish_serial(XHs{1}).wait();
  expect(seen, "xlang_barrier: the SV peer never showed up for this case");
  (void)peer;
}

// State shared across cases (subscription handles must outlive the test, so they live in a heap
// holder)
struct XlangState {
  shuttle::Subscription ready;    // SV ready frame
  shuttle::Subscription from_sv;  // SV → C++
  weave::Event ready_ev;
  std::vector<XMsg> got;
  std::vector<std::uint64_t> seqs;
  std::vector<std::string> tags;
  std::size_t ready_frames = 0;

  // case6 state: the mixed target set
  shuttle::Subscription mixed_ready;
  shuttle::Subscription mixed_victim;
  shuttle::Subscription mixed_monitor;
  weave::Event mixed_ready_ev;
  std::size_t mixed_hits = 0;      // the C++ subscriber that blocks after the SV sink ran
  std::size_t mixed_mon_hits = 0;  // receives the frame the SV sink publishes from its callback

  // case7 state: nested message types (XPoint inside XTrack)
  shuttle::Subscription nest_ready;
  shuttle::Subscription nest_from_sv;
  weave::Event nest_ready_ev;
  std::vector<XTrack> nest_got;
  std::vector<std::string> nest_tags;

  // case8 state: the inheritance chain XHead → XMid → XChain
  shuttle::Subscription inh_ready;
  shuttle::Subscription inh_from_sv;
  weave::Event inh_ready_ev;
  std::vector<XChain> inh_got;
  std::vector<std::string> inh_tags;

  // case9 state: a C++ type from a namespace, reflected through a global unqualified alias
  shuttle::Subscription ns_ready;
  shuttle::Subscription ns_from_sv;
  weave::Event ns_ready_ev;
  std::vector<XNsMsg> ns_got;
  std::vector<std::string> ns_tags;

  // case11 state: a wildcard typed subscriber that reaches a raw_ops frame
  shuttle::Subscription raw_sub;

  // case12 state: answers published by the sinks of the two concurrently out-of-weave frames
  shuttle::Subscription rev_answers;
  std::size_t rev_answer_hits = 0;
};

}  // namespace

void shuttle_tests_xlang() {
  auto st = std::make_shared<XlangState>();

  // case1: wait for the SV-side ready signal on "xlang.sv_ready". Subscribe first, then pass the
  // barrier: the SV task publishes the ready frame only after its own barrier returns, so the
  // subscriber is already registered and cannot miss it.
  run_case(__func__, "case1", [st] {
    st->ready = shuttle::subscribe_bytes(
        kReadyTopic, [st](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          ++st->ready_frames;
          // the ready frame shares the business-frame byte layout: two 32-bit values
          expect(bytes.size() == 8, "the ready frame encoded length should be 8 bytes");
          expect(meta.type_tag == "XMsg", "the ready frame type tag comes from the SV class XMsg");
          st->ready_ev.set();
        });
    xlang_barrier("case1");
    for (int i = 0; i < 200 && !st->ready_ev.is_set(); ++i) weave::sleep(100_us);
    expect(st->ready_ev.is_set(), "never saw the SV-side ready broadcast (xlang.sv_ready)");
    expect_eq(static_cast<long long>(st->ready_frames), 1, "exactly one ready frame");
  });

  // case2: C++ → SV — publish 3 frames in order, waiting for each "all SV-side callbacks finished"
  run_case(__func__, "case2", [st] {
    // subscribe first: the SV side sends back only after receiving the 3 frames, and the handle
    // must stay alive for the whole test
    st->from_sv =
        shuttle::subscribe<XMsg, shuttle::Codec<XMsg>>(kFromSvTopic, [st](const XMsg& m, const shuttle::Meta& meta) {
          st->got.push_back(m);
          st->seqs.push_back(meta.topic_seq);
          st->tags.push_back(std::string(meta.type_tag));
        });

    shuttle::Publisher<XMsg, shuttle::Codec<XMsg>> pub(kToSvTopic);
    for (std::uint32_t i = 1; i <= 3; ++i) {
      auto h = pub.publish_serial(XMsg{i, i * 0x100});
      expect_eq(static_cast<long long>(h.subscriber_count()), 1,
                "the SV side should have 1 blocking subscriber");
      h.wait();
      expect(h.done(), "the handle should be complete after the publish finishes");
      expect(h.failures().empty(), "the SV-side callbacks should not fail");
    }
    auto info = shuttle::broker::topic_info(kToSvTopic);
    expect(info.has_value(), "the topic should be registered");
    expect_eq(static_cast<long long>(info->published), 3, "3 frames published in total");
    expect_eq(static_cast<long long>(info->delivered), 3, "3 deliveries in total");
  });

  // case3: SV → C++ — validate the 3 frames sent back (content, type tag, monotonic seq)
  run_case(__func__, "case3", [st] {
    for (int i = 0; i < 200 && st->got.size() < 3; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(st->got.size()), 3, "3 frames should be received SV → C++");

    for (std::size_t i = 0; i < st->got.size(); ++i) {
      expect_eq(static_cast<long long>(st->got[i].addr), static_cast<long long>(0x51 + i),
                "the addr field is consistent across languages");
      expect_eq(static_cast<long long>(st->got[i].data), static_cast<long long>(0xA0 + i),
                "the data field is consistent across languages");
      expect(st->tags[i] == "XMsg", "type_tag is the XMsg declared on the SV side");
    }
    expect(st->seqs[0] < st->seqs[1] && st->seqs[1] < st->seqs[2],
           "the seq published from the SV side is monotonically increasing within the topic");
  });

  // case4: an SV-published frame reaches a C++ mailbox. It registers through the same nonblocking
  // delivery path as a callback subscription, so cross-language frames land in the queue unchanged.
  // The mailbox exists before the barrier; the SV task publishes a fresh ready frame after it.
  run_case(__func__, "case4", [st] {
    (void)st;
    auto box = shuttle::mailbox_bytes(kReadyTopic);
    xlang_barrier("case4");
    auto item = box.recv(1_ms);
    expect(item.has_value(), "the SV ready frame reaches a registered C++ mailbox");
    expect_eq(static_cast<long long>(item->value.size()), 8,
              "the ready frame keeps its encoded length in the mailbox");
    expect(item->meta.type_tag == "XMsg", "type_tag survives the cross-language hop");
    expect(item->meta.topic_name == kReadyTopic, "metadata identifies the SV-published topic");
  });

  // case5: cross-language request/response — a C++ Requester calls the SV responder registered by
  // case_rq_xlang in tests/shuttle_tests_requester.sv. The mailbox exists before the barrier; the
  // SV task announces readiness after the barrier, so the recv below cannot miss it.
  run_case(__func__, "case5", [] {
    auto ready = shuttle::mailbox_bytes("rq.xlang.ready");
    xlang_barrier("case5");
    expect(ready.recv(50_ms).has_value(), "the SV responder announced readiness");

    shuttle::Requester<XRqReq, XRqResp, shuttle::Codec<XRqReq>, shuttle::Codec<XRqResp>> client("rq.xlang.req", "rq.xlang.resp");
    auto call = client.send_serial(XRqReq{20});
    expect_eq(static_cast<long long>(call.publication().subscriber_count()), 1,
              "the SV responder is the only target");
    auto resps = call.wait_all(10_ms);
    expect_eq(static_cast<long long>(resps.size()), 1, "the SV responder answered");
    expect_eq(static_cast<long long>(resps.at(0).data), 41, "answer computed on the SV side");
    expect_eq(static_cast<long long>(client.stale_responses()), 0,
              "the corr_id matched the live call, nothing landed as stale");
  });

  // case6: a mixed target set — SV blocking entry first, blocking C++ subscribers after it. The SV
  // sink publishes a nested frame and suspends for one time step, so a nested C++ frame runs inside
  // the outer delivery; with the frame identity not restored the *next* C++ callback that blocks
  // fails with "weave: blocking primitive outside task context" and shows up as a subscriber
  // failure instead of a delivery.
  run_case(__func__, "case6", [st] {
    st->mixed_ready = shuttle::subscribe_bytes(
        kMixedReadyTopic,
        shuttle::nb([st](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          expect(bytes.size() == 8, "the mixed ready frame encoded length should be 8 bytes");
          expect(meta.type_tag == "XMsg", "the mixed ready frame type tag comes from XMsg");
          st->mixed_ready_ev.set();
        }));
    xlang_barrier("case6");
    for (int i = 0; i < 2000 && !st->mixed_ready_ev.is_set(); ++i) weave::sleep(100_us);
    expect(st->mixed_ready_ev.is_set(),
           "never saw the SV-side ready broadcast (xlang.mixed.ready) — the SV sink registers on "
           "the topic before it broadcasts, so the frame has an SV target ahead of the C++ ones");

    // Both C++ subscribers block. The victim is the one that used to blow up: it is served after
    // the SV entry, whose callback has already forced a nested C++ frame through the simulator.
    st->mixed_victim =
        shuttle::subscribe<XMsg, shuttle::Codec<XMsg>>(kMixedTopic, [st](const XMsg&, const shuttle::Meta&) {
          ++st->mixed_hits;
          weave::sleep(1_us);
        });
    st->mixed_monitor =
        shuttle::subscribe<XMsg, shuttle::Codec<XMsg>>(kMixedMonTopic, [st](const XMsg&, const shuttle::Meta&) {
          ++st->mixed_mon_hits;
          weave::sleep(1_us);
        });

    shuttle::Publisher<XMsg, shuttle::Codec<XMsg>> pub(kMixedTopic);
    auto h = pub.publish_serial(XMsg{0xA1, 0xB2});
    h.wait();
    for (const auto& f : h.failures()) {
      std::string why = "unknown";
      try {
        std::rethrow_exception(f.error);
      } catch (const std::exception& e) {
        why = e.what();
      } catch (...) {
      }
      std::printf("[xlang] mixed subscriber failed: %s: %s\n", f.subscriber.c_str(), why.c_str());
    }
    expect_eq(static_cast<long long>(h.subscriber_count()), 2,
              "the mixed frame goes to the SV sink and the C++ subscriber");
    expect(h.done(), "the mixed publication should reach its terminal state");
    expect(
        h.failures().empty(),
        "no subscriber may fail when the SV entry runs ahead of the C++ ones (task identity must "
        "survive the nested frame)");
    expect_eq(static_cast<long long>(st->mixed_hits), 1, "the C++ subscriber blocks and completes");
    expect_eq(static_cast<long long>(st->mixed_mon_hits), 1,
              "the frame published from inside the SV callback reaches a C++ subscriber");

    // The SV sink must have been served first; that ordering is what the case is about.
    auto info = shuttle::broker::topic_info(kMixedTopic);
    expect(info.has_value(), "the mixed topic should be registered");
    expect_eq(static_cast<long long>(info->delivered), 2, "both targets were served");
  });

  // case7: nested message types — a struct containing two structs of another reflected type,
  // crossing the language boundary in both directions. The C++ frame is decoded by the SV-side
  // XTrack class (whose `shuttle_field(origin, XPoint)` entries delegate to XPoint's generated
  // codec); the SV response is decoded here by Codec<XTrack> recursing Codec<XPoint>. Handshake:
  // the ready subscriber registers before the barrier and the SV side announces readiness after
  // its own passes, so the C++ publish below always has its target. Negative coordinates check
  // two's-complement decoding on
  // both sides; the ready frame's 20-byte encoded length checks the inline nested layout
  // (u32 id + 2 x (i32 x + i32 y), no length prefix).
  run_case(__func__, "case7", [st] {
    st->nest_ready = shuttle::subscribe_bytes(
        kNestReadyTopic, [st](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          expect(bytes.size() == 20, "the nested ready frame encoded length should be 20 bytes");
          expect(meta.type_tag == "XTrack",
                 "the nested ready frame type tag comes from the SV class XTrack");
          st->nest_ready_ev.set();
        });
    xlang_barrier("case7");
    for (int i = 0; i < 2000 && !st->nest_ready_ev.is_set(); ++i) weave::sleep(100_us);
    expect(st->nest_ready_ev.is_set(), "never saw the SV-side ready broadcast (xlang.nest.ready)");

    st->nest_from_sv = shuttle::subscribe<XTrack, shuttle::Codec<XTrack>>(
        kNestFromSvTopic, [st](const XTrack& t, const shuttle::Meta& meta) {
          st->nest_got.push_back(t);
          st->nest_tags.push_back(std::string(meta.type_tag));
        });

    shuttle::Publisher<XTrack, shuttle::Codec<XTrack>> pub(kNestToSvTopic);
    XTrack out;
    out.id = 0xC0FFEE01u;
    out.origin = XPoint{-100, 200};
    out.dest = XPoint{300, -400};
    auto h = pub.publish_serial(out);
    expect_eq(static_cast<long long>(h.subscriber_count()), 1,
              "the SV side should have 1 blocking subscriber");
    h.wait();
    expect(h.done() && h.failures().empty(), "the SV-side nested decode should not fail");

    for (int i = 0; i < 200 && st->nest_got.size() < 1; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(st->nest_got.size()), 1,
              "one nested frame should come back SV → C++");
    if (!st->nest_got.empty()) {
      const XTrack& t = st->nest_got[0];
      expect_eq(static_cast<long long>(t.id), 2, "the id field decoded from the SV publish");
      expect_eq(static_cast<long long>(t.origin.x), 1, "origin.x from the SV publish");
      expect_eq(static_cast<long long>(t.origin.y), -2, "origin.y negative from the SV publish");
      expect_eq(static_cast<long long>(t.dest.x), -3, "dest.x negative from the SV publish");
      expect_eq(static_cast<long long>(t.dest.y), 4, "dest.y from the SV publish");
      expect(st->nest_tags[0] == "XTrack", "type_tag is the XTrack declared on the SV side");
    }
  });

  // case8: inheritance chain — each level delegates its base subobject to the base codec
  run_case(__func__, "case8", [st] {
    st->inh_ready = shuttle::subscribe_bytes(
        kInhReadyTopic, [st](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          expect(bytes.size() == 7,
                 "the chain ready frame encoded length should be 4 + 2 + 1 bytes");
          expect(meta.type_tag == "XChain",
                 "the chain ready frame type tag comes from the SV class XChain");
          st->inh_ready_ev.set();
        });
    xlang_barrier("case8");
    for (int i = 0; i < 2000 && !st->inh_ready_ev.is_set(); ++i) weave::sleep(100_us);
    expect(st->inh_ready_ev.is_set(),
           "never saw the SV-side ready broadcast (xlang.inherit.ready)");

    st->inh_from_sv = shuttle::subscribe<XChain, shuttle::Codec<XChain>>(
        kInhFromSvTopic, [st](const XChain& c, const shuttle::Meta& meta) {
          st->inh_got.push_back(c);
          st->inh_tags.push_back(std::string(meta.type_tag));
        });

    shuttle::Publisher<XChain, shuttle::Codec<XChain>> pub(kInhToSvTopic);
    XChain out;
    out.seq = 0xC0FFEE02u;
    out.level = -7;
    out.flag = 0x5A;
    auto h = pub.publish_serial(out);
    expect_eq(static_cast<long long>(h.subscriber_count()), 1,
              "the SV side should have 1 blocking subscriber");
    h.wait();
    expect(h.done() && h.failures().empty(), "the SV-side chain decode should not fail");

    for (int i = 0; i < 200 && st->inh_got.size() < 1; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(st->inh_got.size()), 1,
              "one chain frame should come back SV → C++");
    if (!st->inh_got.empty()) {
      const XChain& c = st->inh_got[0];
      expect_eq(static_cast<long long>(c.seq), 2, "the base field decoded from the SV publish");
      expect_eq(static_cast<long long>(c.level), -3,
                "the middle field, negative, from the SV publish");
      expect_eq(static_cast<long long>(c.flag), 0xA5, "the own field from the SV publish");
      expect(st->inh_tags[0] == "XChain", "type_tag is the XChain declared on the SV side");
    }
  });

  // case9: a message type declared inside a C++ namespace, matched against the SV class of the
  // same unqualified name through a global alias. The handshake mirrors case7/case8: the ready
  // subscriber registers before the barrier and the SV side announces readiness after its own
  // passes; the C++ frame must reach it
  // tagged "XNsMsg" (the alias spelling — not "xlang_ns::XNsMsg"), and the SV reply must decode
  // back here under the same tag. The ready frame's 6-byte encoded length pins u32 + i16 with no
  // padding, and the negative delta checks the signed field across the DPI.
  run_case(__func__, "case9", [st] {
    st->ns_ready = shuttle::subscribe_bytes(
        kNsReadyTopic, [st](const std::vector<std::byte>& bytes, const shuttle::Meta& meta) {
          expect(bytes.size() == 6, "the namespaced ready frame encoded length should be 6 bytes");
          expect(meta.type_tag == "XNsMsg",
                 "the namespaced ready tag is the unqualified alias spelling");
          st->ns_ready_ev.set();
        });
    xlang_barrier("case9");
    for (int i = 0; i < 2000 && !st->ns_ready_ev.is_set(); ++i) weave::sleep(100_us);
    expect(st->ns_ready_ev.is_set(), "never saw the SV-side ready broadcast (xlang.ns.ready)");

    st->ns_from_sv = shuttle::subscribe<XNsMsg, shuttle::Codec<XNsMsg>>(kNsFromSvTopic,
                                                [st](const XNsMsg& m, const shuttle::Meta& meta) {
                                                  st->ns_got.push_back(m);
                                                  st->ns_tags.push_back(std::string(meta.type_tag));
                                                });

    shuttle::Publisher<XNsMsg, shuttle::Codec<XNsMsg>> pub(kNsToSvTopic);
    XNsMsg out;
    out.code = 0xC0FFEE03u;
    out.delta = -9;
    auto h = pub.publish_serial(out);
    expect_eq(static_cast<long long>(h.subscriber_count()), 1,
              "the SV side should have 1 blocking subscriber");
    h.wait();
    expect(h.done() && h.failures().empty(), "the SV-side namespaced decode should not fail");

    for (int i = 0; i < 200 && st->ns_got.size() < 1; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(st->ns_got.size()), 1,
              "one namespaced frame should come back SV → C++");
    if (!st->ns_got.empty()) {
      const XNsMsg& m = st->ns_got[0];
      expect_eq(static_cast<long long>(m.code), 7, "the code field decoded from the SV publish");
      expect_eq(static_cast<long long>(m.delta), -11, "the signed field from the SV publish");
      expect(st->ns_tags[0] == "XNsMsg",
             "the reply carries the alias tag, so it matched the reflected namespace type");
    }
  });

  // case10: request/response the other way — an SV Requester calls this C++ serve() responder. The
  // SV side allocates its corr_id through shuttle_c_take_corr_id_ (one counter for both languages),
  // serve() copies meta.corr_id into the answer, and the SV reply table matches it. The second
  // assertion covers the response-channel delivery rule on the same exchange: a blocking C++
  // observer on the response topic registers like anywhere else, but the reply (published with
  // NowPolicy::skip) never reaches it — the skip shows up in its dropped().
  run_case(__func__, "case10", [] {
    auto hits = std::make_shared<std::size_t>(0);
    auto server = shuttle::serve<XRqReq, XRqResp, shuttle::Codec<XRqReq>, shuttle::Codec<XRqResp>>(
        kRqSvReqTopic, kRqSvRespTopic,
        shuttle::nb([hits](const XRqReq& req, const shuttle::Meta& meta) {
          ++*hits;
          expect(meta.corr_id != 0, "the SV requester's corr_id crossed the DPI");
          return XRqResp{req.op * 2};
        }));
    (void)server;

    // A blocking C++ observer on the response topic: legal to register, never a reply target.
    std::size_t blocking_seen = 0;
    auto blocking = shuttle::subscribe<XRqResp, shuttle::Codec<XRqResp>>(
        kRqSvRespTopic,
        [&blocking_seen](const XRqResp&, const shuttle::Meta&) { ++blocking_seen; });

    // Rendezvous only after the responder and the observer exist: the SV side sends its request
    // as soon as both sides pass the barrier, so a publish-before-register would race the request.
    xlang_barrier("case10");

    // Announce readiness only once the responder exists and the barrier has passed: the SV side
    // created its ready mailbox before the barrier and sends its request once it sees this frame.
    shuttle::Publisher<XMsg, shuttle::Codec<XMsg>> ready(kRqSvReadyTopic);
    auto h = ready.publish_now(XMsg{0x9, 0});
    expect(h.done(), "the ready broadcast completed");

    for (int i = 0; i < 2000 && *hits == 0; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(*hits), 1,
              "the SV requester's request reached the C++ responder");
    expect_eq(static_cast<long long>(blocking_seen), 0,
              "the blocking observer never saw the SV requester's reply");
    expect_eq(static_cast<long long>(blocking.dropped()), 1,
              "the skipped reply is counted in its dropped()");
  });

  // case11: a raw frame (the SV side published on "xlang.raw.tx" before any C++ typed subscriber
  // existed, so the broker bound the topic as a raw byte stream) that reaches a typed subscriber is
  // a PublishError — not a silent drop and not a garbage delivery. The wildcard typed subscriber
  // never declares the topic (only literal subscriptions do), so the binding stays raw_ops even
  // though the subscriber's type matches the frame's tag.
  run_case(__func__, "case11", [st] {
    // Rendezvous after the SV side published its first frame (no C++ typed sub yet).
    xlang_barrier("case11_bind");

    auto hits = std::make_shared<std::size_t>(0);
    st->raw_sub = shuttle::subscribe<XRawMsg, shuttle::Codec<XRawMsg>>(
        "xlang.raw.>", shuttle::nb([hits](const XRawMsg&, const shuttle::Meta&) { ++*hits; }));

    // Rendezvous: the SV side now publishes its second frame, which hits this typed subscriber.
    xlang_barrier("case11_pub");

    for (int i = 0; i < 2000 && st->raw_sub.dropped() == 0; ++i) weave::sleep(100_us);
    expect_eq(static_cast<long long>(*hits), 0,
              "the typed callback never ran (the frame was never materialized)");
    expect_eq(static_cast<long long>(st->raw_sub.dropped()), 1,
              "the raw frame hitting a typed subscriber is a delivery failure");
    auto info = shuttle::broker::topic_info("xlang.raw.tx");
    expect(info.has_value(), "the topic is registered");
    expect_eq(static_cast<long long>(info->failed), 1, "the failure is counted at the topic level");
  });

  // case12: two blocking SV sinks are in out-of-weave blocking at the same time and the frame of
  // the *earlier* entry is revoked. The revocation flag is per delivery task, not per process: with
  // one current-frame pointer the callback that resumed first read the other frame's flag (both
  // resume orders are legal — here the earlier frame resumes first because it is out of weave for
  // 10ns while the later one is out of weave for 50ns), so the revoked frame's sink answered and
  // the live one might not.
  run_case(__func__, "case12", [st] {
    xlang_barrier("case12");
    st->rev_answers = shuttle::subscribe_bytes(
        kRevAnswerTopic, shuttle::nb([st](const std::vector<std::byte>&, const shuttle::Meta&) {
          ++st->rev_answer_hits;
        }));

    shuttle::Publisher<XMsg, shuttle::Codec<XMsg>> pub_a(kRevTopicA);
    shuttle::Publisher<XMsg, shuttle::Codec<XMsg>> pub_b(kRevTopicB);
    auto ha = pub_a.publish_serial(XMsg{0xA0, 0x01});
    auto hb = pub_b.publish_serial(XMsg{0xB0, 0x02});
    expect_eq(static_cast<long long>(ha.subscriber_count()), 1, "sink A is the only target");
    expect_eq(static_cast<long long>(hb.subscriber_count()), 1, "sink B is the only target");

    // Both deliveries start at the next blocking point and enter out-of-weave blocking in their SV
    // delay; this task wakes 1ns later, while both are still out of weave.
    weave::sleep(1_ns);
    expect(ha.revoke(), "the first frame is still in flight and moves into revoking");
    expect(!hb.revoke_requested(), "the second frame is not touched");

    ha.wait();
    hb.wait();

    expect_eq(static_cast<long long>(ha.revoked()), 1, "the revoked target settles revoked");
    expect(ha.done(), "the revoked frame still completes");
    expect_eq(static_cast<long long>(hb.revoked()), 0, "the live frame is not revoked");
    expect_eq(static_cast<long long>(hb.finished()), 1, "the live frame's target finished");
    expect(hb.failures().empty(), "the live frame's sink did not fail");
    expect_eq(static_cast<long long>(st->rev_answer_hits), 1,
              "only the live frame's sink answers: the revoked callback must read its own flag");
  });

  report(__func__);
}

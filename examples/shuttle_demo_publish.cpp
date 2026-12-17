// Publish demo: subscriptions with both callback capabilities, all four publish flavors,
// retained, wildcards, introspection and multi-publisher.
//
// Subject file of the C++ half of the uart demo (the SV mirror is
// examples/shuttle_demo_<subject>.sv): exposes void shuttle_demo_<subject>(), called in
// order by examples/shuttle_demo.cpp. Independent of the other subjects; see
// examples/shuttle_demo_msgs.hpp for the message types.

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

#include "shuttle_demo_msgs.hpp"

using namespace weave::literals;

void shuttle_demo_publish() {
  // ── Subscription: both callback capabilities ─────────────────────────
  // Blocking capability (delivered by `serial`/`ordered`/`unordered`): the callback runs
  // in a broker background simulation process and may consume simulation time.
  auto async_mon =
      shuttle::subscribe<UartTx>("uart0.tx", [](const UartTx& tx, const shuttle::Meta& m) {
        std::printf("[async] seq=%llu addr=0x%08x data=0x%08x\n",
                    static_cast<unsigned long long>(m.topic_seq), tx.addr, tx.data);
        weave::sleep(10_ns);  // blocking-capability callback: waiting is allowed
      });

  // Nonblocking capability (delivered by `publish_now`): the callback runs
  // synchronously inside the publisher's process and must not block by contract
  // (nb() is a capability declaration that cannot be enforced at compile time;
  // see the notes in types.hpp).
  UartTx last{};
  auto sync_mon = shuttle::subscribe<UartTx>(
      "uart0.tx", shuttle::nb([&](const UartTx& tx, const shuttle::Meta&) { last = tx; }));

  // The Publisher constructor performs the topic's type binding; a conflicting
  // binding throws TypeMismatchError.
  shuttle::Publisher<UartTx> pub("uart0.tx");

  // ── `publish_now`: synchronous callbacks; the publisher never suspends ──
  // Delivers to sync_mon; async_mon's registration entry is blocking and is
  // handled per NowPolicy: the default is defer (hand to the background serial
  // chain); here we demo skip (skip and count).
  pub.publish_now(UartTx{0x10, 0xA5}, shuttle::NowPolicy::skip);
  if (last.addr != 0x10 || last.data != 0xA5)
    throw std::logic_error("shuttle_demo_publish: publish_now did not deliver synchronously");

  // ── `publish_serial`: background single-chain, in-order callbacks ──────
  // Locks in the subscriber set and the message snapshot at the call and
  // returns immediately; FIFO per topic.
  auto h2 = pub.publish_serial(UartTx{0x11, 0x5A});
  h2.result();  // wait until all subscriber callbacks finish; rethrows the first failure

  // ── `publish_ordered`: background, one process per subscriber ───────
  // Each subscriber's own frames stay FIFO; subscribers run independently.
  auto h3 = pub.publish_ordered(UartTx{0x12, 0x3C});
  h3.wait();
  if (!h3.done() || h3.subscriber_count() == 0)
    throw std::logic_error("shuttle_demo_publish: publish_ordered completion state abnormal");
  for (const auto& f : h3.failures())  // inspect the failure details (empty in this demo)
    std::printf("[warn] subscriber %s failed\n", f.subscriber.c_str());

  // ── `publish_unordered`: one independent task per target, no chain ────
  auto h4 = pub.publish_unordered(UartTx{0x14, 0x4A});
  h4.wait();
  if (!h4.done() || h4.subscriber_count() == 0)
    throw std::logic_error("shuttle_demo_publish: publish_unordered completion state abnormal");

  // ── retained (latched): a new subscriber immediately receives the latest frame ──
  pub.set_retained(true);
  pub.publish_now(UartTx{0x13, 0xC3}, shuttle::NowPolicy::skip);
  bool got_retained = false;
  auto late_joiner = shuttle::subscribe<UartTx>(
      "uart0.tx", shuttle::nb([&](const UartTx& tx, const shuttle::Meta&) {
        got_retained =
            (tx.addr == 0x13);  // the retained frame arrives synchronously at subscribe time
      }));
  if (!got_retained) throw std::logic_error("shuttle_demo_publish: retained frame not delivered");

  // ── Wildcards + raw-byte subscription ──────────────────────────────────
  // "uart0.>" matches any number of further levels; byte subscriptions are for
  // debugging / pass-through, or for consuming messages published from SV.
  auto raw_tap = shuttle::subscribe_bytes(
      "uart0.>", [](const std::vector<std::byte>& bytes, const shuttle::Meta& m) {
        // Meta strings are views, not necessarily NUL-terminated: materialize before c_str().
        const std::string name{m.topic_name};
        std::printf("[raw] topic=%s payload=%zu bytes\n", name.c_str(), bytes.size());
      });
  pub.publish_now(UartTx{0x14, 0x44}, shuttle::NowPolicy::skip);

  // ── Introspection: read-only snapshots, off the delivery path ─────────
  if (auto info = shuttle::broker::topic_info("uart0.tx")) {
    std::printf("[broker] topic=%s type=%s subs=%zu published=%llu delivered=%llu\n",
                info->name.c_str(), info->type_tag.c_str(), info->subscriber_count,
                static_cast<unsigned long long>(info->published),
                static_cast<unsigned long long>(info->delivered));
    if (info->type_tag != "UartTx")
      throw std::logic_error("shuttle_demo_publish: type tag does not match SHUTTLE_REFLECT");
  }

  // ── One-to-many: multiple Publisher instances on one topic deliver to the same subscribers ──
  // Multiple Publishers are legal and common when the types agree (identical type
  // tags): several driver components each instantiate a Publisher for the same
  // topic; every subscriber independently receives every frame from every Publisher.
  shuttle::Publisher<UartTx> other_pub("uart0.tx");
  other_pub.publish_now(UartTx{0x15, 0x55}, shuttle::NowPolicy::skip);
  if (last.addr != 0x15)
    throw std::logic_error("shuttle_demo_publish: multi-publisher did not deliver");

  // ── Meta::stamp, capability(), the publication counters, and the topic list ──
  // Isolated on a fresh topic so the counts stay deterministic.
  {
    weave::time_point seen_time{};
    auto blk = shuttle::subscribe<UartTx>("meta.probe", [](const UartTx&, const shuttle::Meta&) {});
    auto nb_sub = shuttle::subscribe<UartTx>(
        "meta.probe",
        shuttle::nb([&](const UartTx&, const shuttle::Meta& m) { seen_time = m.stamp; }));
    if (blk.capability() != shuttle::Capability::blocking ||
        nb_sub.capability() != shuttle::Capability::nonblocking)
      throw std::logic_error("shuttle_demo_publish: capability() must report the registered entry");

    shuttle::Publisher<UartTx> mpub("meta.probe");
    const weave::time_point t0 = weave::now();
    mpub.publish_now(UartTx{0x30, 0x03}, shuttle::NowPolicy::skip);
    // publish_now never suspends, so stamp equals the instant the frame was recorded.
    if (seen_time != t0)
      throw std::logic_error("shuttle_demo_publish: stamp must equal the publish instant");

    // finished() counts every terminal target; defer hands the blocking entry to the background
    // chain, skip counts it in skipped() instead of delivering it.
    auto hd = mpub.publish_now(UartTx{0x31, 0x13}, shuttle::NowPolicy::defer);
    if (hd.deferred() != 1)
      throw std::logic_error("shuttle_demo_publish: defer must hand exactly one blocking target");
    hd.wait();
    if (hd.finished() != 2 || hd.skipped() != 0)
      throw std::logic_error("shuttle_demo_publish: finished() must cover both targets");

    auto hs = mpub.publish_now(UartTx{0x32, 0x23}, shuttle::NowPolicy::skip);
    hs.wait();
    if (hs.skipped() != 1 || hs.finished() != 1)
      throw std::logic_error("shuttle_demo_publish: skip must count the blocking target");

    // The read-only topic list includes every topic with a declared type binding.
    auto names = shuttle::broker::topics();
    if (std::find(names.begin(), names.end(), "meta.probe") == names.end())
      throw std::logic_error("shuttle_demo_publish: topics() must list the new topic");
    std::printf("[broker] topics() lists %zu topic(s)\n", names.size());
  }

  // ── Unsubscribe: handles have shared semantics — the last destruction
  // unsubscribes automatically; explicit unsubscribe() also works.
  async_mon.unsubscribe();
  // sync_mon / late_joiner / raw_tap unsubscribe automatically at scope exit
}

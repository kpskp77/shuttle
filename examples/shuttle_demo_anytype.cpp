// Type-agnostic subscription demo: the target set is name ∩ type, and the type half is a filter
// only when the registration names one.
//
//   · subscribe_bytes(...)      — no type filter: every frame under the pattern is a target,
//                                 whatever its tag, and the callback receives the encoded bytes;
//   · subscribe<T>(...)         — exactly one tag: frames of other types under the same pattern
//                                 are not targets at all (not skipped, not dropped — never
//                                 counted);
//   · Meta::type_tag            — what the type-agnostic callback switches on, since the broker
//                                 decodes names but never payloads.
//
// This is the C++ half of SV's `"*"`: the same empty internal filter, reachable only through the
// byte verbs. There is no "publish without a type" — a publisher always names one — so matching
// several types means one pattern spanning several topics.
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_anytype.sv):
// exposes void shuttle_demo_anytype(), called in order by examples/shuttle_demo.cpp.

#include <cstddef>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

#include "shuttle_demo_msgs.hpp"

void shuttle_demo_anytype() {
  // ── One registration, two message types ──────────────────────────────
  // The pattern decides the names; a byte subscriber adds no type condition, so both frames below
  // are targets of this single registration.
  std::vector<std::string> tags;
  std::size_t bytes = 0;
  auto any = shuttle::subscribe_bytes("any.v.*",
                                      [&](const std::vector<std::byte>& p, const shuttle::Meta& m) {
                                        tags.emplace_back(m.type_tag);
                                        bytes += p.size();
                                      });

  // The contrast: a typed registration on the same pattern is a target of exactly one tag.
  int tx_frames = 0;
  auto tx_only = shuttle::subscribe<UartTx, shuttle::Codec<UartTx>>(
      "any.v.*", [&](const UartTx&, const shuttle::Meta&) { ++tx_frames; });

  // ── Two types on two topics ──────────────────────────────────────────
  // One topic binds one type (`Publisher<T>` binds it at construction), so "any type" is
  // exercised across the pattern, not on one name.
  shuttle::Publisher<UartTx, shuttle::Codec<UartTx>> tx_pub("any.v.tx");
  shuttle::Publisher<UartBurst, shuttle::Codec<UartBurst>> burst_pub("any.v.burst");

  tx_pub.publish_serial(UartTx{0x11, 0x5a}).wait();
  burst_pub.publish_serial(UartBurst{2, UartTx{0x21, 0x01}, UartTx{0x22, 0x02}}).wait();

  // ── Assertions ───────────────────────────────────────────────────────
  // Order is fixed here: two different topics, each waited to completion in turn.
  if (tags.size() != 2)
    throw std::logic_error("anytype: the type-agnostic subscriber must see both frames");
  if (tags[0] != "UartTx" || tags[1] != "UartBurst")
    throw std::logic_error("anytype: Meta::type_tag must name the frame's own type");
  // UartTx = 8 bytes; UartBurst = count(1) + first(8) + last(8) = 17 bytes.
  constexpr std::size_t kPayloadBytes = 8 + 17;
  if (bytes != kPayloadBytes)
    throw std::logic_error("anytype: a byte subscriber must receive the encoded payload unchanged");
  if (tx_frames != 1)
    throw std::logic_error("anytype: a typed subscriber must not receive the other type");

  std::printf("[anytype] wildcard saw 2 frame(s): %s, %s (%zu bytes); typed UartTx saw %d\n",
              tags[0].c_str(), tags[1].c_str(), bytes, tx_frames);
}

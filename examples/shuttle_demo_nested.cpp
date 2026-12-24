// Nested message demo: a message that carries two messages of another reflected type.
//
// Subject file of the C++ half of the uart demo (the SV mirror is
// examples/shuttle_demo_<subject>.sv): exposes void shuttle_demo_<subject>(), called in
// order by examples/shuttle_demo.cpp. Independent of the other subjects; see
// examples/shuttle_demo_msgs.hpp for the message types.

#include <shuttle/shuttle.hpp>
#include <stdexcept>

#include "shuttle_demo_msgs.hpp"

using namespace weave::literals;

void shuttle_demo_nested() {
  // ── Nested message types: a message containing two messages of another reflected type ──
  // The SV demo republishes a ready frame on "uart0.burst.ready" after it subscribes; waiting
  // for it (bounded — on the systemc backend nobody answers and the local subscriber below is
  // the only target) ensures the SV subscriber exists before the burst is published. The
  // assertions run silently — a wrong nested field throws, matching this demo's "assertion by
  // exception" style.
  UartBurst burst_last{};
  auto burst_sub = shuttle::subscribe<UartBurst, shuttle::Codec<UartBurst>>(
      "uart0.burst", [&burst_last](const UartBurst& b, const shuttle::Meta&) { burst_last = b; });
  auto armed = shuttle::mailbox<UartTx, shuttle::Codec<UartTx>>("uart0.burst.ready");
  (void)armed.recv(50_ms);
  shuttle::Publisher<UartBurst, shuttle::Codec<UartBurst>> burst_pub("uart0.burst");
  burst_pub.publish_serial(UartBurst{2, UartTx{0x21, 0xAA}, UartTx{0x22, 0xBB}}).wait();
  if (burst_last.count != 2 || burst_last.first.addr != 0x21 || burst_last.first.data != 0xAA ||
      burst_last.last.addr != 0x22 || burst_last.last.data != 0xBB)
    throw std::logic_error("shuttle_demo_nested: nested message round trip failed");
}

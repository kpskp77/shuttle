// Failure paths: the framework's exceptions are ordinary C++ exceptions.
//
// Invalid topic / pattern syntax, type-binding conflicts, an unencodable type
// reaching a byte target, truncated bytes, and a rejected synchronous delivery
// each have a concrete exception type. Catch the specific type; the message
// stays available through what().
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_failures.sv):
// exposes void shuttle_demo_failures().

#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <vector>
#include <weave/weave.hpp>

using namespace weave::literals;

struct FailureMsg {
  std::uint32_t value = 0;
};
SHUTTLE_REFLECT(FailureMsg, value)

struct OtherMsg {
  std::uint32_t value = 0;
};
SHUTTLE_REFLECT(OtherMsg, value)

// Deliberately has no reflection and no Codec specialization: typed C++ delivery
// works, but a byte / SV target cannot encode it.
struct NoCodec {
  std::uint32_t value = 0;
};

void shuttle_demo_failures() {
  // ── TopicPatternError: wildcard in a name, malformed subscription pattern ──
  bool threw = false;
  try {
    shuttle::Publisher<FailureMsg> bad("fail.bad.*");
    (void)bad;
  } catch (const shuttle::TopicPatternError&) {
    threw = true;
  }
  if (!threw) throw std::logic_error("shuttle_demo_failures: publish name wildcard must throw");

  threw = false;
  try {
    auto bad =
        shuttle::subscribe<FailureMsg>("fail..bad", [](const FailureMsg&, const shuttle::Meta&) {});
    (void)bad;
  } catch (const shuttle::TopicPatternError&) {
    threw = true;
  }
  if (!threw) throw std::logic_error("shuttle_demo_failures: malformed pattern must throw");

  // ── TypeMismatchError: one topic binds one type tag ─────────────────────
  shuttle::Publisher<FailureMsg> bound("fail.bind");
  threw = false;
  try {
    shuttle::Publisher<OtherMsg> conflict("fail.bind");
    (void)conflict;
  } catch (const shuttle::TypeMismatchError&) {
    threw = true;
  }
  if (!threw) throw std::logic_error("shuttle_demo_failures: conflicting type binding must throw");

  // ── Unencodable type: typed delivery works, byte target records PublishError ──
  int typed_count = 0;
  auto typed = shuttle::subscribe<NoCodec, shuttle::Codec<NoCodec>>(
      "fail.unenc", [&](const NoCodec&, const shuttle::Meta&) { ++typed_count; });
  int raw_count = 0;
  auto raw = shuttle::subscribe_bytes(
      "fail.unenc", [&](const std::vector<std::byte>&, const shuttle::Meta&) { ++raw_count; });

  shuttle::Publisher<NoCodec> npub("fail.unenc");
  auto failed = npub.publish_serial(NoCodec{5});
  failed.wait();
  bool saw_publish_error = false;
  for (const auto& f : failed.failures()) {
    if (!f.error) continue;
    try {
      std::rethrow_exception(f.error);
    } catch (const shuttle::PublishError&) {
      saw_publish_error = true;
    } catch (...) {
    }
  }
  if (typed_count != 1 || raw_count != 0 || !saw_publish_error)
    throw std::logic_error("shuttle_demo_failures: unencodable byte target must fail loudly");

  // ── DecodeError: reading past the end of a byte stream ──────────────────
  std::vector<std::byte> short_bytes{std::byte{0x01}};
  shuttle::Reader short_reader(short_bytes);
  threw = false;
  try {
    (void)short_reader.u32();
  } catch (const shuttle::DecodeError&) {
    threw = true;
  }
  if (!threw)
    throw std::logic_error("shuttle_demo_failures: truncated read must throw DecodeError");

  // ── CapabilityError: publish_now(reject) with a blocking target ─────────
  auto blocking = shuttle::subscribe<FailureMsg>(
      "fail.now", [](const FailureMsg&, const shuttle::Meta&) { weave::sleep(1_us); });
  shuttle::Publisher<FailureMsg> now_pub("fail.now");
  threw = false;
  try {
    now_pub.publish_now(FailureMsg{1}, shuttle::NowPolicy::reject);
  } catch (const shuttle::CapabilityError&) {
    threw = true;
  }
  if (!threw) throw std::logic_error("shuttle_demo_failures: reject must throw CapabilityError");
  (void)typed;
  (void)raw;
  std::printf(
      "[failures] caught TopicPatternError, TypeMismatchError, PublishError, DecodeError, "
      "CapabilityError\n");
}

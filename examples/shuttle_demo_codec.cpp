// Codecs and type tags: select a whole-object codec, replace a field codec,
// and give a non-reflected type a portable type tag.
//
// Codec<T> is the byte layout; TypeTag<T> is the logical identity carried in
// meta. The codec never changes the tag, and a whole-object codec is selected
// as the C parameter of Publisher / subscribe / mailbox.
//
// Subject file of the C++ half of the uart demo (SV mirror: examples/shuttle_demo_codec.sv):
// exposes void shuttle_demo_codec().

#include <array>
#include <cstdint>
#include <cstdio>
#include <shuttle/shuttle.hpp>
#include <stdexcept>
#include <string>
#include <vector>

struct FramedPayload {
  std::uint16_t id = 0;
  std::uint8_t data = 0;
};

// A non-reflected type needs an explicit portable tag to cross the language
// boundary; the default TypeTag would be the compiler-dependent typeid spelling.
template <>
struct shuttle::TypeTag<FramedPayload> {
  static std::string get() { return "FramedPayload"; }
};

// Whole-object codec: one framing byte followed by the two fields.
struct FramedCodec {
  static constexpr bool available = true;

  static void encode(shuttle::Writer& w, const FramedPayload& obj) {
    w.u8(0xA5);
    shuttle::Codec<std::uint16_t>::encode(w, obj.id);
    shuttle::Codec<std::uint8_t>::encode(w, obj.data);
  }

  static FramedPayload decode(shuttle::Reader& r) {
    if (r.u8() != 0xA5) throw shuttle::DecodeError("shuttle: bad FramedCodec prefix");
    FramedPayload obj{};
    obj.id = shuttle::Codec<std::uint16_t>::decode(r);
    obj.data = shuttle::Codec<std::uint8_t>::decode(r);
    return obj;
  }
};

// Field codec: XOR one byte on the wire without changing the reflected layout.
struct Xor8Field {
  static constexpr bool available = true;

  static void encode(shuttle::Writer& w, std::uint8_t v) {
    shuttle::Codec<std::uint8_t>::encode(w, static_cast<std::uint8_t>(v ^ 0x5Au));
  }

  static std::uint8_t decode(shuttle::Reader& r) {
    return static_cast<std::uint8_t>(shuttle::Codec<std::uint8_t>::decode(r) ^ 0x5Au);
  }
};

enum class CodecMode : std::uint8_t { idle = 1, run = 2 };

struct CodecHeader {
  std::uint16_t id = 0;
};
SHUTTLE_REFLECT(CodecHeader, id)

struct CodecPacket : CodecHeader {
  CodecMode mode = CodecMode::idle;
  std::vector<std::uint16_t> samples;
  std::array<std::uint8_t, 2> pair{};
  std::uint8_t tag = 0;
};
SHUTTLE_REFLECT_BEGIN(CodecPacket)
SHUTTLE_BASE(CodecHeader)
SHUTTLE_FIELD(mode)
SHUTTLE_FIELD(samples)
SHUTTLE_FIELD(pair)
SHUTTLE_FIELD_AS(tag, Xor8Field)
SHUTTLE_REFLECT_END

void shuttle_demo_codec() {
  // ── Reflected fields: inheritance, enum, vector, array and a field codec ──
  static_assert(shuttle::has_codec_v<CodecPacket>);
  if (shuttle::type_tag_of<CodecPacket>() != "CodecPacket")
    throw std::logic_error("shuttle_demo_codec: reflected tag must be the type name");
  if (shuttle::type_tag_of<FramedPayload>() != "FramedPayload")
    throw std::logic_error("shuttle_demo_codec: explicit TypeTag specialization was not used");

  CodecPacket packet;
  packet.id = 7;
  packet.mode = CodecMode::run;
  packet.samples = {3, 4, 5};
  packet.pair = {0x11, 0x22};
  packet.tag = 0x12;

  shuttle::Writer writer;
  shuttle::Codec<CodecPacket>::encode(writer, packet);
  auto bytes = writer.take();
  shuttle::Reader reader(bytes);
  CodecPacket decoded = shuttle::Codec<CodecPacket>::decode(reader);
  if (!reader.eof() || decoded.id != 7 || decoded.mode != CodecMode::run ||
      decoded.samples != packet.samples || decoded.pair != packet.pair || decoded.tag != packet.tag)
    throw std::logic_error("shuttle_demo_codec: reflected codec did not round trip");

  // The Xor8Field codec controls the wire byte for `tag` alone.
  if (std::to_integer<std::uint8_t>(bytes.back()) != (0x12u ^ 0x5Au))
    throw std::logic_error("shuttle_demo_codec: field codec was not selected");

  // ── Whole-object codec selected as C on a byte target ────────────────────
  std::vector<std::byte> seen;
  auto raw = shuttle::subscribe_bytes(
      "codec.framed",
      shuttle::nb([&](const std::vector<std::byte>& payload, const shuttle::Meta& meta) {
        if (meta.type_tag != "FramedPayload")
          throw std::logic_error("shuttle_demo_codec: codec must not override the type tag");
        seen = payload;
      }));
  shuttle::Publisher<FramedPayload, FramedCodec> pub("codec.framed");
  pub.publish_now(FramedPayload{0x0102, 0x33}, shuttle::NowPolicy::skip);

  if (seen.size() != 4 || std::to_integer<std::uint8_t>(seen[0]) != 0xA5)
    throw std::logic_error("shuttle_demo_codec: whole-object codec did not encode the frame");
  shuttle::Reader framed_reader(seen);
  FramedPayload out = FramedCodec::decode(framed_reader);
  if (out.id != 0x0102 || out.data != 0x33)
    throw std::logic_error("shuttle_demo_codec: whole-object codec did not round trip");
  (void)raw;
  std::printf("[codec] packet=%zu bytes, framed=%zu bytes, tag=FramedPayload\n", bytes.size(),
              seen.size());
}

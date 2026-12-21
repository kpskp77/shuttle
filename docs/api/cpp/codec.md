# Codec

**Header:** `<shuttle/codec.hpp>`

Every message that crosses a language boundary, is delivered to a byte subscriber, or is stored in
a mailbox must be encodable. The [type mapping and binary layout](../codec.md) are shared with the
SV `sv/shuttle/codec.svh` classes; this page covers the C++ API.

## At a glance

- `Codec<T>` / `encode<T>` / `decode<T>` / `type_tag_of<T>` — the customization point and its
  convenience helpers.
- `FieldsCodec<T>` + `SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_FIELD_AS` /
  `SHUTTLE_BASE` / `SHUTTLE_REFLECT_END` — generate a reusable field-list codec.
- `VectorCodec<T, ElementCodec>` / `ArrayCodec<T, N, ElementCodec>` — container codecs whose
  element codec is an explicit template parameter.
- `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` — shorthand for the common field forms.

## Codec, encoding and decoding

```cpp
template <typename T, typename Enable = void>
struct Codec {
  static constexpr bool available = false;
};

template <typename T>
inline constexpr bool has_codec_v = Codec<T>::available;

template <typename T>
std::vector<std::byte> encode(const T& v);

template <typename T>
T decode(const std::vector<std::byte>& bytes);

template <typename T>
std::string type_tag_of();
```

`Codec<T>` is the whole-type customization point. A specialization sets `available = true`,
`encode(Writer&, const T&)` and `decode(Reader&)`. `has_codec_v<T>` is the compile-time check;
`encode` / `decode` `static_assert` it. Built-in specializations cover `bool`, integral types,
floating point, strings, enums, `std::vector`, `std::array` and registered structs. A field codec
token can also be a separate class with the same `available` / `encode` / `decode` surface;
`SHUTTLE_FIELD_AS` selects one for a single field.

`VectorCodec<T, ElementCodec, Alloc>` and `ArrayCodec<T, N, ElementCodec>` are the generic
container codecs. `ElementCodec` defaults to `Codec<T>`; `std::vector<T>` and `std::array<T, N>`
are presets of these templates. Passing a custom element codec encodes every element through it.

`encode<T>(v)` writes a fresh `std::vector<std::byte>`. A string longer than `UINT32_MAX` bytes or
a vector with more than `UINT32_MAX` elements throws `PublishError` with the
`shuttle: string length exceeds uint32 length limit` or `shuttle: vector element count exceeds
uint32 length limit` message. Allocation failure is the usual `std::bad_alloc`.

`decode<T>(bytes)` constructs a default `T`, decodes from a cursor at offset 0, then requires the
cursor to be at the end: trailing bytes throw `DecodeError("shuttle: trailing extra bytes after
decode")`. A truncated read, a vector count larger than the remaining bytes, an unknown enum
value with no valid representation, and a malformed nested message throw `DecodeError`. For
`std::string`, a declared length greater than `remaining()` throws
`DecodeError("shuttle: string length exceeds remaining bytes")`.

`type_tag_of<T>()` returns `Codec<T>::tag()` when the specialization defines a tag, else
`typeid(T).name()`. Only the `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` tag is portable: it is
the stringified struct name, and the SV `type_tag` must equal it for cross-language delivery. A
type without reflection still works on pure-C++ topics through its `typeid` spelling, but that
spelling is compiler-dependent and must not be used across a language boundary.

## Reflection macros

```cpp
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, CodecToken)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_REFLECT_END(Type)

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

The three-piece form `SHUTTLE_REFLECT_BEGIN(Type)` / field entries / `SHUTTLE_REFLECT_END(Type)`
must appear at global scope after the complete definition of `Type`. It generates
`FieldsCodec<Type>`, a reusable field-list codec with `available = true`, `tag = #Type`, `encode`,
`decode_into` and `decode`; when `FieldsCodec<Type>` is available it also makes the ordinary
`Codec<Type>` surface available unless the user supplies an explicit `Codec<Type>` specialization.
Field entries are evaluated in declaration order and encode with the writer/reader passed through
the generated functions. Up to 64 fields are supported.

- `SHUTTLE_FIELD(field)` uses `Codec<std::decay_t<decltype(field)>>` for that field.
- `SHUTTLE_FIELD_AS(field, CodecToken)` uses `CodecToken` instead; it can be a custom field codec
  class or a template specialization such as `shuttle::VectorCodec<std::uint16_t, MyCodec>`.
- `SHUTTLE_BASE(BaseType)` encodes and decodes the direct base subobject through
  `Codec<BaseType>`; the base must itself have a codec.

`SHUTTLE_REFLECT(Type, fields...)` is shorthand for `BEGIN` + one `SHUTTLE_FIELD` per field +
`END`. `SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` is shorthand for `BEGIN` +
`SHUTTLE_BASE(BaseType)` + one `SHUTTLE_FIELD` per field + `END`; it has a single public base and
requires at least one own field.

A field's byte layout is fixed by its codec token, not by its C++ declaration spelling. A field
token must provide `available`, `encode(Writer&, const F&)` and `decode(Reader&)`; a missing or
unavailable token fails at compile time.

## Custom codecs

`SHUTTLE_REFLECT` covers ordinary messages; most users never name `Writer` or `Reader` directly.
A hand-written `Codec<T>` specialization needs them because its `encode(Writer&, const T&)` and
`decode(Reader&)` methods read and write the encoded bytes through these support types. A
whole-object codec can delegate the field list to `FieldsCodec<T>::encode(w, obj)` and
`FieldsCodec<T>::decode_into(r, obj)`, then add its own framing around it:

```cpp
template <>
struct shuttle::Codec<Framed> {
  static constexpr bool available = true;
  static const char* tag() { return "Framed"; }
  static void encode(shuttle::Writer& w, const Framed& obj) {
    w.u8(0xA5);
    shuttle::FieldsCodec<Framed>::encode(w, obj);
  }
  static Framed decode(shuttle::Reader& r) {
    if (r.u8() != 0xA5) throw shuttle::DecodeError("shuttle: bad Framed prefix");
    Framed obj{};
    shuttle::FieldsCodec<Framed>::decode_into(r, obj);
    return obj;
  }
};
```

For a single field or container element, the token can be a smaller class with only the static
field-codec surface; it does not need to specialize `Codec<T>`.

`Writer` appends values in big-endian order through `u8`, `u16`, `u32`, `u64` and `raw`; `take`
moves the accumulated buffer out, after which the writer is reusable. `reserve`, `size` and `buf`
only manage that buffer and are not required for a correct codec. `Reader` is constructed from a
byte vector or a pointer/length pair and consumes the stream through the matching methods, with
`eof` and `remaining` for cursor checks. Its input storage is non-owning, so the caller must keep
it alive for every read. Each read checks the remaining size before advancing and throws
`DecodeError("shuttle: decode out of bounds (byte stream too short)")` on failure without advancing
the cursor. Neither type suspends; an `encode` that hits a protocol length limit throws
`PublishError`.

## Example

```cpp
struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

struct ExtendedTx : UartTx {
  std::string tag;
};
SHUTTLE_REFLECT_DERIVED(ExtendedTx, UartTx, tag)

// Type tag is "ExtendedTx"; default-constructible as required by decode.
std::vector<std::byte> bytes = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(bytes);
```

## Failures

| Operation | Condition | Result |
|---|---|---|
| `Reader::*`, `decode<T>` | read past the end / truncated nested value | `DecodeError` |
| `decode<T>` | bytes remain after the value | `DecodeError("shuttle: trailing extra bytes after decode")` |
| `encode<T>` | string > `UINT32_MAX` bytes or vector > `UINT32_MAX` elements | `PublishError` |
| `decode<T>` | type has no codec | compile-time `static_assert` |
| `SHUTTLE_REFLECT` | more than 64 fields, missing field codec | compile time |
| `SHUTTLE_REFLECT_DERIVED` | no own fields, non-public/multiple base, base has no codec | compile time |
| `SHUTTLE_FIELD_AS` / `VectorCodec` / `ArrayCodec` | field or element codec unavailable | compile time |

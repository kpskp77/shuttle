# Codec

**Header:** `<shuttle/codec.hpp>`

Every message that crosses a language boundary, is delivered to a byte subscriber, or is stored in
a mailbox must be encodable. The [type mapping and binary layout](../codec.md) are shared with the
SV `sv/shuttle/codec.svh` classes; this page covers the C++ API.

## At a glance

- `Codec<T>` / `encode<T>` / `decode<T>` / `type_tag_of<T>` — the customization point and its
  convenience helpers.
- `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` — generate a `Codec<T>` for a reflected struct.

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

`Codec<T>` is the customization point. A specialization sets `available = true`,
`encode(Writer&, const T&)` and `decode(Reader&)`. `has_codec_v<T>` is the compile-time check;
`encode` / `decode` `static_assert` it. Built-in specializations cover `bool`, integral types,
floating point, strings, enums, `std::vector`, `std::array` and registered structs.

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
#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

`SHUTTLE_REFLECT(Type, fields...)` must appear at global scope after the complete definition of
`Type`. It generates the `Codec<Type>` specialization with `available = true`, `tag = #Type`,
`encode` in declaration order and `decode` producing a default-constructed `Type`. Up to 64
fields are supported. Each field type must itself have a codec (built-in or reflected).

`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` also appears at global scope after both
definitions, with a single public base. It encodes `Codec<BaseType>::encode` first and then the
listed fields, and decodes the base through `static_cast<BaseType&>(obj)` before the own fields.
It requires at least one own field in the macro list; an empty list is not a valid invocation.

A field's byte layout is fixed by its codec, not by its C++ declaration spelling. Using
`SHUTTLE_REFLECT` on a field whose codec is missing fails at compile time.

## Custom codecs

`SHUTTLE_REFLECT` covers ordinary messages; most users never name `Writer` or `Reader` directly.
A hand-written `Codec<T>` specialization needs them because its `encode(Writer&, const T&)` and
`decode(Reader&)` methods read and write the encoded bytes through these support types.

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

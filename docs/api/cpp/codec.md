# Codec

**Header:** `<shuttle/codec.hpp>`

Every message that crosses a language boundary, is delivered to a byte subscriber, or is stored in
a mailbox must be encodable. The codec is the byte-for-byte contract between C++ and the SV
`sv/shuttle/codec.svh` classes.

## At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Writer` | no | — | `PublishError` when `encode` hits a length limit |
| `Reader` | no | — | `DecodeError` on an out-of-bounds or malformed read |
| `Codec<T>` | no | — | `DecodeError` on decode; compile-time `has_codec_v` |
| `encode<T>(v)` | no | — | `PublishError` (length limit) |
| `decode<T>(bytes)` | no | — | `DecodeError` (truncated / trailing / malformed) |
| `type_tag_of<T>()` | no | — | never throws |
| `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` | no | — | compile-time field limit / invalid field type |

## Byte layout

Fields are encoded in declaration order with no names, tags or padding:

| Type | Encoding |
|---|---|
| `bool` | one byte, `0` or `1` |
| `u8` / `u16` / `u32` / `u64` | big-endian unsigned integer of that width |
| `i8` / `i16` / `i32` / `i64` | big-endian two's-complement integer |
| `float` / `double` | IEEE-754 bit pattern, big-endian |
| `std::string` | big-endian `u32` byte count followed by the bytes |
| `std::vector<T>` | big-endian `u32` element count followed by the encoded elements |
| `std::array<T, N>` | `N` elements inline, no length prefix |
| enum | encoded by `std::underlying_type_t<T>` |
| nested reflected struct | its fields recursively inline, no length prefix |

`SHUTTLE_REFLECT` supports at most 64 fields. `SHUTTLE_REFLECT_DERIVED` adds the base subobject
first through `Codec<Base>::encode`, then the derived fields; single public inheritance only. A
chain composes as `Base` → `Derived` → `Leaf`. For a pass-through type with no own fields or
multiple inheritance, write a `Codec` specialization by hand.

## Signatures

```cpp
class Writer {
 public:
  void u8(std::uint8_t v);
  void u16(std::uint16_t v);
  void u32(std::uint32_t v);
  void u64(std::uint64_t v);
  void raw(const std::byte* p, std::size_t n);
  void reserve(std::size_t n);
  [[nodiscard]] std::size_t size() const noexcept;
  [[nodiscard]] const std::vector<std::byte>& buf() const noexcept;
  [[nodiscard]] std::vector<std::byte> take();
};

class Reader {
 public:
  explicit Reader(const std::vector<std::byte>& bytes);
  Reader(const std::byte* p, std::size_t n);
  [[nodiscard]] std::uint8_t u8();
  [[nodiscard]] std::uint16_t u16();
  [[nodiscard]] std::uint32_t u32();
  [[nodiscard]] std::uint64_t u64();
  void raw(std::byte* dst, std::size_t n);
  [[nodiscard]] bool eof() const noexcept;
  [[nodiscard]] std::size_t remaining() const noexcept;
};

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

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

## Contracts

- **`Writer`** appends in big-endian order. `raw(p, n)` copies `n` bytes from `p`; `p` must point
  to a valid array of at least `n` bytes. `reserve` is a capacity hint only. `take()` moves the
  accumulated buffer out; the writer is then reusable for a new buffer.
- **`Reader`** holds a non-owning pointer to the caller's storage; the caller must keep that
  storage alive for every read. Each multi-byte read checks the remaining size before advancing
  and throws `DecodeError("shuttle: decode out of bounds (byte stream too short)")`; the cursor
  does not advance on a failed read. `raw(dst, n)` copies into `dst`. `eof()` is true when
  `remaining() == 0`.
- **`Codec<T>`** is the customization point. A specialization sets `available = true`,
  `encode(Writer&, const T&)` and `decode(Reader&)`. `has_codec_v<T>` is the compile-time check;
  `encode` / `decode` `static_assert` it. Built-in specializations cover `bool`, integral types,
  floating point, strings, enums, `std::vector`, `std::array` and registered structs.
- **`encode<T>(v)`** writes a fresh `std::vector<std::byte>`. A string longer than `UINT32_MAX`
  bytes or a vector with more than `UINT32_MAX` elements throws `PublishError` with the
  `shuttle: string length exceeds uint32 length limit` or `shuttle: vector element count exceeds
  uint32 length limit` message. Allocation failure is the usual `std::bad_alloc`.
- **`decode<T>(bytes)`** constructs a default `T`, decodes from a cursor at offset 0, then
  requires the cursor to be at the end: trailing bytes throw `DecodeError("shuttle: trailing extra
  bytes after decode")`. A truncated read, a vector count larger than the remaining bytes, an
  unknown enum value with no valid representation, and a malformed nested message throw
  `DecodeError`. For `std::string`, a declared length greater than `remaining()` throws
  `DecodeError("shuttle: string length exceeds remaining bytes")`.
- **`type_tag_of<T>()`** returns `Codec<T>::tag()` when the specialization defines a tag, else
  `typeid(T).name()`. Only the `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` tag is portable:
  it is the stringified struct name, and the SV `type_tag` must equal it for cross-language
  delivery. A type without reflection still works on pure-C++ topics through its `typeid` spelling,
  but that spelling is compiler-dependent and must not be used across a language boundary.
- **`SHUTTLE_REFLECT(Type, fields...)`** must appear at global scope after the complete definition
  of `Type`. It generates the `Codec<Type>` specialization with `available = true`,
  `tag = #Type`, `encode` in declaration order and `decode` producing a default-constructed
  `Type`. Up to 64 fields are supported. Each field type must itself have a codec (built-in or
  reflected).
- **`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)`** also appears at global scope after both
  definitions, with a single public base. It encodes `Codec<BaseType>::encode` first and then the
  listed fields, and decodes the base through `static_cast<BaseType&>(obj)` before the own fields.
  It requires at least one own field in the macro list; an empty list is not a valid invocation.
- A field's byte layout is fixed by its codec, not by its C++ declaration spelling. Using
  `SHUTTLE_REFLECT` on a field whose codec is missing fails at compile time.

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
std::vector<std::byte> wire = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(wire);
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

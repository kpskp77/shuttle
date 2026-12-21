# Codec and binary layout

**Shared by:** `<shuttle/codec.hpp>` and `sv/shuttle/codec.svh`

C++ and SystemVerilog use one binary layout for every encoded value: frames that cross the language
boundary, payloads read by byte subscribers, and values stored in mailboxes. The language pages
document each side's API; this page is the shared contract for mapping types and laying out the
encoded bytes.

## Type mapping

| C++ type | SV field codec | SV formal type | Binary layout |
|---|---|---|---|
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | `byte` / `shortint unsigned` / `int unsigned` / `longint unsigned` | 1 / 2 / 4 / 8 bytes, big-endian unsigned |
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | `byte` / `shortint` / `int` / `longint` | 1 / 2 / 4 / 8 bytes, big-endian two's complement |
| `bool` | `shuttle_bool` | `bit` | one byte, `0` or `1` |
| `float` | `shuttle_f32` | `shortreal` | IEEE-754 32-bit bit pattern, big-endian |
| `double` | `shuttle_f64` | `real` | IEEE-754 64-bit bit pattern, big-endian |
| `std::string` | `shuttle_string` | `string` | big-endian `u32` byte count followed by the bytes |
| `std::vector<T>` | `shuttle_vec #(E, C)` (element type and element codec), or a preset such as `shuttle_vec_u32` / `shuttle_vec_string` / `shuttle_vec_enum #(E)` | typed queue `T x[$]` of the matching element | big-endian `u32` element count followed by the encoded elements |
| `std::array<T, N>` | no built-in SV codec; write a custom codec | — | `N` elements inline, no length prefix |
| enum | `shuttle_enum #(E)` | the enum's base type | width of the underlying type |
| reflected struct / class | reflected class | reflected class | fields in declaration order, inline, no length prefix |

Any 1/2/4/8-byte C++ integral type maps to the codec of that width; the fixed-width types in the
table are the portable spelling for cross-language messages. SV codec formals are carriers: a
field may use any assignment-compatible type of the same width (for example `logic [31:0]` with
`shuttle_u32`), and the codec decides the encoding.

Built-in codecs and hand-written codecs use the same interface. On the C++ side a field codec
(token) provides `available`, `encode(Writer&, const T&)` and `decode(Reader&)`; on the SV side it
provides `encode(ref byte q[$], input T v)` and
`decode(const ref byte b[], ref int pos, output T v)`. A field may override the default
codec with its own token, a generic container codec (C++ `VectorCodec` / `ArrayCodec`, SV
`shuttle_vec`) can take a custom element codec, and a
reflected type exposes its generated field-list codec (`FieldsCodec<T>` in C++, `encode` /
`decode` in SV) so a hand-written whole-object codec can wrap it.

SV also has the object-reference field codec `shuttle_ref #(T)`: it writes a 4-byte big-endian
`u32` id into the frame and resolves the id on the SV side; a reference queue uses
`shuttle_vec_ref #(T)`. They have no C++ counterpart; see
[SystemVerilog Codec](sv/codec.md#object-references).

## Binary layout rules

- Fields encode in declaration order, with no field names, tags or padding.
- Integers are big-endian by width; signed values are two's complement; `bool` is one byte `0`/`1`.
- `float` / `double` use the IEEE-754 bit pattern, big-endian.
- A string is a big-endian `u32` byte count followed by its bytes; a vector is a big-endian `u32`
  element count followed by its encoded elements.
- `std::array<T, N>` writes `N` elements inline without a length prefix.
- Enums encode by their underlying width; nested reflected values expand recursively inline without
  a length prefix.
- Inheritance lays out the base subobject first, then the derived fields; a chain composes as
  `Base` → `Derived` → `Leaf`.
- A reflected type tag is the stringified struct or class name and is not part of the payload bytes.
  Both sides must use the same spelling.
- Each side must declare fields in the same order with matching codecs and widths. C++ supports at
  most 64 fields in `SHUTTLE_REFLECT`; the SV macro has no arity cap, but a cross-language message
  is limited by the C++ side.
- The SV base width of an enum must match the C++ `std::underlying_type_t<T>` width. `shuttle_enum #(E)` supports 8-, 16-, 32- and 64-bit base types.
- SV reflection macros pack with `{>>{...}}` (declaration order), never `{<<{...}}`.

## Related

- [C++ Codec](cpp/codec.md)
- [SystemVerilog Codec](sv/codec.md)

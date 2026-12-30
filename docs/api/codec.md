# Codecs

C++ and SystemVerilog use one binary layout for every encoded value: frames that cross the language
boundary and payloads read by byte subscribers. A type is encoded
through a codec type that is separate from the value type: a reflected struct or class lists its
fields in declaration order and names a codec per field; a custom whole-object codec defines its
own byte layout and is selected as a codec parameter; a class whose definition cannot be edited
can generate a separate codec class with the external reflection macros. The C++ and SV spellings of the same concept
are shown side by side below. Reflection macros are in [Reflection macros](reflection.md); message
type identity is defined in [Type tags](typetag.md).

## Built-in codecs {#built-in-codecs}

| C++ type | C++ default codec | SV type | SV default codec |
|---|---|---|---|
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `Codec<std::uint8_t>` / `Codec<std::uint16_t>` / `Codec<std::uint32_t>` / `Codec<std::uint64_t>` | `byte` / `shortint unsigned` / `int unsigned` / `longint unsigned` | `shuttle_codec_u8` / `shuttle_codec_u16` / `shuttle_codec_u32` / `shuttle_codec_u64` |
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `Codec<std::int8_t>` / `Codec<std::int16_t>` / `Codec<std::int32_t>` / `Codec<std::int64_t>` | `byte` / `shortint` / `int` / `longint` | `shuttle_codec_i8` / `shuttle_codec_i16` / `shuttle_codec_i32` / `shuttle_codec_i64` |
| `bool` | `Codec<bool>` | `bit` | `shuttle_codec_bool` |
| `float` | `Codec<float>` | `shortreal` | `shuttle_codec_f32` |
| `double` | `Codec<double>` | `real` | `shuttle_codec_f64` |
| `std::string` | `Codec<std::string>` | `string` | `shuttle_codec_string` |
| `std::vector<T>` | `Codec<std::vector<T>>` (preset of `VectorCodec<T, Codec<T>>`) | typed queue `T x[$]` of the matching element | `shuttle_codec_vec #(E, C)` (element type and element codec), or a preset such as `shuttle_codec_vec_u32` / `shuttle_codec_vec_string` / `shuttle_codec_vec_enum #(E)` |
| `std::array<T, N>` | `Codec<std::array<T, N>>` (preset of `ArrayCodec<T, N, Codec<T>>`) | — | no built-in SV codec; write a custom codec |
| enum | `Codec<E>` | the enum's base type | `shuttle_codec_enum #(E)` |
| reflected struct / class | `Codec<T>` | reflected class | reflected class |

All byte layouts use big-endian byte order. C++ picks the codec from the field type, so the C++
codec column is the `Codec<...>` that the field type selects and is normally left implicit; SV
names the codec on each field entry. Any 1/2/4/8-byte C++ integral type maps to the codec of that
width; the fixed-width types in the table are the portable spelling for cross-language messages.
SV codec formals are carriers: a field may use any assignment-compatible type of the same width
(for example `logic [31:0]` with `shuttle_codec_u32`), and the codec decides the encoding.

### Object references (SystemVerilog)

An encoded value carries its data by value: a reflected message writes the fields it declares, and a
handle to a live SV object cannot be copied that way — the object has runtime state and identity that
the peer either does not have or must not duplicate. `shuttle_codec_ref #(T)` solves that: it is an
ordinary field codec, used like `shuttle_codec_u8`, that encodes a handle as a 4-byte big-endian
`u32` id and decodes the id back to the same handle. The id table lives only on the SV side that owns
the objects; the frame is an ordinary value frame carrying a `u32`, exactly like a `logic [31:0]`
field. It is a codec, not a second messaging path.

The codec's public surface is a class with the ordinary codec methods plus the two lifetime verbs:

```systemverilog
class shuttle_codec_ref #(type T);
  static function void encode(ref byte q[$], input T v);
  static function void decode(const ref byte b[], ref int pos, output T v);
  static function void free(input T obj);
  static function void clear();
endclass
```

- `encode` writes the handle's 4-byte big-endian id. A `null` handle logs an error and writes id `0`.
- `decode` reads the id and resolves it to the bound handle. An id nobody holds — including one whose
  binding was freed — resolves to `null` and logs an error, never a silent alias; id `0` decodes back
  to `null`.
- `free(obj)` drops the binding for `obj`; call it once no in-flight frame still needs to decode that
  object. `clear()` drops every binding for `T`. There is no `alloc`, id→object lookup, id-table
  access or lookup DPI entry.

To carry a handle, pass `shuttle_codec_ref #(T)` explicitly as the codec parameter `C` of the entry;
the class needs no generated codec surface and no reflection macros:

```systemverilog
class FObj;
  int unsigned hist[$];      // runtime state an encoding does not carry
endclass

shuttle_publisher #(FObj, shuttle_codec_ref #(FObj)) pub = new ("demo.obj");
shuttle_mailbox #(FObj, shuttle_codec_ref #(FObj)) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// raw reader / sink: FObj got = shuttle_packer #(FObj, shuttle_codec_ref #(FObj))::unpack(payload);
// typed mailbox reader: item.value is already the decoded FObj handle.
shuttle_mailbox_item #(FObj) item;
if (box.try_recv(item)) begin
  FObj got = item.value;
end
```

A reference as a field of another message names the same codec, `shuttle_codec_ref #(T)`. A handle
class that should carry the standard message surface reflects itself with
`shuttle_reflect_this(T)`, which encodes the whole object through this codec; see
[Reflection macros](reflection.md#systemverilog-reflection). Type tags resolve like any other value type; see
[Type tags](typetag.md).

Nothing else changes for a handle class: `shuttle_codec_ref #(T)` is just the `C` parameter of the
ordinary entries, and a sink or cleanup hook decodes raw bytes with the same `shuttle_packer #(T, C)`.
Request/response uses the ordinary `shuttle_requester`, a plain sink and `shuttle_publisher::reply`,
so handles can travel next to data.

An object-reference queue uses `shuttle_codec_vec_ref #(T)` (equivalently
`shuttle_codec_vec #(T, shuttle_codec_ref #(T))`). It writes a big-endian `u32` element count
followed by each element encoded through `shuttle_codec_ref #(T)`, so a `null` element becomes id
`0`. Pass it as the codec of a queue field, or as the codec type `C` of an entry that carries the
queue.

### Enums (SystemVerilog) {#enums}

`shuttle_codec_enum #(E)` is the generic field codec for an enum type `E`:

```systemverilog
class shuttle_codec_enum #(type E = int);
  static function void encode(ref byte q[$], input E v);
  static function void decode(const ref byte b[], ref int pos, output E v);
endclass
```

Pass the specialization as the codec type `C` of the entry, and register a portable type tag for it:

```systemverilog
typedef enum logic [7:0] { ModeIdle = 8'h01, ModeRun = 8'hfe } mode_t;
typedef shuttle_codec_enum #(mode_t) mode_codec;
`shuttle_register_type(mode_t, "mode_t")

class ModeSink implements shuttle_sink_nb;
  mode_t last;
  virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
    last = shuttle_packer #(mode_t, mode_codec)::unpack(payload);
  endfunction
endclass

shuttle_subscription sub = shuttle_subscriber #(mode_t)::sub_nb("demo.mode", new ModeSink());
shuttle_publisher #(mode_t, mode_codec) pub = new ("demo.mode");
pub.publish_now(ModeRun);
```

A typedef is only a convenience when the same specialization is reused. The
`shuttle_register_type` line supplies a portable tag for cross-language delivery; an SV-only topic
can omit it and use the `$typename(T)` fallback.

The codec reads the width from `$bits(E)` and encodes the enum's raw bits big-endian, so 8-,
16-, 32- and 64-bit base types work and negative enum values keep their two's-complement bytes.
A base width outside that set is rejected with
`$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")`. Decoding casts bits
back with `E'(bits)` and does not validate that the result is a declared enum member. For
cross-language messages, the SV enum base width must match the C++ `std::underlying_type_t<T>`
width.

An enum queue uses `shuttle_codec_vec_enum #(E)` (equivalently `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`).
It writes a big-endian `u32` element count followed by each element encoded through
`shuttle_codec_enum #(E)`, matching C++ `std::vector<Enum>`. Pass it as the codec of a queue
field, or as the codec type `C` of an entry that carries the queue.

## Selecting a codec: the C parameter

The value type `T` and the codec type `C` are separate template parameters on the public entries:
C++ uses `Publisher<T, C>`, `subscribe<T, C>`, `Requester<TReq, TResp, CReq, CResp>`,
`serve<TReq, TResp, CReq, CResp>` and `mailbox<T, C>`, with `C` defaulting to `Codec<T>` and
`CReq` / `CResp` to `Codec<TReq>` / `Codec<TResp>`; SV uses `shuttle_publisher #(T, C)`,
`shuttle_requester #(TReq, TResp, CReq, CResp)`, `shuttle_mailbox #(T, C)` and
`shuttle_packer #(T, C)`, with `C` defaulting to `T`. A built-in, reflected or custom codec is used
automatically, so a type with an available codec reaches SV and byte subscribers without naming
`C`; a type without one still delivers to typed C++ subscribers, while delivery to an SV or byte
subscriber fails with `PublishError`. Pass another codec type as `C` to select a different byte
layout.

On the SV side `C` names a class with static `encode` and `decode` functions and defaults to `T`,
so a reflected class carries its own codec. The framework encodes through the selected `C::encode`,
so a handle class can be null without dereferencing `this`. Built-in scalar codecs
(`shuttle_codec_u8`, …, `shuttle_codec_string`) are used as explicit codecs for native types, for
example `shuttle_publisher #(int, shuttle_codec_i32)`.

## Custom codecs {#custom-codecs}

The [reflection macros](reflection.md) cover ordinary messages; most users never write a custom
codec. The two languages describe custom codecs differently: C++ specializes `Codec<T>` and reads
and writes bytes through `Writer` / `Reader`, while SystemVerilog names a class with static
`encode` / `decode` functions and passes the append buffer and read cursor as arguments. The two
forms are covered separately below.

### C++ codecs

A hand-written whole-object codec specializes `Codec<T>` with this interface:

```cpp
template <>
struct shuttle::Codec<T> {
  static constexpr bool available = true;
  static void encode(shuttle::Writer& w, const T& v);
  static T decode(shuttle::Reader& r);
};

template <typename T>
inline constexpr bool has_codec_v = Codec<T>::available;
```

`has_codec_v<T>` is the compile-time check over `Codec<T>::available`; a specialization that omits
`available` does not compile when that check runs. Built-in specializations cover `bool`, integral
types, floating point, strings, enums, `std::vector`, `std::array` and reflected structs.

`encode` and `decode` handle one value and share the caller's stream, which the caller passes as
`Writer` / `Reader`. A field or container-element codec is a smaller class with only `available`,
`encode(Writer&, const Field&)` and `decode(Reader&)`; use it through `SHUTTLE_FIELD_AS` or as a
`VectorCodec` / `ArrayCodec` element codec. A whole-object codec with another layout is a class
with the same interface as `Codec<T>`, selected as the `C` parameter of an entry (for example
`shuttle::Publisher<Payload, FramedCodec>`) or as a field or element codec; `Codec<T>` remains
the type's default codec.

`Writer` and `Reader` are the byte-stream interface shared by codecs:

```cpp
class Writer {
  void u8(std::uint8_t v);
  void u16(std::uint16_t v);
  void u32(std::uint32_t v);
  void u64(std::uint64_t v);
  void raw(const void* p, std::size_t n);
  void reserve(std::size_t n);
  std::size_t size() const;
  const std::vector<std::byte>& buf() const;
  std::vector<std::byte> take();
};

class Reader {
  explicit Reader(const std::vector<std::byte>& buf);
  Reader(const std::byte* p, std::size_t n);
  std::uint8_t u8();
  std::uint16_t u16();
  std::uint32_t u32();
  std::uint64_t u64();
  void raw(void* out, std::size_t n);
  bool eof() const;
  std::size_t remaining() const;
};
```

`Writer` appends big-endian integers and raw bytes; `take` moves the accumulated buffer out and
leaves the writer reusable, while `reserve`, `size` and `buf` are buffer helpers a correct codec
does not depend on. `Reader` is non-owning, so the caller keeps the input alive for every read.
Each read checks the remaining size before advancing and throws
`DecodeError("shuttle: decode out of bounds (byte stream too short)")` without advancing the
cursor; `eof` and `remaining` support outer framing and length checks. Neither type suspends.

Encoding a string longer than `UINT32_MAX` bytes or a vector with more than `UINT32_MAX` elements
throws `PublishError` with `shuttle: string exceeds uint32 length limit` or
`shuttle: vector exceeds uint32 element-count limit`; allocation failure is the usual
`std::bad_alloc`. A truncated read, a vector count larger than the remaining bytes, and a
malformed nested message throw `DecodeError`; for `std::string`, a declared length greater than
`remaining()` throws
`DecodeError("shuttle: decode out of bounds (string length exceeds remaining bytes)")`.
`Codec<T>::decode` consumes exactly the bytes of its own value and leaves any following bytes for
the caller.

The example below defines a plain `Payload` struct with its own whole-object codec and no
reflection macro. `FramedCodec` is selected as `C`, for example
`shuttle::Publisher<Payload, FramedCodec>`: it writes `0xA5` and then the two fields through their
field codecs, and on decode checks the prefix and throws `DecodeError` on a mismatch. The type tag
still comes from `TypeTag<Payload>`, not from the codec; without reflection it falls back to the
compiler-dependent `typeid` spelling unless `TypeTag<Payload>` is specialized.

```cpp
struct Payload {
  std::uint16_t id = 0;
  std::uint8_t data = 0;
};

struct FramedCodec {
  static constexpr bool available = true;
  static void encode(shuttle::Writer& w, const Payload& obj) {
    w.u8(0xA5);
    shuttle::Codec<std::uint16_t>::encode(w, obj.id);
    shuttle::Codec<std::uint8_t>::encode(w, obj.data);
  }
  static Payload decode(shuttle::Reader& r) {
    if (r.u8() != 0xA5) throw shuttle::DecodeError("shuttle: bad FramedCodec prefix");
    Payload obj{};
    obj.id = shuttle::Codec<std::uint16_t>::decode(r);
    obj.data = shuttle::Codec<std::uint8_t>::decode(r);
    return obj;
  }
};
```

### SystemVerilog codecs

A custom codec is any class with these two static functions:

```systemverilog
class MyCodec;
  static function void encode(ref byte q[$], input T v);
  static function void decode(const ref byte b[], ref int pos, output T v);
endclass
```

`T` is the value type the codec handles. No specialization or registration is involved: the
codec is selected by naming that class as the codec parameter (`C`, `CReq`, `CResp`) or by
passing it as a field codec or element codec. `encode` appends to the shared output queue `q`;
`decode` consumes from the read-only input `b` starting at `pos` and advances `pos` past the bytes
it read. Reflected and external codec classes follow the same convention. Passing the class to
`shuttle_field(field, MyCodec)` or as the element codec of `shuttle_codec_vec` makes it a field or
element codec; a whole-object codec around a reflected class calls `T::encode(q, o)` and
`T::decode(b, pos, o)`. Codecs may use the built-in codecs such as `shuttle_codec_u8`. SV has no
exceptions, so malformed input ends the run with `$fatal`.

The two classes below show both forms. `Xor8` handles a single `byte`, XORs it with `0x5A`, and
serves as a field codec or a `shuttle_codec_vec` element codec. `FramedCodec` is a whole-object
codec for `Payload`, passed as the codec parameter `C` of an entry that carries `Payload`, for
example `shuttle_publisher #(Payload, FramedCodec)`. It writes `0xA5` before calling the reflected
`Payload::encode`, and on `decode` checks the prefix and calls `Payload::decode`, ending the run
with `$fatal` when the prefix is wrong.

```systemverilog
class Xor8;
  static function void encode(ref byte q[$], input byte v);
    shuttle_codec_u8::encode(q, byte'(v ^ 8'h5a));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output byte v);
    byte tmp;
    shuttle_codec_u8::decode(b, pos, tmp);
    v = byte'(tmp ^ 8'h5a);
  endfunction
endclass

class FramedCodec;
  static function void encode(ref byte q[$], input Payload v);
    shuttle_codec_u8::encode(q, 8'ha5);
    Payload::encode(q, v);
  endfunction
  static function void decode(const ref byte b[], ref int pos, output Payload v);
    byte prefix;
    shuttle_codec_u8::decode(b, pos, prefix);
    if (prefix != 8'ha5) $fatal(1, "bad FramedCodec prefix");
    Payload::decode(b, pos, v);
  endfunction
endclass
```

## Failures

| Condition | C++ | SystemVerilog |
|---|---|---|
| read past the end / truncated nested value | `DecodeError` from `Reader::*`, `Codec<T>::decode` | string length beyond the array: `$fatal`; other out-of-bounds accesses are not guarded |
| string > `UINT32_MAX` bytes or vector > `UINT32_MAX` elements | `PublishError` | — |
| type has no codec | compile-time `static_assert` | — |
| custom field / element codec unavailable | compile time | — |
| enum base width outside 8/16/32/64 | — | `$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")` |

Reflection macro limits and the remaining reflection compile-time failures are in
[Reflection macros](reflection.md#limits-and-failures).

## Related

- [Reflection macros](reflection.md) — field-list message definitions, generated message surface and external codecs.
- [Type tags](typetag.md) — logical type identity, `TypeTag<T>` and the SV type tag registry.

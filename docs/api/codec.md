# Codec and binary layout

**C++ header:** `<shuttle/codec.hpp>` · **SV source:** `sv/shuttle/codec.svh`, `sv/shuttle/reflect.svh`, `sv/shuttle/packer.svh`

C++ and SystemVerilog use one binary layout for every encoded value: frames that cross the language
boundary, payloads read by byte subscribers, and values stored in mailboxes. A type is encoded
through a codec type that is separate from the value type: a reflected struct or class lists its
fields in declaration order and names a codec per field; a custom whole-object codec wraps that
field list or replaces it. The C++ and SV spellings of the same concept are shown side by side
below.

## Type mapping

| C++ type | SV field codec | SV formal type | Binary layout |
|---|---|---|---|
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `shuttle_codec_u8` / `shuttle_codec_u16` / `shuttle_codec_u32` / `shuttle_codec_u64` | `byte` / `shortint unsigned` / `int unsigned` / `longint unsigned` | 1 / 2 / 4 / 8 bytes, big-endian unsigned |
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `shuttle_codec_i8` / `shuttle_codec_i16` / `shuttle_codec_i32` / `shuttle_codec_i64` | `byte` / `shortint` / `int` / `longint` | 1 / 2 / 4 / 8 bytes, big-endian two's complement |
| `bool` | `shuttle_codec_bool` | `bit` | one byte, `0` or `1` |
| `float` | `shuttle_codec_f32` | `shortreal` | IEEE-754 32-bit bit pattern, big-endian |
| `double` | `shuttle_codec_f64` | `real` | IEEE-754 64-bit bit pattern, big-endian |
| `std::string` | `shuttle_codec_string` | `string` | big-endian `u32` byte count followed by the bytes |
| `std::vector<T>` | `shuttle_codec_vec #(E, C)` (element type and element codec), or a preset such as `shuttle_codec_vec_u32` / `shuttle_codec_vec_string` / `shuttle_codec_vec_enum #(E)` | typed queue `T x[$]` of the matching element | big-endian `u32` element count followed by the encoded elements |
| `std::array<T, N>` | no built-in SV codec; write a custom codec | — | `N` elements inline, no length prefix |
| enum | `shuttle_codec_enum #(E)` | the enum's base type | width of the underlying type |
| reflected struct / class | reflected class | reflected class | fields in declaration order, inline, no length prefix |

Any 1/2/4/8-byte C++ integral type maps to the codec of that width; the fixed-width types in the
table are the portable spelling for cross-language messages. SV codec formals are carriers: a
field may use any assignment-compatible type of the same width (for example `logic [31:0]` with
`shuttle_codec_u32`), and the codec decides the encoding.

Built-in codecs and hand-written codecs use the same interface:

::: code-group

```cpp [C++ field codec]
struct MyCodec {
  static constexpr bool available = true;
  static void encode(Writer& w, const T& v);
  static T decode(Reader& r);
};
```

```systemverilog [SystemVerilog field codec]
class my_codec;
  static function void encode(ref byte q[$], input T v);
  static function void decode(const ref byte b[], ref int pos, output T v);
endclass
```

:::

A field may override the default codec with its own codec type; a generic container codec (C++
`VectorCodec` / `ArrayCodec`, SV `shuttle_codec_vec`) takes a custom element codec; and a reflected type
exposes its generated field-list codec (`FieldsCodec<T>` in C++, `encode` / `decode` in SV) so a
hand-written whole-object codec can wrap it.

SV also has the object-reference field codec `shuttle_codec_ref #(T)`: it writes a 4-byte big-endian
`u32` id into the frame and resolves the id on the SV side; a reference queue uses
`shuttle_codec_vec_ref #(T)`. They have no C++ counterpart; see [Object references](#object-references).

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
- The SV base width of an enum must match the C++ `std::underlying_type_t<T>` width.
  `shuttle_codec_enum #(E)` supports 8-, 16-, 32- and 64-bit base types.
- SV reflection macros pack with `{>>{...}}` (declaration order), never `{<<{...}}`.

## Whole-type codecs

::: code-group

```cpp [C++]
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
struct TypeTag {
  static std::string get();
};

template <typename T>
std::string type_tag_of();

```

```systemverilog [SystemVerilog generated by the reflection macros]
localparam string type_tag = "T";
static function void encode(ref byte q[$], input T o);
static function void decode(const ref byte b[], ref int pos, ref T o);
```

:::

C++ `Codec<T>` is the whole-type customization point. A specialization sets `available = true`,
`encode(Writer&, const T&)` and `decode(Reader&)`. `has_codec_v<T>` is the compile-time check;
`encode` / `decode` `static_assert` it. Built-in specializations cover `bool`, integral types,
floating point, strings, enums, `std::vector`, `std::array` and registered structs.

The value type `T` and the codec type `C` are separate template parameters on the public
messaging and mailbox entries (`Publisher<T, C>`, `subscribe<T, C>`, `Requester<TReq, TResp, CReq,
CResp>`, `serve<TReq, TResp, CReq, CResp>`, `mailbox<T, C>`), with `C` defaulting to `Codec<T>` and
`CReq` / `CResp` to `Codec<TReq>` / `Codec<TResp>`. A built-in, reflected or custom codec is used
automatically, so a type with an available codec reaches SV and byte subscribers without naming
`C`; a type without one still delivers to typed C++ subscribers, while delivery to an SV or byte
subscriber fails with `PublishError`. Pass another codec type as `C` to select a different byte
layout. The codec never changes the logical type tag.

C++ `encode<T>(v)` writes a fresh `std::vector<std::byte>`. A string longer than `UINT32_MAX`
bytes or a vector with more than `UINT32_MAX` elements throws `PublishError` with the
`shuttle: string length exceeds uint32 length limit` or
`shuttle: vector element count exceeds uint32 length limit` message. Allocation failure is the
usual `std::bad_alloc`. `decode<T>(bytes)` constructs a default `T`, decodes from a cursor at
offset 0, then requires the cursor to be at the end: trailing bytes throw
`DecodeError("shuttle: trailing extra bytes after decode")`. A truncated read, a vector count
larger than the remaining bytes, an unknown enum value with no valid representation, and a
malformed nested message throw `DecodeError`. For `std::string`, a declared length greater than
`remaining()` throws `DecodeError("shuttle: string length exceeds remaining bytes")`.

The type tag is independent of the codec and comes only from `TypeTag<T>`. C++
`type_tag_of<T>()` returns `TypeTag<T>::get()`: the built-in canonical names are `"i8"`, `"u8"`,
… `"i64"`, `"u64"`, `"f32"`, `"f64"`, `"bool"` and `"string"`; every other type defaults to
`typeid(T).name()`. `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` specialize `TypeTag<T>` to the
stringified struct name, which is the portable spelling and does not depend on which codec is
selected. A type without reflection still works on pure-C++ topics through its `typeid` spelling,
but that spelling is compiler-dependent and must not be used across a language boundary; a
`TypeTag<T>` specialization supplies a portable identity without writing a codec.

On the SV side `shuttle_type_tag #(T)::get()` performs the same lookup over a registry keyed by
`$typename(T)`. The registry pre-registers the native scalar spellings under the canonical C++
names (`byte` → `"i8"`, `byte unsigned` → `"u8"`, …, `bit` → `"bool"`, `string` → `"string"`;
`integer` also maps to `"i32"`). A reflected message class registers its `type_tag` (the
stringified class name) automatically in `shuttle_reflect_begin`. An enum or a hand-written type
outside reflection can register a portable type tag with `` `shuttle_register_type(T, "Tag") `` at
module or package scope, where `T` is a simple identifier. Registering the same type twice with the
same type tag is allowed; a conflicting type tag is fatal. A lookup of an unregistered type returns `""` from the
registry, and `get()` falls back to `$typename(T)`, which is enough for SV-internal delivery;
register a portable type tag when the same type must match the C++ side. Publisher,
mailbox and requester handles resolve the type tag from `T`, so they cannot be given a conflicting
spelling; SV subscriptions still pass the type tag as an explicit string because a sink is not
parameterized by the value type, and `"*"` selects every type.

On the SV side a reflected message class follows the codec-class convention generated by the
reflection macros: an optional `type_tag`, static `encode` and `decode`, plus the internal
`_codec_` dual-mode field function. The framework packs through the selected codec `C::encode`,
so a handle class can be null without dereferencing `this`; with no explicit `C`, the codec is the
class itself. `encode` / `decode` use the same `_codec_` field list as the message
class, so a hand-written whole-object codec can call them and add its own framing around the
fields. Built-in scalar codecs (`shuttle_codec_u8`, …, `shuttle_codec_string`) provide only `encode` and
`decode`; they are used as explicit codecs for native types, for example `shuttle_publisher
#(int, shuttle_codec_i32)`.

SV has no generated `unpack` method on reflected classes. Use `shuttle_packer #(T, C)::unpack`
to turn a payload byte array back into a value: `T` is the value type and `C` the codec type,
defaulting to `T` for a reflected class. `int v = shuttle_packer #(int, shuttle_codec_i32)::unpack(b);`
decodes a native value with an explicit codec; `UartTx tx = shuttle_packer #(UartTx)::unpack(b);`
uses the reflected class codec. The packer never sees the type tag.

A generic SV codec such as `shuttle_codec_enum #(E)`, `shuttle_codec_vec #(E, C)` or `shuttle_codec_ref #(T)` also
has no `type_tag`. Pass it as `C`; the payload type resolves to its registry type tag if it is a built-in
scalar or a reflected class, and otherwise to `$typename(T)`. Register a portable type tag separately
when the enum or hand-written type also crosses the C++ boundary. For an enum:

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
`shuttle_register_type(e8_t, "e8_t")
typedef shuttle_codec_enum #(e8_t) e8_codec;
shuttle_publisher #(e8_t, e8_codec) pub = new("demo.enum");
e8_t v = shuttle_packer #(e8_t, e8_codec)::unpack(bytes);
```

SV publisher, mailbox and requester handles resolve the type tag for `T` through
`shuttle_type_tag #(T)::get()`; they have no `TAG` template argument. A subscriber's type tag
argument is the type tag string itself, and `"*"` selects every type. The resolved type tag is never
empty, and `"*"` is rejected on a publication. The same codec type is used by
`shuttle_publisher`, `shuttle_requester`, `shuttle_mailbox` and `shuttle_packer`.

## Reflection macros

::: code-group

```cpp [C++]
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, MyCodec)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_REFLECT_END(Type)

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

```systemverilog [SystemVerilog]
`shuttle_reflect_begin(T)
  `shuttle_field(f, k)
  `shuttle_base(Base)
`shuttle_reflect_end
```

:::

The C++ three-piece form `SHUTTLE_REFLECT_BEGIN(Type)` / field entries / `SHUTTLE_REFLECT_END(Type)`
must appear at global scope after the complete definition of `Type`. It generates
`FieldsCodec<Type>`, a reusable field-list codec with `available = true`, `encode`, `decode_into`
and `decode`, and specializes `TypeTag<Type>` to the stringified type name; when
`FieldsCodec<Type>` is available it also makes the ordinary `Codec<Type>` surface available unless
the user supplies an explicit `Codec<Type>` specialization.
Field entries are evaluated in declaration order and encode with the writer/reader passed through
the generated functions. Up to 64 fields are supported.

- `SHUTTLE_FIELD(field)` uses `Codec<std::decay_t<decltype(field)>>` for that field.
- `SHUTTLE_FIELD_AS(field, MyCodec)` uses `MyCodec` instead; it can be a custom field codec
  class or a template specialization such as `shuttle::VectorCodec<std::uint16_t, MyCodec>`.
- `SHUTTLE_BASE(BaseType)` encodes and decodes the direct base subobject through
  `Codec<BaseType>`; the base must itself have a codec.

`SHUTTLE_REFLECT(Type, fields...)` is shorthand for `BEGIN` + one `SHUTTLE_FIELD` per field +
`END`. `SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` is shorthand for `BEGIN` +
`SHUTTLE_BASE(BaseType)` + one `SHUTTLE_FIELD` per field + `END`; it has a single public base and
requires at least one own field.

A field's byte layout is fixed by its codec type, not by its C++ declaration spelling. A field
codec must provide `available`, `encode(Writer&, const F&)` and `decode(Reader&)`; a missing or
unavailable codec fails at compile time.

The SV reflection block sits inside the class body and generates the message-class convention
shown above. Its entries:

- `` `shuttle_field(field, codec) `` names a codec class exposing the uniform
  `encode(ref byte q[$], input <type> v)` and
  `decode(const ref byte b[], ref int pos, output <type> v)` surface. Built-in scalar and vector
  codecs, their formal types and their C++ counterparts are in the shared
  [type mapping](#type-mapping).
- **Vectors** take a typed queue (`int unsigned samples[$]` with `shuttle_codec_vec_u32`); the field
  declaration must match the element type exactly. The generic form is
  `shuttle_codec_vec #(ElementType, ElementCodec)`: write `shuttle_codec_vec #(Inner, Inner)` for a custom
  class whose `Inner` exposes the codec surface, or pass a custom element codec. The
  `shuttle_codec_vec_u8` … `shuttle_codec_vec_string` aliases are typedef presets of this generic codec;
  reference queues use `shuttle_codec_vec_ref #(T)` (a preset of `shuttle_codec_vec #(T, shuttle_codec_ref #(T))`).
- **Enums** use `shuttle_codec_enum #(E)` directly as the codec type, and enum queues use
  `shuttle_codec_vec_enum #(E)` (a preset of `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`); see
  [Enums](#enums).
- `` `shuttle_base(Base) `` encodes/decodes the direct base subobject as a unit through the base's
  generated `encode` / `decode`; chains compose. The base must itself use the reflection macros.
- **Limits and failure.** SV's per-field macro has no arity cap, but the C++ `SHUTTLE_REFLECT`
  counterpart supports at most 64 fields and requires declaration order to match. Decoding
  malformed data is not safe to assume: a string length beyond the array triggers
  `$fatal(1, "shuttle_codec: string length out of bounds")`; other out-of-bounds accesses are not
  guarded (the codec defines a binary layout, not a validating parser). `decode` allocates a
  new object when the target handle is `null`.
- **VCS 2018.09 notes** (reflected in the codec design): `ref` formals require the exact type;
  `input`/`output` formals copy and accept assignment-compatible actuals; an untyped formal is not
  generic and silently becomes a 1-bit `logic`; functions cannot return unpacked arrays, so vector
  codecs fill an output queue; multi-line macro bodies need a backslash on every line except the
  last; class methods cannot be overloaded, which is why ref callbacks use distinct
  `invoke_ref` / `invoke_ref_nb` / `cleanup_ref` names.

## Custom codecs

`SHUTTLE_REFLECT` covers ordinary messages; most users never name `Writer` or `Reader` directly.
A hand-written `Codec<T>` specialization needs them because its `encode(Writer&, const T&)` and
`decode(Reader&)` methods read and write the encoded bytes through these support types. A
whole-object codec can delegate the field list to `FieldsCodec<T>::encode(w, obj)` and
`FieldsCodec<T>::decode_into(r, obj)`, then add its own framing around it. On the SV side any class
with `static function void encode(ref byte q[$], input T v)` and
`static function void decode(const ref byte b[], ref int pos, output T v)` can be a field codec
(`shuttle_field(field, MyCodec)`) or the element codec of `shuttle_codec_vec`; a whole-object
codec around a reflected class calls `T::encode(q, o)` and `T::decode(b, pos, o)`.

::: code-group

```cpp [C++]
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

```systemverilog [SystemVerilog]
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

:::

For a single field or container element, the C++ codec can be a smaller class with only the static
field-codec surface; it does not need to specialize `Codec<T>`.

C++ `Writer` appends values in big-endian order through `u8`, `u16`, `u32`, `u64` and `raw`;
`take` moves the accumulated buffer out, after which the writer is reusable. `reserve`, `size`
and `buf` only manage that buffer and are not required for a correct codec. `Reader` is
constructed from a byte vector or a pointer/length pair and consumes the stream through the
matching methods, with `eof` and `remaining` for cursor checks. Its input storage is non-owning,
so the caller must keep it alive for every read. Each read checks the remaining size before
advancing and throws `DecodeError("shuttle: decode out of bounds (byte stream too short)")` on
failure without advancing the cursor. Neither type suspends; an `encode` that hits a protocol
length limit throws `PublishError`.

## Object references (SystemVerilog only)

A reference is a field codec, not a separate messaging path: a reference frame carries a 4-byte
big-endian `u32` id, exactly like a reflected `logic [31:0]` field, and the id table is internal
to the owning side. `shuttle_codec_ref #(T)` is used like `shuttle_codec_u8`; a handle class uses the ordinary
reflection block and hands the whole handle to its only codec entry with
`` `shuttle_this(shuttle_codec_ref #(T)) ``. `shuttle_this(k)` is the whole-object counterpart of
`` `shuttle_base(T) ``: the codec receives the class handle instead of a member:

```systemverilog
class FObj;
  int unsigned hist[$];      // state an encoding cannot carry
  `shuttle_reflect_begin(FObj)
    `shuttle_this(shuttle_codec_ref #(FObj))
  `shuttle_reflect_end
endclass

shuttle_publisher #(FObj) pub = new ("demo.obj");
shuttle_mailbox #(FObj) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// sink: FObj got = shuttle_packer #(FObj)::unpack(payload);
// typed mailbox reader: item.value is already the decoded FObj.
shuttle_mailbox_item #(FObj) item;
if (box.try_recv(item)) begin
  FObj got = item.value;
end

// field inside a reflected value message:
class AskObj;
  FObj         obj;          // 4 bytes in the encoding
  logic [31:0] mode;
  `shuttle_reflect_begin(AskObj)
    `shuttle_field(obj, FObj)
    `shuttle_field(mode, shuttle_codec_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // unchanged
```

The class has the ordinary `type_tag`, `encode` and `decode` surface; decode a payload with
`shuttle_packer #(FObj)::unpack(payload)`.
A queue of handles uses `shuttle_codec_vec_ref #(T)`: each element is the ordinary 4-byte id, and a
null element is written as id 0. `shuttle_codec_ref #(T)` provides the two lifetime verbs,
`static function void free(T obj)` and `static function void clear()`:

- The type tag is the ordinary reflection type tag, the class name `"FObj"` here, registered when the
  reflection macro runs. `T` is used with the standard entries exactly as any other message
  type: `shuttle_publisher #(T, C)`, `shuttle_mailbox #(T, C)::new(topic, ...)`,
  `shuttle_subscribe*(pattern, sink, tag)` and
  `shuttle_requester #(TReq, TResp, CReq, CResp)` / a response publisher's `reply`. Handles
  resolve the type tag from `T` through `shuttle_type_tag #(T)::get()`; a subscription passes the type tag
  string explicitly (`T::type_tag` or `shuttle_type_tag #(T)::get()`), with the same spelling on
  both sides of a cross-language topic. The reference class exposes `encode` / `decode`, so `C`
  defaults to `T`; pass a different codec type to replace the byte layout.
- A sink receives raw `byte payload[]` and calls `shuttle_packer #(T)::unpack(payload)`; a
  cleanup hook gets the same payload and decodes it there. A typed mailbox decodes inside its
  nonblocking delivery callback, so its item already holds the `T` value (or handle) and the
  reader does not unpack.
- Multi-type receivers use one untyped sink and select the decoder arm on `meta.type_tag`; a raw
  `shuttle_mailbox_bytes` subscribes with `"*"` and queues raw bytes of every type tag. A typed
  mailbox is bound to one type tag by construction. There is no typed reference sink family and no reference
  publisher/mailbox/subscription flavour.
- A field inside a reflected message names `T` itself as its codec (`` `shuttle_field(obj, T) ``);
  no typedef is needed. Request/response uses the ordinary `shuttle_requester`, a plain sink and
  `shuttle_publisher::reply`, and may carry handles next to data this way.
- `shuttle_codec_ref #(T)::free(obj)` drops the binding for `obj`; call it once no in-flight frame
  still needs to decode that object. A frame whose id was freed resolves to `null` and logs
  an error when decoded (never a silent alias); encoding `null` logs an error and writes id `0`,
  which decodes back to `null`. `shuttle_codec_ref #(T)::clear()` drops every binding for `T`. There is
  no `alloc`, id→object lookup, id-table access or lookup DPI entry. `free` is named so because
  VCS 2018.09 reserves `release`.

The table, the encoding and the resolution stay in `sv/shuttle/codec.svh`; the broker never learns
about references, so name ∩ type targeting, triggers, ordering and cross-language routing behave
exactly as for a value frame. Codec generation is the same reflection mechanism as
the value form, so there is no reference-specific branch in the publisher, requester, mailbox or
subscription code.

## Enums (SystemVerilog)

`shuttle_codec_enum #(E)` is the generic field codec for an enum type `E`. Pass the specialization
directly to `shuttle_field`:

```systemverilog
typedef enum logic [7:0] { ModeIdle = 8'h01, ModeRun = 8'hfe } mode_t;

class Cmd;
  mode_t mode;
  `shuttle_reflect_begin(Cmd)
    `shuttle_field(mode, shuttle_codec_enum #(mode_t))
  `shuttle_reflect_end
endclass
```

A typedef is only a convenience when the same specialization is reused.

The codec reads the width from `$bits(E)` and encodes the enum's raw bits big-endian, so 8-,
16-, 32- and 64-bit base types work and negative enum values keep their two's-complement bytes.
A base width outside that set is rejected with
`$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")`. Decoding casts bits
back with `E'(bits)` and does not validate that the result is a declared enum member. For
cross-language messages, the SV enum base width must match the C++ `std::underlying_type_t<T>`
width.

An enum queue uses `shuttle_codec_vec_enum #(E)` (equivalently `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`).
It writes a big-endian `u32` element count followed by each element encoded through
`shuttle_codec_enum #(E)`, matching C++ `std::vector<Enum>`:

```systemverilog
class Batch;
  mode_t modes[$];
  `shuttle_reflect_begin(Batch)
    `shuttle_field(modes, shuttle_codec_vec_enum #(mode_t))
  `shuttle_reflect_end
endclass
```

## Payload helper (SystemVerilog)

`shuttle_frame_bytes_(output byte b[])` is the only payload-pull helper: it queries the current
dispatch context's payload length, allocates `b = new [n]`, and fills it. It is usable only inside
a `shuttle_sink::shuttle_invoke` / `shuttle_sink_nb::shuttle_invoke_nb` body (the single-active-process invariant),
not from an arbitrary SV process. Typed message classes use `shuttle_packer #(T)::unpack(payload)` instead.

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

```systemverilog
class ExtendedTx;
  logic [31:0] addr;
  logic [31:0] data;
  string       tag;
  `shuttle_reflect_begin(ExtendedTx)
    `shuttle_field(addr, shuttle_codec_u32)
    `shuttle_field(data, shuttle_codec_u32)
    `shuttle_field(tag, shuttle_codec_string)
  `shuttle_reflect_end
endclass
```

## Failures

| Condition | C++ | SystemVerilog |
|---|---|---|
| read past the end / truncated nested value | `DecodeError` from `Reader::*`, `decode<T>` | string length beyond the array: `$fatal`; other out-of-bounds accesses are not guarded |
| trailing bytes after the value | `DecodeError("shuttle: trailing extra bytes after decode")` | — |
| string > `UINT32_MAX` bytes or vector > `UINT32_MAX` elements | `PublishError` | — |
| type has no codec | compile-time `static_assert` | — |
| more than 64 reflected fields, missing field codec | compile time | — |
| derived type with no own fields, non-public/multiple base, base has no codec | compile time | — |
| custom field / element codec unavailable | compile time | — |
| enum base width outside 8/16/32/64 | — | `$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")` |

## Related

- [C++ reference](cpp.md) — headers and the C++ error model.
- [SystemVerilog reference](sv.md) — package units and SV conventions.

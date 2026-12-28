# Codecs, reflection and binary layout

C++ and SystemVerilog use one binary layout for every encoded value: frames that cross the language
boundary, payloads read by byte subscribers, and values stored in mailboxes. A type is encoded
through a codec type that is separate from the value type: a reflected struct or class lists its
fields in declaration order and names a codec per field; a custom whole-object codec wraps that
field list or replaces it; a class whose definition cannot be edited can list its fields in a
separate codec class with the external-codec macros. The C++ and SV spellings of the same concept
are shown side by side below. Message type identity is defined in [Type tags](typetag.md).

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
| reflected struct / class | `Codec<T>` (delegates to `FieldsCodec<T>`) | reflected class | reflected class |

All byte layouts use big-endian byte order. C++ picks the codec from the field type, so the C++
codec column is the `Codec<...>` that the field type selects and is normally left implicit; SV
names the codec on each field entry. Any 1/2/4/8-byte C++ integral type maps to the codec of that
width; the fixed-width types in the table are the portable spelling for cross-language messages.
SV codec formals are carriers: a field may use any assignment-compatible type of the same width
(for example `logic [31:0]` with `shuttle_codec_u32`), and the codec decides the encoding.

SV also has the object-reference field codec `shuttle_codec_ref #(T)`: it writes a 4-byte big-endian
`u32` id into the frame and resolves the id on the SV side; a reference queue uses
`shuttle_codec_vec_ref #(T)`. They have no C++ counterpart; see [Object references](#object-references).

### Object references (SystemVerilog) {#object-references}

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
  `shuttle_subscriber #(T)::sub*(pattern, sink)` or `shuttle_subscribe_bytes*(pattern, sink)`, and
  `shuttle_requester #(TReq, TResp, CReq, CResp)` / a response publisher's `reply`. Every SV entry
  resolves its tag from its value-type parameter through `shuttle_type_tag #(T)::get()` rather than
  from a tag argument; the requester uses `TReq` for requests and `TResp` for its response
  subscription, and codec parameters do not set the tag. Raw byte entries have no type filter. The same tag spelling is
  used on both sides of a cross-language topic. The reference class exposes `encode` / `decode`, so `C`
  defaults to `T`; pass a different codec type to replace the byte layout.
- A sink receives raw `byte payload[]` and calls `shuttle_packer #(T)::unpack(payload)`; a
  cleanup hook gets the same payload and decodes it there. A typed mailbox decodes inside its
  nonblocking delivery callback, so its item already holds the `T` value (or handle) and the
  reader does not unpack.
- Multi-type receivers use one untyped sink and select the decoder arm on `meta.type_tag`; a raw
  `shuttle_mailbox_bytes` uses the raw byte entries and queues raw bytes of every type tag. A typed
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

### Enums (SystemVerilog) {#enums}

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
layout.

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

Every entry parameterized by a value type resolves each type tag from its value-type parameter:
C++ through `TypeTag<T>`, SV through `shuttle_type_tag #(T)::get()`. Raw byte entries have no type
filter. See [Type tags](typetag.md).

On the SV side a reflected message class follows the codec-class convention generated by the
reflection macros: an optional `type_tag`, static `encode` and `decode`, plus the internal
`_codec_` dual-mode field function. The framework packs through the selected codec `C::encode`,
so a handle class can be null without dereferencing `this`; with no explicit `C`, the codec is the
class itself. An external codec generated with `` `shuttle_codec_begin(C, T) `` exposes the
same `encode` / `decode` surface without `type_tag`; select it explicitly by passing `C`.
`encode` / `decode` use the same `_codec_` field list as the message
class, so a hand-written whole-object codec can call them and add its own framing around the
fields. Built-in scalar codecs (`shuttle_codec_u8`, …, `shuttle_codec_string`) provide only `encode` and
`decode`; they are used as explicit codecs for native types, for example `shuttle_publisher
#(int, shuttle_codec_i32)`.

SV has no generated `unpack` method on reflected classes. Use `shuttle_packer #(T, C)::unpack`
to turn a payload byte array back into a value: `T` is the value type and `C` the codec type,
defaulting to `T` for a reflected class. `int v = shuttle_packer #(int, shuttle_codec_i32)::unpack(b);`
decodes a native value with an explicit codec; `UartTx tx = shuttle_packer #(UartTx)::unpack(b);`
uses the reflected class codec. The packer never sees the type tag.

Pass generic codecs such as `shuttle_codec_enum #(E)`, `shuttle_codec_vec #(E, C)` and
`shuttle_codec_ref #(T)` as `C`; an enum or hand-written type that crosses the C++ boundary
needs `shuttle_register_type` (see [Type tags](typetag.md)). For an enum:

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
typedef shuttle_codec_enum #(e8_t) e8_codec;
shuttle_publisher #(e8_t, e8_codec) pub = new("demo.enum");
e8_t v = shuttle_packer #(e8_t, e8_codec)::unpack(bytes);
```

`shuttle_publisher #(T, C)`, `shuttle_requester #(TReq, TResp, CReq, CResp)`,
`shuttle_mailbox #(T, C)` and `shuttle_packer #(T, C)` use the same codec type. See [Type tags](typetag.md)
for how typed entries obtain their type tags.

## Reflection macros

::: code-group

```cpp [C++]
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, MyCodec)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_REFLECT_END

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

```systemverilog [SystemVerilog]
`shuttle_reflect_begin(T)
  `shuttle_field(f, k)
  `shuttle_base(Base)
`shuttle_reflect_end

`shuttle_codec_begin(C, T)
  `shuttle_field(f, k)
  `shuttle_codec_base(Base, K)
`shuttle_codec_end
```

:::

The C++ three-piece form `SHUTTLE_REFLECT_BEGIN(Type)` / field entries / `SHUTTLE_REFLECT_END`
must appear at global scope after the complete definition of `Type`. It generates
`FieldsCodec<Type>`, a reusable field-list codec with `available = true`, `encode`, `decode_into`
and `decode`, and specializes `TypeTag<Type>` to the stringified type name (see
[Type tags](typetag.md)); when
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
  [built-in codecs](#built-in-codecs).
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
- **External codecs.** A class that cannot carry macros (for example a third-party class) gets its
  field list in a separate class `C` using `` `shuttle_codec_begin(C, T) `` / `` `shuttle_codec_end ``.
  `C` exposes the same `encode` / `decode` surface and works as a field codec, as the `C` parameter
  of `shuttle_publisher` / `shuttle_packer` / `shuttle_requester` / `shuttle_mailbox`, and as a
  `shuttle_codec_vec` element codec; fields of `T` named by `shuttle_field` must be visible to `C`
  (public, the SV default). The macros generate and register no `type_tag`: supply a portable tag
  separately with `` `shuttle_register_type `` or rely on the `$typename(T)` fallback.
  `` `shuttle_codec_base(Base, K) `` encodes/decodes the direct base subobject through `K`, where
  `K` is `Base`'s reflection-generated or external codec.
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

```systemverilog
class VendorCodec;
  `shuttle_codec_begin(VendorCodec, VendorMsg)
    `shuttle_field(code, shuttle_codec_u16)
    `shuttle_field(label, shuttle_codec_string)
  `shuttle_codec_end
endclass
```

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

- [Type tags](typetag.md) — logical type identity, `TypeTag<T>` and the SV type tag registry.
- [C++ reference](cpp.md) — headers and the C++ error model.
- [SystemVerilog reference](sv.md) — package units and SV conventions.

# Reflection macros

Reflection macros define a value message from one field list in each language. One list produces
the codec surface and the portable type tag: C++ specializes `Codec<Type>` and `TypeTag<Type>`;
SystemVerilog emits the static `encode` / `decode` functions and registers its type tag in the registry.
The bytes are described in [Codecs](codec.md); the identity is described in [Type tags](typetag.md).
A hand-written whole-object codec uses only the codec interface.

## C++ reflection

```cpp
#define SHUTTLE_REFLECT_BEGIN(Type)
  #define SHUTTLE_FIELD(field)
  #define SHUTTLE_FIELD_AS(field, MyCodec)
  #define SHUTTLE_BASE(BaseType)
  #define SHUTTLE_BASE_AS(BaseType, MyCodec)
#define SHUTTLE_REFLECT_END

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

The C++ three-piece form `SHUTTLE_REFLECT_BEGIN(Type)` / field entries / `SHUTTLE_REFLECT_END`
must appear at global scope after the complete definition of `Type`. It generates a
`Codec<Type>` specialization with `available = true`, `encode` and `decode`, and specializes
`TypeTag<Type>` to the stringified type name (see [Type tags](typetag.md)). Field entries are
evaluated in declaration order and encode with the writer/reader passed through the generated
functions. An alternative layout is a separate codec class selected through `C`, not another
`Codec<Type>` specialization.

- `SHUTTLE_FIELD(field)` uses `Codec<std::decay_t<decltype(field)>>` for that field.
- `SHUTTLE_FIELD_AS(field, MyCodec)` uses `MyCodec` instead; it can be a custom field codec
  class or a template specialization such as `shuttle::VectorCodec<std::uint16_t, MyCodec>`.
- `SHUTTLE_BASE(BaseType)` encodes and decodes the direct base subobject through
  `Codec<BaseType>`; the base must itself have a codec.
- `SHUTTLE_BASE_AS(BaseType, MyCodec)` uses `MyCodec` instead of `Codec<BaseType>`; use it when
  the base's codec is a separate external or hand-written class, or when the base needs another
  layout.

`SHUTTLE_REFLECT(Type, fields...)` is shorthand for `BEGIN` + one `SHUTTLE_FIELD` per field +
`END`. `SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` is shorthand for `BEGIN` +
`SHUTTLE_BASE(BaseType)` + one `SHUTTLE_FIELD` per field + `END`; it has a single public base and
requires at least one own field. The variadic shorthands accept at most 64 listed fields; the
three-piece `SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_REFLECT_END` form has no fixed
field-count limit.

A field's byte layout is fixed by its codec type, not by its C++ declaration spelling. A field
or base codec must provide `available`, `encode(Writer&, const T&)` and `decode(Reader&)`; a
missing or unavailable codec fails at compile time.

```cpp
struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

struct ExtendedTx : UartTx {
  std::string tag;
};
SHUTTLE_REFLECT_BEGIN(ExtendedTx)
  SHUTTLE_BASE(UartTx)
  SHUTTLE_FIELD(tag)
SHUTTLE_REFLECT_END
// Shorthand: SHUTTLE_REFLECT_DERIVED(ExtendedTx, UartTx, tag)

// Type tag is "ExtendedTx"; reflection generates Codec<ExtendedTx> (decode default-constructs).
shuttle::Publisher<ExtendedTx> pub("uart0.tx");
pub.publish_serial(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
```

## SystemVerilog reflection {#systemverilog-reflection}

SV reflection macros have two forms: the class-body form describes a message class, and the
external form generates a codec class outside a type.

### Class-body form

```systemverilog
`shuttle_reflect_this(T)

`shuttle_reflect_begin(T)
  `shuttle_field(f, k)
  `shuttle_base(Base, K)
`shuttle_reflect_end
```

The class-body form sits inside the message class body and generates the message-class
convention: automatic type-tag registration (see [Type tags](typetag.md)), static `encode` and
`decode`, and, for the field-list form, the internal `_codec_` dual-mode field function. The
framework packs through the selected codec `C::encode`, so a handle class can be null without
dereferencing `this`; with no explicit `C`, the codec is the class itself. Field-list entries
(the external form uses the same entries):

- `` `shuttle_field(field, codec) `` names a codec class exposing the uniform
  `encode(ref byte q[$], input <type> v)` and
  `decode(const ref byte b[], ref int pos, output <type> v)` surface. Built-in scalar and vector
  codecs, their formal types and their C++ counterparts are in the shared
  [built-in codecs](codec.md#built-in-codecs).
- **Vectors** take a typed queue (`int unsigned samples[$]` with `shuttle_codec_vec_u32`); the field
  declaration must match the element type exactly. The generic form is
  `shuttle_codec_vec #(ElementType, ElementCodec)`: write `shuttle_codec_vec #(Inner, Inner)` for a custom
  class whose `Inner` exposes the codec surface, or pass a custom element codec. The
  `shuttle_codec_vec_u8` … `shuttle_codec_vec_string` aliases are typedef presets of this generic codec;
  reference queues use `shuttle_codec_vec_ref #(T)` (a preset of `shuttle_codec_vec #(T, shuttle_codec_ref #(T))`).
- **Enums** use `shuttle_codec_enum #(E)` directly as the codec type, and enum queues use
  `shuttle_codec_vec_enum #(E)` (a preset of `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`); see
  [Enums](codec.md#enums).
- `` `shuttle_reflect_this(T) `` reflects a handle class as an object reference: a one-piece form
  at class scope that replaces the begin/end block and registers the type tag plus the standard
  `encode` / `decode` surface, encoding the whole object through `shuttle_codec_ref #(T)`. It has no field
  entries and is not combined with `shuttle_field` / `shuttle_base`.
- `` `shuttle_base(Base, K) `` encodes/decodes the direct base subobject as a unit through the
  base's codec `K`; chains compose. Write `K` as `Base` when the base itself uses the reflection
  macros, or name a separate external or hand-written codec otherwise.

SV's per-field macro has no arity cap; declaration order remains the cross-language contract.
Field-list `decode` allocates a new object when the target handle is `null`;
`shuttle_reflect_this` has no field list and resolves the handle through the reference codec,
which may return `null`.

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

### External codec form

```systemverilog
`shuttle_reflect_external_begin(T, C)
  `shuttle_field(f, k)
  `shuttle_base(Base, K)
`shuttle_reflect_external_end
```

The external form exists for a type whose definition cannot be changed or should stay free of
reflection macros, such as a third-party class. It sits at module or package scope, outside `T`,
and generates a complete codec class `C` from the same field-list entries. `C` registers `T`'s
tag automatically, exposes the same `encode` / `decode` surface as a reflected class, and works
as a field codec, as the `C` parameter of `shuttle_publisher` / `shuttle_packer` /
`shuttle_requester` / `shuttle_mailbox`, and as a `shuttle_codec_vec` element codec. Fields of
`T` named by `shuttle_field` must be visible to `C` (public, the SV default).

```systemverilog
`shuttle_reflect_external_begin(VendorMsg, VendorCodec)
  `shuttle_field(code, shuttle_codec_u16)
  `shuttle_field(label, shuttle_codec_string)
`shuttle_reflect_external_end
```

## Failures {#failures}

| Condition | Failure |
|---|---|
| a field codec is missing | C++ compile time |
| derived type with no own fields, a non-public or multiple base, or a base without a codec | C++ compile time |
| decoding malformed data: a string length beyond the array | SV `$fatal(1, "shuttle_codec: string length out of bounds")`; other out-of-bounds accesses are not guarded (the codec defines a binary layout, not a validating parser) |

## Related

- [Type tags](typetag.md) — logical type identity, `TypeTag<T>` and the SV type tag registry.
- [Codecs](codec.md) — built-in codecs, binary layout, custom codecs and object references.

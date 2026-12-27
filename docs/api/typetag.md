# Type tags

A **type tag** is the logical identity of a message type: a string the broker binds to a topic and
carries in every frame's metadata. A topic binds one type tag, typed subscriptions filter by it, and
C++ and SystemVerilog agree on the same string for cross-language delivery. The type tag is separate
from the [codec](codec.md): the codec decides how a value becomes bytes, while the type tag decides
which value type a topic and a subscription refer to.

## C++ type tags {#cpp-type-tags}

```cpp
template <typename T, typename Enable = void>
struct TypeTag {
  static std::string get();
};

template <typename T>
std::string type_tag_of();
```

`type_tag_of<T>()` returns `TypeTag<T>::get()`. Built-in specializations supply the canonical names:

| C++ type | Type tag |
|---|---|
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `"i8"` / `"i16"` / `"i32"` / `"i64"` |
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `"u8"` / `"u16"` / `"u32"` / `"u64"` |
| `float` / `double` | `"f32"` / `"f64"` |
| `bool` | `"bool"` |
| `std::string` | `"string"` |

Any other integral type maps by its width and signedness to the matching name above, so the fixed-width
types are the portable spelling. Every other type defaults to `typeid(T).name()`.

`SHUTTLE_REFLECT` and `SHUTTLE_REFLECT_DERIVED` specialize `TypeTag<T>` to the stringified type name;
that spelling is portable and does not depend on the selected codec. A type without reflection still
works on pure-C++ topics through its `typeid` spelling, but that spelling is compiler-dependent and
must not cross a language boundary. Specialize `TypeTag<T>` to supply a portable identity without
writing a codec:

```cpp
template <>
struct shuttle::TypeTag<BusId> {
  static std::string get() { return "BusId"; }
};
```

C++ entries (`Publisher<T, C>`, `subscribe<T, C>`, `Requester<TReq, TResp, CReq, CResp>`,
`serve<TReq, TResp, CReq, CResp>` and `mailbox<T, C>`) resolve the type tag from `T`; the codec
parameter `C` never changes it. `subscribe_bytes` and `mailbox_bytes` have no type filter and no type
tag.

## SystemVerilog type tags {#sv-type-tags}

```systemverilog
class shuttle_type_tag #(type T = int);
  static function automatic string get();
endclass

`shuttle_register_type(T, "Tag")
```

`shuttle_type_tag #(T)::get()` looks up a registry keyed by `$typename(T)`. The registry pre-registers
the native scalar spellings under the canonical C++ names:

| SV type | Type tag |
|---|---|
| `byte` | `"i8"` |
| `byte unsigned` | `"u8"` |
| `shortint` | `"i16"` |
| `shortint unsigned` | `"u16"` |
| `int`, `integer` | `"i32"` |
| `int unsigned` | `"u32"` |
| `longint` | `"i64"` |
| `longint unsigned` | `"u64"` |
| `shortreal` | `"f32"` |
| `real` | `"f64"` |
| `bit` | `"bool"` |
| `string` | `"string"` |

A reflected message class declares `localparam string type_tag = "<class name>"` and registers it
automatically in `shuttle_reflect_begin`. An enum or hand-written type outside reflection can register
a portable tag with `` `shuttle_register_type(T, "Tag") `` at module or package scope; `T` must be a
simple identifier. Registering the same type with the same tag again is allowed. An empty tag is fatal,
and a different tag for an already registered type is fatal.

A lookup of an unregistered type returns `""` from the registry, and `get()` falls back to
`$typename(T)`. That fallback is enough for SV-internal delivery; registering a portable type tag is
what lets the same type match the C++ side. `shuttle_publisher`, `shuttle_mailbox` and
`shuttle_requester` handles resolve the type tag from `T` and take no separate tag argument. SV
subscriptions still pass the type tag string explicitly because a sink is not parameterized by the
value type, and `"*"` selects every type.

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
`shuttle_register_type(e8_t, "e8_t")

string tag = shuttle_type_tag #(e8_t)::get();  // "e8_t"
```

A generic SV codec such as `shuttle_codec_enum #(E)`, `shuttle_codec_vec #(E, C)` or
`shuttle_codec_ref #(T)` carries no `type_tag`. The tag belongs to the value type, so an enum or
hand-written type that crosses the C++ boundary needs `shuttle_register_type` in addition to its
codec.

## Type tags and codecs {#type-tags-and-codecs}

The type tag is independent of the byte layout. Changing `C` changes the bytes but never the logical
type identity, and a type without an available codec still has a type tag: it works on typed C++
subscriptions, while delivery to an SV or byte subscriber fails with `PublishError`. The tag travels
in frame metadata (`Meta::type_tag`), never in payload bytes, and `shuttle_packer` never sees it.

A receiver that accepts multiple type tags uses one untyped SV sink subscribed with `"*"` and selects
the decoder arm from `meta.type_tag`; see [Frame metadata](publish.md#frame-metadata) and
[Codecs, reflection and binary layout](codec.md).

## Failures {#failures}

| Condition | C++ | SystemVerilog |
|---|---|---|
| registry registration with an empty tag | — | `$fatal(1, "shuttle: type tag for %s must not be empty", ...)` |
| registry registration with a different tag for the same type | — | `$fatal(1, "shuttle: type tag conflict for %s: '%s' vs '%s'", ...)` |
| subscription registration with an empty type tag | — | returns `null`, logs an error; no silent wildcard |
| publication with an empty or `"*"` type tag | — | rejected at the DPI boundary |

## Related

- [Codecs, reflection and binary layout](codec.md) — binary layout, reflection macros and codecs.
- [Publishing and subscribing](publish.md) — topic binding, frame metadata and subscriptions.
- [Concepts](../concepts.md#topic-and-type-tag) — topic and type-tag semantics.

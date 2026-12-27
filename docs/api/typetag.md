# Type tags

A **type tag** is the logical identity of a message type: a string the broker binds to a topic and
carries in every frame's metadata. A topic binds one type tag, typed subscriptions filter by it, and
C++ and SystemVerilog agree on the same string for cross-language delivery.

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

Any integral type except `bool` maps by its width and signedness to the matching name above, including
`int`, `long`, `short` and their unsigned forms. The fixed-width types in the table are the portable
spelling: when a platform has 32-bit `int` and 64-bit `long`, `int` maps to `"i32"` and `long` to
`"i64"`; a 32-bit `long` maps to `"i32"`. Every other type defaults to `typeid(T).name()`.

`SHUTTLE_REFLECT` and `SHUTTLE_REFLECT_DERIVED` specialize `TypeTag<T>` to the stringified type name;
that spelling is portable. A type without reflection still
works on pure-C++ topics through its `typeid` spelling, but that spelling is compiler-dependent and
must not cross a language boundary. Specialize `TypeTag<T>` to supply a portable identity:

```cpp
template <>
struct shuttle::TypeTag<BusId> {
  static std::string get() { return "BusId"; }
};
```

C++ entries resolve each type tag from its value-type parameter: `Publisher<T, C>`,
`subscribe<T, C>` and `mailbox<T, C>` use `T`; `Requester<TReq, TResp, CReq, CResp>` and
`serve<TReq, TResp, CReq, CResp>` use `TReq` for requests and `TResp` for responses. Codec
parameters do not affect the tag. `subscribe_bytes` and `mailbox_bytes` have no type filter and no
type tag.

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

An unregistered type falls back to `$typename(T)`. That fallback is enough for SV-internal delivery;
registering a portable type tag is what lets the same type match the C++ side. Every SV entry
resolves its tag from a value-type parameter instead of receiving one: `shuttle_publisher #(T, C)`
and `shuttle_mailbox #(T, C)` take the tag of `T`, `shuttle_subscriber #(T)` resolves the same tag,
and `shuttle_requester #(TReq, TResp, CReq, CResp)` uses `TReq` for its requests and `TResp` for its
response subscription. The codec parameters `C`, `CReq` and `CResp` do not affect the tag. The raw
byte entries `shuttle_subscribe_bytes*` have no type filter. Typing a subscription sets its filter,
not its callback payload: a `shuttle_subscriber #(T)` sink still receives raw payload bytes and
metadata.

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
`shuttle_register_type(e8_t, "e8_t")

string tag = shuttle_type_tag #(e8_t)::get();  // "e8_t"
```

## Type tags in frames {#type-tags-in-frames}

The tag travels in frame metadata (`Meta::type_tag`), never in payload bytes, and `shuttle_packer`
never sees it. A type with no available codec can still be published and consumed by typed C++
subscribers, while delivery to an SV or byte subscriber fails with `PublishError`.

A receiver that accepts multiple type tags uses a raw byte entry: C++ `subscribe_bytes` with a
`cb(const std::vector<std::byte>&, const Meta&)` callback, or an untyped SV sink registered through
`shuttle_subscribe_bytes` or `shuttle_subscribe_bytes_nb`; it selects the decoder arm from
`meta.type_tag`. See [Frame metadata](publish.md#frame-metadata) and
[Codecs, reflection and binary layout](codec.md).

## Failures {#failures}

| Condition | C++ | SystemVerilog |
|---|---|---|
| `shuttle_register_type` registration with an empty tag | — | `$fatal(1, "shuttle: type tag for %s must not be empty", ...)` |
| registering the same type again with a different tag | — | `$fatal(1, "shuttle: type tag conflict for %s: '%s' vs '%s'", ...)` |
| empty type tag on a subscription DPI call | — | returns `null`, logs an error; no user-facing SV entry can supply one (raw byte entries send `"*"`) |
| empty or `"*"` type tag on a publication DPI call | — | rejected at the DPI boundary |

All four checks exist only on the SV side. C++ has no tag registry and no DPI boundary, and C++
entries do not validate the string returned by `TypeTag<T>::get()`.

## Related

- [Codecs, reflection and binary layout](codec.md) — binary layout, reflection macros and codecs.
- [Publishing and subscribing](publish.md) — topic binding, frame metadata and subscriptions.
- [Concepts](../concepts.md#topic-and-type-tag) — topic and type-tag semantics.

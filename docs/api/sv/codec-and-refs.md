# Codec and object references

## Object references

A reference is a field codec, not a separate messaging path: a reference frame carries a 4-byte
big-endian `u32` id, exactly like a reflected `logic [31:0]` field, and the id table is internal
to the owning side. `shuttle_ref #(T)` is used like `shuttle_u8`; a handle class uses the ordinary
reflection block and hands the whole handle to its only codec entry with
`` `shuttle_this(shuttle_ref #(T)) ``. `shuttle_this(k)` is the whole-object counterpart of
`` `shuttle_base(T) ``: the codec receives the class handle instead of a member:

```systemverilog
class FObj;
  int unsigned hist[$];      // state an encoding cannot carry
  `shuttle_reflect_begin(FObj)
    `shuttle_this(shuttle_ref #(FObj))
  `shuttle_reflect_end
endclass

shuttle_publisher #(FObj) pub = new ("demo.obj");
shuttle_mailbox #(FObj) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// sink: FObj got = FObj::unpack(payload);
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
    `shuttle_field(mode, shuttle_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // unchanged
```

The class has the ordinary `type_tag`, `pack`, `pack_obj`, `unpack_into` and `unpack` surface;
`shuttle_ref #(T)` provides the two lifetime verbs, `static function void free(T obj)` and
`static function void clear()`:

- The tag is the ordinary reflection tag, the class token `"FObj"` here. `T` is used with the
  standard entries exactly as any other message type: `shuttle_publisher #(T)`,
  `shuttle_mailbox #(T)::new(topic, ...)`, `shuttle_subscribe*(topic, sink, T::type_tag)`
  and `shuttle_requester #(TReq, TResp)` / a response publisher's `reply`. A cross-language peer
  must use that same tag spelling (or filter it on the subscription side); there is no separate
  tag override on the handle form.
- A sink receives raw `byte payload[]` and calls `T::unpack(payload)`; a cleanup hook gets the
  same payload and decodes it there. A typed mailbox decodes inside its nonblocking delivery
  callback, so its item already holds the `T` value (or handle) and the reader does not unpack.
- Multi-type receivers use one untyped sink and select the decoder arm on `meta.type_tag`; a raw
  `shuttle_mailbox_bytes` subscribes with `"*"` and queues raw bytes of every tag. A typed
  mailbox is single-tag by construction. There is no typed reference sink family and no reference
  publisher/mailbox/subscription flavour.
- A field inside a reflected message names `T` itself as its codec (`` `shuttle_field(obj, T) ``);
  no typedef is needed. Request/response uses the ordinary `shuttle_requester`, a plain sink and
  `shuttle_publisher::reply`, and may carry handles next to data this way.
- `shuttle_ref #(T)::free(obj)` drops the binding for `obj`; call it once no in-flight or retained
  frame still needs to decode that object. A frame whose id was freed resolves to `null` and logs
  an error when decoded (never a silent alias); encoding `null` logs an error and writes id `0`,
  which decodes back to `null`. `shuttle_ref #(T)::clear()` drops every binding for `T`. There is
  no `alloc`, id→object lookup, id-table access or lookup DPI entry. `free` is named so because
  VCS 2018.09 reserves `release`.

The table, the encoding and the resolution stay in `sv/shuttle/codec.svh`; the broker never learns
about references, so name ∩ type targeting, retained replay, triggers, ordering and cross-language
routing behave exactly as for a value frame. Codec generation is the same reflection mechanism as
the value form, so there is no reference-specific branch in the publisher, requester, mailbox or
subscription code.

## Codec

The SV codec is byte-for-byte compatible with `<shuttle/codec.hpp>`:

- fields encode in declaration order, no names or padding;
- integers are big-endian by width; signed values are two's complement;
- `shortreal` / `real` use IEEE-754 bits, big-endian;
- `bool` is one byte `0`/`1`;
- `string` is a big-endian `u32` byte count followed by bytes;
- vectors (`T x[$]`) are a big-endian `u32` element count followed by elements;
- nested reflected classes expand recursively inline, with no length prefix;
- enums are encoded by their base width through a shim codec; the SV base width must match the
  C++ underlying type.

SV packing uses `{>>{...}}` (declaration order), never `{<<{...}}`.

### Reflected message class

`` `shuttle_reflect_begin(T) `` / `` `shuttle_field(f, k) `` / `` `shuttle_base(Base) `` /
`` `shuttle_reflect_end `` generate the message-class convention expected by
`shuttle_publisher #(T)` and the nested-codec surface:

```systemverilog
class Txn;
  logic [31:0] addr;
  string       tag;
  `shuttle_reflect_begin(Txn)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(tag, shuttle_string)
  `shuttle_reflect_end
endclass

class Derived extends Base;
  `shuttle_reflect_begin(Derived)
    `shuttle_base(Base)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

The macros generate:

- `localparam string type_tag = "T"` (the stringified class name; must equal the C++ struct name
  for cross-language delivery);
- `function void pack(output byte q[$])`;
- `static function T unpack(const ref byte b[])` (whole frame, for sinks);
- `static function void pack_obj(ref byte q[], input T o)`;
- `static function void unpack_into(const ref byte b[], ref int pos, ref T o)`;
- the internal `_codec_` dual-mode field function.

A handle class used as an object reference uses the same three-piece block with
`` `shuttle_this(shuttle_ref #(T)) `` as its only entry; `shuttle_this(k)` passes the whole
handle to codec `k` instead of a member. See [Object references](#object-references).

`shuttle_field(field, codec)` names a codec class exposing the uniform surface
`pack_obj(ref byte q[$], input <type> v)` and
`unpack_into(const ref byte b[], ref int pos, output <type> v)`. Built-in scalar codecs:

| Codec | SV type |
|---|---|
| `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | unsigned `byte` / `shortint` / `int` / `longint` |
| `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | signed same widths |
| `shuttle_f32` / `shuttle_f64` | `shortreal` / `real` |
| `shuttle_bool` | `bit` |
| `shuttle_string` | `string` |
| `shuttle_vec_u8` … `shuttle_vec_u64`, `shuttle_vec_i8` … `shuttle_vec_i64`, `shuttle_vec_f32`, `shuttle_vec_f64`, `shuttle_vec_bool`, `shuttle_vec_string` | typed queue of the matching element |

- **Vectors** take a typed queue (`int unsigned samples[$]` with `shuttle_vec_u32`); the field
  declaration must match the element type exactly. For a custom class vector, write a shim codec
  named `shuttle_vec_Inner` with `pack_obj(ref byte q[$], input Inner v[$])` and
  `unpack_into(const ref byte b[], ref int pos, output Inner v[$])`, writing a `u32` count and
  then each element through `Inner::pack_obj` / `Inner::unpack_into`.
- **Enums** need a one-line per-enum shim codec: `pack_obj(ref byte q[$], input int unsigned v)`
  using `shuttle_u32::pack_obj`, and `unpack_into(const ref byte b[], ref int pos, output my_e v)`
  using `shuttle_u32::unpack_into` then `v = my_e'(t)` (SV macros cannot emit the required cast).
- **`shuttle_base(Base)`** encodes/decodes the direct base subobject as a unit through the base's
  generated `pack_obj` / `unpack_into`; chains compose. The base must itself use the reflection
  macros.
- **Limits and failure.** SV's per-field macro has no arity cap, but the C++ `SHUTTLE_REFLECT`
  counterpart supports at most 64 fields and requires declaration order to match. Decoding
  malformed data is not safe to assume: a string length beyond the array triggers
  `$fatal(1, "shuttle_codec: string length out of bounds")`; other out-of-bounds accesses are not
  guarded (the codec is a wire contract, not a validating parser). `unpack_into` allocates a new
  object when the target handle is `null`.
- **VCS 2018.09 notes** (reflected in the codec design): `ref` formals require the exact type;
  `input`/`output` formals copy and accept assignment-compatible actuals; an untyped formal is not
  generic and silently becomes a 1-bit `logic`; functions cannot return unpacked arrays, so vector
  codecs fill an output queue; multi-line macro bodies need a backslash on every line except the
  last; class methods cannot be overloaded, which is why ref callbacks use distinct
  `invoke_ref` / `invoke_ref_nb` / `cleanup_ref` names.

### Payload helper

`shuttle_frame_bytes_(output byte b[])` is the only payload-pull helper: it queries the current
dispatch context's payload length, allocates `b = new [n]`, and fills it. It is usable only inside
a `shuttle_sink::invoke` / `shuttle_sink_nb::invoke_nb` body (the single-active-process invariant),
not from an arbitrary SV process. Typed message classes use their own `unpack(payload)` instead.

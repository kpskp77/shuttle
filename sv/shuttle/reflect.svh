// shuttle_reflect_begin/shuttle_field/shuttle_this/shuttle_reflect_end — the SV-side
// message-codec generator; see sv/shuttle/codec.svh for the codec surface and
// byte layout these macros generate against.
`ifndef SHUTTLE_REFLECT_SVH
`define SHUTTLE_REFLECT_SVH

// ── Reflection: generate the codec inside a message class ───────────────
//
// A value message uses the three-piece form (begin/field/end); a class used as an
// object reference uses the same form, with `shuttle_this(shuttle_ref #(T))
// as its only entry. The macro-generated encode / decode functions are the
// reusable field-list codec: a hand-written whole-object codec can call
// T::encode / T::decode inside its own encode / decode.
//
//   class Txn;
//     logic [31:0] addr;
//     string       tag;
//     `shuttle_reflect_begin(Txn)
//       `shuttle_field(addr, shuttle_u32)
//       `shuttle_field(tag, shuttle_string)
//     `shuttle_reflect_end
//   endclass
//
// BEGIN opens a single dual-mode `_codec_` (packing switch) and emits the
// message-class convention shuttle_publisher #(T) expects (type_tag / pack / unpack)
// plus the codec-surface entry points used when this class is a nested field
// of another message (encode / decode). Each FIELD is one (field,
// codec) pair; the codec token must name a class exposing the uniform codec
// (sv/shuttle/codec.svh builtins, another reflected message, or shuttle_ref #(T)).
// `shuttle_this(k)` passes the whole object to `k` instead of a member; it is the
// whole-object counterpart of `shuttle_base(T)`.
//
// Why one dual-mode function instead of separate pack/unpack lists: SV has no
// variadic macros, so a per-arity codec body macro would cap field counts
// (REFLECT1..8 used to); per-field FIELD macros have no arity at all. The
// `packing` bit keeps every field written once and lets the compiler fold the
// dead branch. Multi-line macro bodies: every line but the last ends with a
// backslash (VCS 2018 note in sv/shuttle/codec.svh).
//
// _codec_ formals are a fixed convention shared by the three macros:
//   q       ref byte q[$]        pack target (unused while unpacking)
//   b       const ref byte b[]   frame source (unused while packing)
//   pos     ref int pos          unpack cursor (monotonic)
//   o       ref T o              target object (allocated if null)
//   packing bit                  1 = pack this field, 0 = unpack it
`define shuttle_reflect_begin(T) \
localparam string type_tag = `"T`"; \
static function automatic void encode(ref byte q[$], input T o); \
  byte b_[]; \
  int pos_ = 0; \
  T::_codec_(q, b_, pos_, o, 1'b1); \
endfunction \
static function automatic void decode(const ref byte b[], ref int pos, ref T o); \
  byte q_[$]; \
  if (o == null) o = new(); \
  T::_codec_(q_, b, pos, o, 1'b0); \
endfunction \
function automatic void pack(output byte q[$]); \
  q.delete(); \
  T::encode(q, this); \
endfunction \
static function automatic T unpack(const ref byte b[]); \
  T o = new(); \
  int pos = 0; \
  T::decode(b, pos, o); \
  return o; \
endfunction \
static function automatic void _codec_(ref byte q[$], const ref byte b[], ref int pos, ref T o, \
                                       input bit packing);

`define shuttle_field(f, k) \
if (packing) begin \
  k::encode(q, o.f); \
end else begin \
  k::decode(b, pos, o.f); \
end

// `shuttle_this(k) — encode/decode the whole object through k, in place of naming a member.
// `k` is any field codec (including `shuttle_ref #(T)`); runtime state lives in `o`, so no
// `this` keyword is involved and the dual-mode branch stays open to the compiler's folding.
`define shuttle_this(k) \
if (packing) begin \
  k::encode(q, o); \
end else begin \
  k::decode(b, pos, o); \
end

// `shuttle_base(T) — encode/decode the direct base subobject as a unit through T's own codec,
// instead of repeating the inherited field names. Chains compose: each level names its direct
// base, and that base may itself use `shuttle_base. Requires T to carry the macro-generated
// static surface (encode / decode), i.e. T must use this three-piece reflection too.
// The unpack side goes through a T-typed handle copy because VCS 2018 ref formals demand an
// exact type match (a derived handle is rejected); generated entry points construct `o` before
// _codec_ runs, so writing through the handle copy lands on the same object.
// Usage:
//   class Base; ... `shuttle_reflect_begin(Base) ... `shuttle_reflect_end  endclass
//   class Derived extends Base;
//     `shuttle_reflect_begin(Derived)
//     `shuttle_base(Base)
//     `shuttle_field(data, shuttle_u32)
//     `shuttle_reflect_end
//   endclass
`define shuttle_base(T) \
if (packing) begin \
  T::encode(q, o); \
end else begin \
  T base_ = o; \
  T::decode(b, pos, base_); \
end

`define shuttle_reflect_end \
endfunction

`endif  // SHUTTLE_REFLECT_SVH

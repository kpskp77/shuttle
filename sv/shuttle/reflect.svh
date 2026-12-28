// shuttle_reflect_begin/shuttle_field/shuttle_base/shuttle_reflect_end,
// shuttle_reflect_this, and the external-reflection form — the SV-side message-codec
// generator; see sv/shuttle/codec.svh for the codec surface and byte layout these
// macros generate against.
`ifndef SHUTTLE_REFLECT_SVH
`define SHUTTLE_REFLECT_SVH

// ── Reflection: generate the codec inside a message class ───────────────
//
// A value message uses the three-piece form (begin/field/end); a handle class that
// crosses as an object reference uses the one-piece `shuttle_reflect_this(T) form,
// which encodes the whole object through shuttle_codec_ref #(T) instead of a field
// list. The macro-generated encode / decode functions are the reusable codec
// surface: a hand-written whole-object codec can call T::encode / T::decode inside
// its own encode / decode.
//
//   class Txn;
//     logic [31:0] addr;
//     string       tag;
//     `shuttle_reflect_begin(Txn)
//       `shuttle_field(addr, shuttle_codec_u32)
//       `shuttle_field(tag, shuttle_codec_string)
//     `shuttle_reflect_end
//   endclass
//
// BEGIN opens a single dual-mode `_codec_` (packing switch) and emits the
// message-class convention (type_tag, the portable type identity — not part of
// the codec contract) plus the codec-surface entry points used when this class
// is a nested field of another message (encode / decode). Each FIELD is one (field,
// codec) pair; the codec type must name a class exposing the uniform codec
// (sv/shuttle/codec.svh builtins, another reflected message, or shuttle_codec_ref #(T)).
// There is no whole-object body entry: whole-object encoding is the separate
// one-piece `shuttle_reflect_this(T) form, which replaces this block.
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
static local bit type_tag_registered_ = \
    shuttle_pkg::shuttle_type_tag_registry_::register_($typename(T), type_tag); \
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
static function automatic void _codec_(ref byte q[$], const ref byte b[], ref int pos, ref T o, \
                                       input bit packing);

`define shuttle_field(f, k) \
if (packing) begin \
  k::encode(q, o.f); \
end else begin \
  k::decode(b, pos, o.f); \
end

// `shuttle_base(Base, K) — encode/decode the direct base subobject as a unit through K,
// instead of repeating the inherited field names. K is Base's codec: Base itself when the
// base uses reflection macros (`shuttle_reflect_begin), or a separate codec class exposing
// the encode / decode surface (external via `shuttle_reflect_external_begin or hand-written). Chains
// compose: each level names its direct base, and that base may itself use `shuttle_base.
// The unpack side goes through a Base-typed handle copy because VCS 2018 ref formals demand
// an exact type match (a derived handle is rejected); generated entry points construct `o`
// before _codec_ runs, so writing through the handle copy lands on the same object.
// Usage:
//   class Base; ... `shuttle_reflect_begin(Base) ... `shuttle_reflect_end  endclass
//   class Derived extends Base;
//     `shuttle_reflect_begin(Derived)
//     `shuttle_base(Base, Base)
//     `shuttle_field(data, shuttle_codec_u32)
//     `shuttle_reflect_end
//   endclass
`define shuttle_base(Base, K) \
if (packing) begin \
  K::encode(q, o); \
end else begin \
  Base base_ = o; \
  K::decode(b, pos, base_); \
end

`define shuttle_reflect_end \
endfunction

// `shuttle_reflect_this(T) — reflect T as an object reference. One-piece top-level form for a
// handle class: emits the message-class convention (type_tag / registration) and encode / decode
// that pass the whole object to shuttle_codec_ref #(T), so the class carries a 4-byte table id
// instead of a field list. It replaces the begin/end block and is not combined with it.
`define shuttle_reflect_this(T) \
localparam string type_tag = `"T`"; \
static local bit type_tag_registered_ = \
    shuttle_pkg::shuttle_type_tag_registry_::register_($typename(T), type_tag); \
static function automatic void encode(ref byte q[$], input T o); \
  shuttle_pkg::shuttle_codec_ref #(T)::encode(q, o); \
endfunction \
static function automatic void decode(const ref byte b[], ref int pos, ref T o); \
  shuttle_pkg::shuttle_codec_ref #(T)::decode(b, pos, o); \
endfunction

// ── External reflection: generate a complete codec class for T ──────────
//
// A type that cannot carry the reflection macros (for example a class imported
// from a third-party package) gets the same field-list codec generated as a
// separate class C at module or package scope. The class T needs no editing;
// its fields used by `shuttle_field must be visible to C (public, which is the
// SV default).
//
//   class VendorMsg;
//     logic [15:0] code;
//     string       label;
//   endclass
//
//   `shuttle_reflect_external_begin(VendorMsg, VendorCodec)
//     `shuttle_field(code, shuttle_codec_u16)
//     `shuttle_field(label, shuttle_codec_string)
//   `shuttle_reflect_external_end
//
// BEGIN opens class C; END closes _codec_ and the class. C emits the same
// dual-mode `_codec_ and encode / decode surface as `shuttle_reflect_begin,
// plus the message-class convention (type_tag registered automatically for T),
// so C works as a field codec, as the C parameter of shuttle_publisher /
// shuttle_packer / requester, and as the element codec of shuttle_codec_vec.
//
// A generated external codec composes a base subobject with
// `shuttle_base(Base, K), where K is Base's codec — Base itself when Base uses
// reflection macros, or another external / hand-written codec.
`define shuttle_reflect_external_begin(T, C) \
class C; \
localparam string type_tag = `"T`"; \
static local bit type_tag_registered_ = \
    shuttle_pkg::shuttle_type_tag_registry_::register_($typename(T), type_tag); \
static function automatic void encode(ref byte q[$], input T o); \
  byte b_[]; \
  int pos_ = 0; \
  C::_codec_(q, b_, pos_, o, 1'b1); \
endfunction \
static function automatic void decode(const ref byte b[], ref int pos, ref T o); \
  byte q_[$]; \
  if (o == null) o = new(); \
  C::_codec_(q_, b, pos, o, 1'b0); \
endfunction \
static function automatic void _codec_(ref byte q[$], const ref byte b[], ref int pos, ref T o, \
                                       input bit packing);

`define shuttle_reflect_external_end \
endfunction \
endclass

`endif  // SHUTTLE_REFLECT_SVH

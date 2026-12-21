// SV-side message codec: the C++-style message reflection counterpart for SystemVerilog.
//
// Byte layout: byte-for-byte the C++ side (include/shuttle/codec.hpp) —
//   · fields encoded in declaration order; no names, no padding;
//   · integers big-endian by width (u8/u16/u32/u64, signed = two's complement);
//   · float/double: IEEE754 bit pattern, big-endian (shortreal/real);
//   · bool: u8 0/1; string: u32 big-endian byte count + bytes;
//   · vector: u32 big-endian element count + elements in order;
//   · nested class: expanded recursively, inline, NO length prefix.
//
// Usage (inside the message class; per-arity suffix = field count — SV has no
// variadic macros; each field is a (field, codec) pair):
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
// The macros generate the message-class convention shuttle_publisher #(T) expects:
//   localparam string type_tag = "Txn";   // must equal the C++ struct name
//   function automatic void pack(output byte q[$]);
//   static function automatic Txn unpack(const ref byte b[]);   // whole-frame (sinks)
// plus the codec-surface entry points used when this class appears as a
// nested field of another message:
//   static function automatic void encode(ref byte q[$], Txn o);
//   static function automatic void decode(const ref byte b[], ref int pos, Txn o);
//
// Every codec (builtin below or macro-generated) exposes the same surface:
//   static function void encode(ref byte q[$], input <t> v);       // copy-in: any
//   static function void decode(const ref byte b[], ref int pos, output <t> v);
// convertible actual type is accepted (assignment semantics), so the codec
// name carries the width/encoding contract while the field keeps whatever
// SV type the testbench prefers (logic[31:0], int, bit[31:0], ...). The
// (field, codec) pair in the macro resolves nesting by name at macro-
// expansion time — the manual analogue of C++ Codec<B> recursing into
// Codec<A>.
//
// VCS notes (2018.09, verified by probes in build/):
// 1. `ref` formals demand the EXACT type (Error-[IRPC] for logic[31:0] vs
//    int unsigned, signed vs unsigned, even casts); `input`/`output` formals
//    copy and therefore accept any assignment-compatible actual. All value
//    formals here are input/output; ref appears only on the class object of
//    decode, whose actual is exact by construction.
// 2. An untyped formal is NOT generic on VCS — it silently defaults to a
//    1-bit logic (a field's LSB). Never rely on untyped formals.
// 3. Functions cannot return unpacked arrays, so vector codecs fill a queue
//    via an output formal instead of returning it.
// 4. Multi-line macro bodies need a backslash on every line but the last.
//
// Vector fields: SV cannot return a queue from a function and an untyped
// formal with a queue dimension gets a 1-bit element (VCS note 2), so vector
// codecs take a TYPED queue — declare the field to match exactly (e.g.
// `int unsigned samples[$]` with shuttle_vec_u32, `Inner items[$]` with a
// custom codec exposing encode / decode for a custom class):
//   `shuttle_field(items, shuttle_vec #(Inner, Inner))
//
// Enum fields: pass shuttle_enum #(E) directly as the codec token:
//   typedef enum logic [7:0] { ... } my_e;
//   `shuttle_field(mode, shuttle_enum #(my_e))
// A typedef of the specialization is optional when the same codec is reused.
// It encodes E's underlying bit width (8/16/32/64 bits, big-endian) and casts
// decoded bits back to E. Other widths are rejected at runtime with $fatal; no
// enum-member validation is performed. Existing per-enum shims exposing the same
// encode/decode surface remain valid. Enum queues use the parameterized
// shuttle_vec_enum #(E) codec (same token style as shuttle_enum #(E)).
// This file is `include`d INSIDE package shuttle_pkg (see sv/shuttle/shuttle_pkg.sv);
// the three-piece macros it documents live in sv/shuttle/reflect.svh
// (included after `endpackage`, since `define has compilation-unit scope).
// Use via `import shuttle_pkg::*;` alongside the rest of the framework.
`ifndef SHUTTLE_CODEC_SVH
`define SHUTTLE_CODEC_SVH

// ── Scalars ───────────────────────────────────────────────────────────
// pack reads the low width bits of the value (copy-in truncates exactly
// like a C++ conversion); unpack produces the masked width and the output
// copy-back narrows/widens or reinterprets two's complement — matching the
// C++ encode/decode of the same field types.
class shuttle_u8;
  static function void encode(ref byte q[$], input byte v);
    q.push_back(v);
  endfunction
  static function void decode(const ref byte b[], ref int pos, output byte v);
    v = b[pos];
    pos += 1;
  endfunction
endclass

class shuttle_u16;
  static function void encode(ref byte q[$], input shortint unsigned v);
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output shortint unsigned v);
    int p;
    p = pos;
    v = (32'(b[p]) & 'hff) << 8 | (32'(b[p+1]) & 'hff);
    pos = p + 2;
  endfunction
endclass

class shuttle_u32;
  static function void encode(ref byte q[$], input int unsigned v);
    q.push_back(byte'(v >> 24));
    q.push_back(byte'(v >> 16));
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output int unsigned v);
    int p;
    p = pos;
    v = (32'(b[p]) & 'hff) << 24 | (32'(b[p+1]) & 'hff) << 16 |
        (32'(b[p+2]) & 'hff) << 8 | (32'(b[p+3]) & 'hff);
    pos = p + 4;
  endfunction
endclass

class shuttle_u64;
  static function void encode(ref byte q[$], input longint unsigned v);
    q.push_back(byte'(v >> 56));
    q.push_back(byte'(v >> 48));
    q.push_back(byte'(v >> 40));
    q.push_back(byte'(v >> 32));
    q.push_back(byte'(v >> 24));
    q.push_back(byte'(v >> 16));
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output longint unsigned v);
    v = (64'(b[pos]) & 'hff) << 56 |
        (64'(b[pos+1]) & 'hff) << 48 |
        (64'(b[pos+2]) & 'hff) << 40 |
        (64'(b[pos+3]) & 'hff) << 32 |
        (64'(b[pos+4]) & 'hff) << 24 |
        (64'(b[pos+5]) & 'hff) << 16 |
        (64'(b[pos+6]) & 'hff) << 8 |
        (64'(b[pos+7]) & 'hff);
    pos += 8;
  endfunction
endclass

class shuttle_i8;
  static function void encode(ref byte q[$], input byte v);
    q.push_back(v);
  endfunction
  static function void decode(const ref byte b[], ref int pos, output byte v);
    v = b[pos];
    pos += 1;
  endfunction
endclass

class shuttle_i16;
  static function void encode(ref byte q[$], input shortint v);
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output shortint v);
    int p;
    p = pos;
    v = (32'(b[p]) & 'hff) << 8 | (32'(b[p+1]) & 'hff);
    pos = p + 2;
  endfunction
endclass

class shuttle_i32;
  static function void encode(ref byte q[$], input int v);
    q.push_back(byte'(v >> 24));
    q.push_back(byte'(v >> 16));
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output int v);
    int p;
    p = pos;
    v = (32'(b[p]) & 'hff) << 24 | (32'(b[p+1]) & 'hff) << 16 |
        (32'(b[p+2]) & 'hff) << 8 | (32'(b[p+3]) & 'hff);
    pos = p + 4;
  endfunction
endclass

class shuttle_i64;
  static function void encode(ref byte q[$], input longint v);
    q.push_back(byte'(v >> 56));
    q.push_back(byte'(v >> 48));
    q.push_back(byte'(v >> 40));
    q.push_back(byte'(v >> 32));
    q.push_back(byte'(v >> 24));
    q.push_back(byte'(v >> 16));
    q.push_back(byte'(v >> 8));
    q.push_back(byte'(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output longint v);
    v = (64'(b[pos]) & 'hff) << 56 |
        (64'(b[pos+1]) & 'hff) << 48 |
        (64'(b[pos+2]) & 'hff) << 40 |
        (64'(b[pos+3]) & 'hff) << 32 |
        (64'(b[pos+4]) & 'hff) << 24 |
        (64'(b[pos+5]) & 'hff) << 16 |
        (64'(b[pos+6]) & 'hff) << 8 |
        (64'(b[pos+7]) & 'hff);
    pos += 8;
  endfunction
endclass

class shuttle_f32;
  static function void encode(ref byte q[$], input shortreal v);
    shuttle_u32::encode(q, $shortrealtobits(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output shortreal v);
    int unsigned t;
    shuttle_u32::decode(b, pos, t);
    v = $bitstoshortreal(t);
  endfunction
endclass

class shuttle_f64;
  static function void encode(ref byte q[$], input real v);
    shuttle_u64::encode(q, $realtobits(v));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output real v);
    longint unsigned t;
    shuttle_u64::decode(b, pos, t);
    v = $bitstoreal(t);
  endfunction
endclass

class shuttle_bool;
  static function void encode(ref byte q[$], input bit v);
    q.push_back(v ? 8'd1 : 8'd0);
  endfunction
  static function void decode(const ref byte b[], ref int pos, output bit v);
    v = b[pos] != 0;
    pos += 1;
  endfunction
endclass

class shuttle_string;
  static function void encode(ref byte q[$], input string v);
    int n;
    n = v.len();
    shuttle_u32::encode(q, 32'(n));
    for (int i = 0; i < n; i++) q.push_back(byte'(v[i]));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output string v);
    int unsigned n;
    shuttle_u32::decode(b, pos, n);
    if (n > b.size() - pos) $fatal(1, "shuttle_codec: string length out of bounds");
    v = "";
    if (n != 0) begin
      v = {n{" "}};
      for (int i = 0; i < int'(n); i++) v.putc(i, b[pos+i]);
    end
    pos += n;
  endfunction
endclass

// ── Enums (parameterized field codec) ─────────────────────────────────
// shuttle_enum #(E) is the generic codec for an enum type E. Name the
// specialization directly in `shuttle_field` (a typedef is optional when it is
// reused). The width comes from $bits(E), so it works for enums over 8-, 16-,
// 32- or 64-bit base types; values move as big-endian raw bits, which preserves
// negative enum values in two's complement.
class shuttle_enum #(type E = int);
  static function void encode(ref byte q[$], input E v);
    logic [63:0] bits;
    bits = 64'(v);
    case ($bits(E))
      8: q.push_back(byte'(bits));
      16: begin
        q.push_back(byte'(bits >> 8));
        q.push_back(byte'(bits));
      end
      32: begin
        q.push_back(byte'(bits >> 24));
        q.push_back(byte'(bits >> 16));
        q.push_back(byte'(bits >> 8));
        q.push_back(byte'(bits));
      end
      64: begin
        q.push_back(byte'(bits >> 56));
        q.push_back(byte'(bits >> 48));
        q.push_back(byte'(bits >> 40));
        q.push_back(byte'(bits >> 32));
        q.push_back(byte'(bits >> 24));
        q.push_back(byte'(bits >> 16));
        q.push_back(byte'(bits >> 8));
        q.push_back(byte'(bits));
      end
      default: $fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits");
    endcase
  endfunction

  static function void decode(const ref byte b[], ref int pos, output E v);
    logic [63:0] bits;
    case ($bits(E))
      8: begin
        bits = 64'(b[pos]) & 'hff;
        pos += 1;
      end
      16: begin
        bits = (64'(b[pos]) & 'hff) << 8 | (64'(b[pos+1]) & 'hff);
        pos += 2;
      end
      32: begin
        bits = (64'(b[pos]) & 'hff) << 24 | (64'(b[pos+1]) & 'hff) << 16 |
               (64'(b[pos+2]) & 'hff) << 8 | (64'(b[pos+3]) & 'hff);
        pos += 4;
      end
      64: begin
        bits = (64'(b[pos]) & 'hff) << 56 | (64'(b[pos+1]) & 'hff) << 48 |
               (64'(b[pos+2]) & 'hff) << 40 | (64'(b[pos+3]) & 'hff) << 32 |
               (64'(b[pos+4]) & 'hff) << 24 | (64'(b[pos+5]) & 'hff) << 16 |
               (64'(b[pos+6]) & 'hff) << 8 | (64'(b[pos+7]) & 'hff);
        pos += 8;
      end
      default: $fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits");
    endcase
    v = E'(bits);
  endfunction
endclass

// ── Object references: a codec, not a messaging path ───────────────────
// A broker frame is a value with declared fields, so a class holding a queue, a nested
// handle or an interface can never be a payload. This file treats a handle as one more
// codec: the payload is a 4-byte big-endian id, resolved through a per-T table, and the
// tag defaults to the reflected class name. Nothing below the codec knows about references — the
// standard publisher, mailbox, subscription and requester/serve call it a value frame.

// ── Internal id table (per #(T) specialization) ────────────────────────
// by_id_ is the id → object map; ids_/objs_ is the reverse cache that keeps a re-published
// object on one id. A queue with a linear scan, not an associative array, because VCS 2018.09
// does not accept a handle as an associative-array index.
class shuttle_ref_table_ #(type T);
  static T            by_id_[int unsigned];
  static int unsigned next_ = 1;
  static T            objs_[$];
  static int unsigned ids_[$];

  static function int unsigned id_of_(input T obj);
    if (obj == null) begin
      trace_pub_().error($sformatf("null handle published (tag \"%s\")", $typename(T)));
      return 0;
    end
    foreach (objs_[i])
      if (objs_[i] == obj) return ids_[i];
    begin
      int unsigned id = next_++;
      by_id_[id] = obj;
      objs_.push_back(obj);
      ids_.push_back(id);
      return id;
    end
  endfunction

  static function T of_id_(input int unsigned id);
    if (id == 0) return null;  // null reference, or a malformed frame already reported
    if (by_id_.exists(id)) return by_id_[id];
    trace_sub_().error(
        $sformatf("frame carries unknown object id %0d (tag \"%s\") — freed, or sent by another type",
                  id, $typename(T)));
    return null;
  endfunction

  static function bit free_obj_(input T obj);
    foreach (objs_[i]) begin
      if (objs_[i] == obj) begin
        by_id_.delete(ids_[i]);
        objs_.delete(i);
        ids_.delete(i);
        return 1;
      end
    end
    return 0;
  endfunction

  static function void clear_();
    by_id_.delete();
    objs_.delete();
    ids_.delete();
  endfunction
endclass

// ── Codec: a reference as a field of a reflected message ───────────────
// shuttle_ref #(T) is an ordinary field codec, like shuttle_u32. It encodes the handle
// as a shuttle_u32 table id and resolves it back to the same handle. A class used as an
// object reference is reflected with the usual three-piece form and one whole-handle
// entry (sv/shuttle/reflect.svh):
//
//   class Sample;
//     ...
//     `shuttle_reflect_begin(Sample)
//       `shuttle_this(shuttle_ref #(Sample))
//     `shuttle_reflect_end
//   endclass
//
// That gives Sample the standard message surface (type_tag / pack / unpack / encode /
// decode), so it is a payload for publishers, subscriptions, mailboxes and
// requesters and also a field codec for other reflected messages. A field of another
// message names the class codec directly:
//
//   class AskObj;
//     Sample       obj;
//     logic [31:0] mode;
//     `shuttle_reflect_begin(AskObj)
//       `shuttle_field(obj, Sample)
//       `shuttle_field(mode, shuttle_u32)
//     `shuttle_reflect_end
//   endclass
//
// The id is encoded through shuttle_u32, exactly like a reflected `logic [31:0]` field,
// so the bytes are the C++ Reader/Writer's big-endian u32. A malformed frame is reported
// once here and yields id 0, which no table entry ever has.
//
// shuttle_ref #(T)::free(obj) / clear() are the lifetime verbs: the table holds a strong
// reference, and ids are allocated monotonically and never reused.
class shuttle_ref #(type T);
  static function void encode(ref byte q[$], input T v);
    if (v == null) begin
      trace_pub_().error($sformatf("packing a null reference (tag \"%s\")", $typename(T)));
      shuttle_u32::encode(q, 0);
      return;
    end
    shuttle_u32::encode(q, shuttle_ref_table_ #(T)::id_of_(v));
  endfunction

  static function void decode(const ref byte b[], ref int pos, output T v);
    int unsigned id;
    shuttle_u32::decode(b, pos, id);
    v = shuttle_ref_table_ #(T)::of_id_(id);
  endfunction

  static function void free(input T obj);
    void'(shuttle_ref_table_ #(T)::free_obj_(obj));
  endfunction

  static function void clear();
    shuttle_ref_table_ #(T)::clear_();
  endfunction
endclass

// ── Vectors (u32 element-count prefix + elements; C++ std::vector<T>) ──
// Queue formals are typed (VCS note 2); declare the field to match exactly.
// The generic codec takes both the element type and the element codec, so a
// custom element codec composes exactly like a built-in one. The named
// shuttle_vec_* classes below are presets of this generic codec.
class shuttle_vec #(type E = int, type C = int);
  static function void encode(ref byte q[$], input E v[$]);
    int count;
    count = v.size();
    shuttle_u32::encode(q, 32'(count));
    for (int i = 0; i < count; i++) C::encode(q, v[i]);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output E v[$]);
    int unsigned n;
    shuttle_u32::decode(b, pos, n);
    v.delete();
    for (int i = 0; i < int'(n); i++) begin
      E e;
      C::decode(b, pos, e);
      v.push_back(e);
    end
  endfunction
endclass

class shuttle_vec_u8;
  static function void encode(ref byte q[$], input byte v[$]);
    shuttle_vec #(byte, shuttle_u8)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output byte v[$]);
    shuttle_vec #(byte, shuttle_u8)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_u16;
  static function void encode(ref byte q[$], input shortint unsigned v[$]);
    shuttle_vec #(shortint unsigned, shuttle_u16)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output shortint unsigned v[$]);
    shuttle_vec #(shortint unsigned, shuttle_u16)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_u32;
  static function void encode(ref byte q[$], input int unsigned v[$]);
    shuttle_vec #(int unsigned, shuttle_u32)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output int unsigned v[$]);
    shuttle_vec #(int unsigned, shuttle_u32)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_u64;
  static function void encode(ref byte q[$], input longint unsigned v[$]);
    shuttle_vec #(longint unsigned, shuttle_u64)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output longint unsigned v[$]);
    shuttle_vec #(longint unsigned, shuttle_u64)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_i8;
  static function void encode(ref byte q[$], input byte v[$]);
    shuttle_vec #(byte, shuttle_i8)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output byte v[$]);
    shuttle_vec #(byte, shuttle_i8)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_i16;
  static function void encode(ref byte q[$], input shortint v[$]);
    shuttle_vec #(shortint, shuttle_i16)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output shortint v[$]);
    shuttle_vec #(shortint, shuttle_i16)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_i32;
  static function void encode(ref byte q[$], input int v[$]);
    shuttle_vec #(int, shuttle_i32)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output int v[$]);
    shuttle_vec #(int, shuttle_i32)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_i64;
  static function void encode(ref byte q[$], input longint v[$]);
    shuttle_vec #(longint, shuttle_i64)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output longint v[$]);
    shuttle_vec #(longint, shuttle_i64)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_f32;
  static function void encode(ref byte q[$], input shortreal v[$]);
    shuttle_vec #(shortreal, shuttle_f32)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output shortreal v[$]);
    shuttle_vec #(shortreal, shuttle_f32)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_f64;
  static function void encode(ref byte q[$], input real v[$]);
    shuttle_vec #(real, shuttle_f64)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output real v[$]);
    shuttle_vec #(real, shuttle_f64)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_bool;
  static function void encode(ref byte q[$], input bit v[$]);
    shuttle_vec #(bit, shuttle_bool)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output bit v[$]);
    shuttle_vec #(bit, shuttle_bool)::decode(b, pos, v);
  endfunction
endclass

class shuttle_vec_string;
  static function void encode(ref byte q[$], input string v[$]);
    shuttle_vec #(string, shuttle_string)::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output string v[$]);
    shuttle_vec #(string, shuttle_string)::decode(b, pos, v);
  endfunction
endclass

// Enum vectors are the generic vector codec with shuttle_enum #(E) as element codec.
class shuttle_vec_enum #(type E = int);
  static function void encode(ref byte q[$], input E v[$]);
    shuttle_vec #(E, shuttle_enum #(E))::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output E v[$]);
    shuttle_vec #(E, shuttle_enum #(E))::decode(b, pos, v);
  endfunction
endclass

// Object-reference queues use the generic vector codec with shuttle_ref #(T) as the element
// codec. Each element is the ordinary 4-byte reference id; null elements are encoded as id 0.
class shuttle_vec_ref #(type T = int);
  static function void encode(ref byte q[$], input T v[$]);
    shuttle_vec #(T, shuttle_ref #(T))::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output T v[$]);
    shuttle_vec #(T, shuttle_ref #(T))::decode(b, pos, v);
  endfunction
endclass

`endif  // SHUTTLE_CODEC_SVH

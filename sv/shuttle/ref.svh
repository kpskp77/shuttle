`ifndef SHUTTLE_REF_SVH
`define SHUTTLE_REF_SVH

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
// That gives Sample the standard message surface (type_tag / pack / unpack / pack_obj /
// unpack_into), so it is a payload for publishers, subscriptions, mailboxes and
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
  static function void pack_obj(ref byte q[$], input T v);
    if (v == null) begin
      trace_pub_().error($sformatf("packing a null reference (tag \"%s\")", $typename(T)));
      shuttle_u32::pack_obj(q, 0);
      return;
    end
    shuttle_u32::pack_obj(q, shuttle_ref_table_ #(T)::id_of_(v));
  endfunction

  static function void unpack_into(const ref byte b[], ref int pos, output T v);
    int unsigned id;
    shuttle_u32::unpack_into(b, pos, id);
    v = shuttle_ref_table_ #(T)::of_id_(id);
  endfunction

  static function void free(input T obj);
    void'(shuttle_ref_table_ #(T)::free_obj_(obj));
  endfunction

  static function void clear();
    shuttle_ref_table_ #(T)::clear_();
  endfunction
endclass

`endif  // SHUTTLE_REF_SVH

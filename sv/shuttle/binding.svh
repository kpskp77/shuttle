// ============================================================================
// sv/shuttle/binding.svh — explicit type identity for a wire codec
//
// A codec answers "how are bytes laid out"; its type_tag answers "which
// logical type is this on the broker". Inner codecs such as shuttle_enum #(E),
// shuttle_vec #(E, C) and shuttle_ref #(T) carry no type_tag because their
// parameter alone is not a portable cross-language name. Wrap one in a binding
// to combine value type T, codec C and an explicit non-empty tag:
//
//   typedef shuttle_binding #(e8_t, shuttle_enum #(e8_t), "e8_t") e8_binding;
//   shuttle_publisher #(e8_t, e8_binding) pub = new("demo.enum");
//   e8_t v = shuttle_packer #(e8_t, e8_binding)::unpack(bytes);
//
// The binding preserves C's encode / decode byte-for-byte and supplies
// `type_tag` to publishers, requesters and mailboxes. It can also give an
// existing codec a different logical tag without changing T or the wire
// format. The tag is required to be non-empty; the DPI boundary rejects ""
// and "*" on publish.
// ============================================================================
`ifndef SHUTTLE_BINDING_SVH
`define SHUTTLE_BINDING_SVH

class shuttle_binding #(type T = byte, type C = T, parameter string TAG = "");
  localparam string type_tag = TAG;

  static function void encode(ref byte q[$], input T v);
    C::encode(q, v);
  endfunction

  static function void decode(const ref byte b[], ref int pos, output T v);
    C::decode(b, pos, v);
  endfunction
endclass

`endif  // SHUTTLE_BINDING_SVH

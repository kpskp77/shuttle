// ============================================================================
// sv/shuttle/packer.svh — byte-stream -> typed value
//
// The unpack counterpart of shuttle_publisher: a value codec is a class with
// static encode / decode functions, independent of the value type. This is
// the same two-parameter shape as shuttle_publisher #(T, C) and the C++
// Publisher<T, C>, so a native type (int / string / bit) can be
// decoded without a reflected message class around it:
//
//   shuttle_publisher #(int, shuttle_codec_i32) pub = new("req", ...);
//   int v = shuttle_packer #(int, shuttle_codec_i32)::unpack(bytes);
//
// T is the value type, C the byte codec (defaults to T for a reflected message
// class, which exposes static decode itself). The tag is a property of the
// broker type identity, not of the codec: pass it separately to
// shuttle_publisher / shuttle_subscriber / shuttle_mailbox / shuttle_requester
// (or to the C++ side as TypeTag<T>); unpack never sees it. The decoder fills a
// default-constructed T, so a class T is allocated by decode; the caller
// receives the handle.
// ============================================================================
`ifndef SHUTTLE_PACKER_SVH
`define SHUTTLE_PACKER_SVH

class shuttle_packer #(type T = byte, type C = T);
  static function automatic T unpack(const ref byte b[]);
    T v;
    int pos = 0;
    C::decode(b, pos, v);
    return v;
  endfunction
endclass

`endif  // SHUTTLE_PACKER_SVH

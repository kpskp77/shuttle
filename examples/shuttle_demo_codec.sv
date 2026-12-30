// ============================================================================
// shuttle_demo_codec.sv — custom codecs and portable type tags on the SV side
//
// Counterpart of examples/shuttle_demo_codec.cpp. A custom codec is any class
// with static encode / decode; it can be a whole-object codec (C parameter) or
// a field / element codec (`shuttle_field / shuttle_codec_vec). A non-reflected
// type gets a portable tag from `shuttle_register_type.
// ============================================================================

module shuttle_demo_codec;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;

  // ── Whole-object codec: one prefix byte then the two fields ──────────────
  class FramedPayload;
    logic [15:0] id;
    logic [7:0]  data;
  endclass

  class FramedCodec;
    static function void encode(ref byte q[$], input FramedPayload v);
      shuttle_codec_u8::encode(q, 8'hA5);
      shuttle_codec_u16::encode(q, v.id);
      shuttle_codec_u8::encode(q, v.data);
    endfunction
    static function void decode(const ref byte b[], ref int pos, output FramedPayload v);
      byte prefix;
      shuttle_codec_u8::decode(b, pos, prefix);
      if (prefix != 8'hA5) $fatal(1, "shuttle_demo_codec: bad FramedCodec prefix");
      v = new();
      shuttle_codec_u16::decode(b, pos, v.id);
      shuttle_codec_u8::decode(b, pos, v.data);
    endfunction
  endclass

  `shuttle_register_type(FramedPayload, "FramedPayload")

  // ── Field codec: XOR one byte on the wire ────────────────────────────────
  class Xor8;
    static function void encode(ref byte q[$], input byte v);
      shuttle_codec_u8::encode(q, byte'(v ^ 8'h5a));
    endfunction
    static function void decode(const ref byte b[], ref int pos, output byte v);
      byte tmp;
      shuttle_codec_u8::decode(b, pos, tmp);
      v = byte'(tmp ^ 8'h5a);
    endfunction
  endclass

  // ── Enum and enum-queue codecs ───────────────────────────────────────────
  typedef enum logic [7:0] { ModeIdle = 8'h01, ModeRun = 8'hfe } mode_t;
  typedef shuttle_codec_enum #(mode_t) mode_codec;
  `shuttle_register_type(mode_t, "CodecMode")

  // Reflected packet: enum field, enum queue, enum element type, field codec.
  class CodecPacket;
    mode_t mode;
    mode_t history[$];
    byte   tag;
    `shuttle_reflect_begin(CodecPacket)
      `shuttle_field(mode, mode_codec)
      `shuttle_field(history, shuttle_codec_vec_enum #(mode_t))
      `shuttle_field(tag, Xor8)
    `shuttle_reflect_end
  endclass

  class PacketSink implements shuttle_sink_nb;
    int         count = 0;
    CodecPacket last;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      last = shuttle_packer #(CodecPacket)::unpack(payload);
      count++;
    endfunction
  endclass

  class FramedSink implements shuttle_sink_nb;
    int           count = 0;
    FramedPayload last;
    virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
      last = shuttle_packer #(FramedPayload, FramedCodec)::unpack(payload);
      count++;
    endfunction
  endclass

  task automatic run();
    automatic CodecPacket                packet = new();
    automatic PacketSink                 psink = new();
    automatic shuttle_subscription        psub = shuttle_subscriber #(CodecPacket)::sub_nb("codec.sv.packet", psink);
    automatic shuttle_publisher #(CodecPacket) ppub = new("codec.sv.packet");
    automatic shuttle_publication        h;
    automatic FramedSink                 fsink = new();
    automatic shuttle_subscription        fsub = shuttle_subscriber #(FramedPayload)::sub_nb("codec.sv.framed", fsink);
    automatic shuttle_publisher #(FramedPayload, FramedCodec) fpub = new("codec.sv.framed");
    automatic FramedPayload               framed = new();
    automatic byte                        q[$];
    automatic byte                        b[];

    if (psub == null || ppub == null || !ppub.valid())
      $error("codec: packet publisher or subscriber failed");
    if (fsub == null || fpub == null || !fpub.valid())
      $error("codec: framed publisher or subscriber failed");

    if (shuttle_type_tag #(FramedPayload)::get() != "FramedPayload")
      $error("codec: explicit type tag was not registered");
    if (shuttle_type_tag #(CodecPacket)::get() != "CodecPacket")
      $error("codec: reflected class tag must be the class name");

    // Reflected packet round trip through a publisher and sink.
    packet.mode = ModeRun;
    packet.history.push_back(ModeIdle);
    packet.history.push_back(ModeRun);
    packet.tag = 8'h12;
    h = ppub.publish_now(packet, SHUTTLE_NOW_SKIP);
    if (h == null || h.done() == 0 || psink.count != 1 || psink.last == null)
      $error("codec: reflected packet was not delivered");
    if (psink.last.mode != ModeRun || psink.last.history.size() != 2 ||
        psink.last.history[1] != ModeRun || psink.last.tag != 8'h12)
      $error("codec: reflected packet did not round trip");

    // Whole-object codec selected as C on a typed publisher.
    framed.id = 16'h0102;
    framed.data = 8'h33;
    h = fpub.publish_now(framed, SHUTTLE_NOW_SKIP);
    if (h == null || h.done() == 0 || fsink.count != 1 || fsink.last == null)
      $error("codec: framed payload was not delivered");
    if (fsink.last.id != 16'h0102 || fsink.last.data != 8'h33)
      $error("codec: framed payload did not round trip");

    // Inspect the wire bytes through the same codec.
    q.delete();
    FramedCodec::encode(q, framed);
    if (q.size() != 4 || q[0] != 8'hA5 || q[1] != 8'h01 || q[2] != 8'h02 || q[3] != 8'h33)
      $error("codec: FramedCodec wrote unexpected bytes");

    q.delete();
    CodecPacket::encode(q, packet);
    if (q[q.size() - 1] != byte'(8'h12 ^ 8'h5a))
      $error("codec: field codec was not selected for tag");
    b = new[q.size()];
    foreach (q[i]) b[i] = q[i];

    psub.unsubscribe();
    fsub.unsubscribe();
  endtask

endmodule

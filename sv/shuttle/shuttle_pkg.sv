// ============================================================================
// sv/shuttle/shuttle_pkg.sv — SV-side interface of the shuttle publish-subscribe framework
//
// This file is an AGGREGATOR: the package body is split into functional
// fragments (`include`d below, one concern per file — trace / dpi / constants /
// type_tag / meta / subscription / mailbox / edge / publication / trigger / publisher /
// requester / dispatch / codec), so each part can be read and reviewed on its own. Compile THIS file
// only; the fragments are not standalone compilation units. The shuttle_reflect_begin
// / shuttle_field / shuttle_reflect_end, shuttle_reflect_this, and
// shuttle_reflect_external_begin / shuttle_reflect_external_end macros
// (sv/shuttle/reflect.svh) are included after `endpackage` because `define
// has compilation-unit scope.
//
// Depends on: weave_pkg (../weave/sv/weave/weave_pkg.sv, compiled by the simulation
// scripts along with this file) and simlog_pkg (../simlog/sv/simlog_pkg.sv,
// same order — see sv/shuttle/trace.svh). The DPI protocol reference is
// docs/xlang.md; the direction convention matches weave:
//   import (provided by C++): shuttle_c_*  — publish / subscribe registration /
//                                            completion wait / frame pull
//   export (provided by SV) : shuttle_sv_* — subscriber callback dispatch + sim time
//
// Frame-pull protocol (the dispatch payload does not go through DPI arguments):
//   before calling shuttle_sv_dispatch_[_nb], C++ sets the current frame's byte
//   stream as process-level context; SV pulls it inside the export body via
//   shuttle_c_frame_len_ / shuttle_c_frame_payload_ (one DPI call per frame; the
//   payload crosses as an open array the SV side allocates, so C++ copies it
//   with a single memcpy). Relies on the simulator's single-active-process
//   invariant (the same premise as weave).
//
// Callback entry model (matches the registration-entry rule on the C++ side):
//   shuttle_sink    — blocking entry (export task, may consume simulation time),
//                     registered via shuttle_subscriber #(T)::sub
//   shuttle_sink_nb — nonblocking entry (export function, zero delay),
//                     registered via shuttle_subscriber #(T)::sub_nb
//   One subscriber class may implement both (multiple interface-class
//   implementations, zero intrusion into existing code); which entry is used
//   is then decided by which registration function is called — for both,
//   register twice.
//
// Message class convention (no base class to inherit; used by shuttle_publisher #(T)).
// A reflected message class declares its fields and generates the codec surface with
// the macros in sv/shuttle/reflect.svh; the byte layout is byte-for-byte the C++
// Codec layout (declaration order, big-endian):
//   class Txn;
//     logic [31:0] addr;
//     logic [31:0] data;
//     `shuttle_reflect_begin(Txn)
//       `shuttle_field(addr, shuttle_codec_u32)
//       `shuttle_field(data, shuttle_codec_u32)
//     `shuttle_reflect_end
//   endclass
// A hand-written whole-object codec is a separate class with static encode / decode
// (docs/api/codec.md), selected as the C parameter:
//   class TxnCodec;
//     static function void encode(ref byte q[$], input Txn v);
//       shuttle_codec_u32::encode(q, v.addr);
//       shuttle_codec_u32::encode(q, v.data);
//     endfunction
//     static function void decode(const ref byte b[], ref int pos, output Txn v);
//       v = new();
//       shuttle_codec_u32::decode(b, pos, v.addr);
//       shuttle_codec_u32::decode(b, pos, v.data);
//     endfunction
//   endclass
//   `shuttle_register_type(Txn, "Txn")   // portable tag for a non-reflected type
// Strings carry a 32-bit big-endian length prefix followed by the bytes
// (shuttle_codec_string); nested messages, strings and vectors are expanded by the
// field codecs, not by a streaming operator.
// ============================================================================
`ifndef SHUTTLE_PKG_SV
`define SHUTTLE_PKG_SV

package shuttle_pkg;

  timeunit 1ps;
  timeprecision 1ps;

  // weave provides the DPI plumbing and the thread-local current-scope guard;
  // NOTE: VCS 2018.09 does not propagate re-export, so consumers of this
  //       package must import weave_pkg themselves when they need it.
  import weave_pkg::*;

  `include "shuttle/trace.svh"
  `include "shuttle/dpi.svh"
  `include "shuttle/constants.svh"
  `include "shuttle/type_tag.svh"
  `include "shuttle/meta.svh"
  `include "shuttle/subscription.svh"
  `include "shuttle/packer.svh"
  `include "shuttle/mailbox.svh"
  `include "shuttle/publication.svh"
  `include "shuttle/trigger.svh"
  `include "shuttle/edge.svh"
  `include "shuttle/publisher.svh"
  `include "shuttle/requester.svh"
  `include "shuttle/dispatch.svh"
  `include "shuttle/codec.svh"

endpackage : shuttle_pkg

`include "shuttle/reflect.svh"

`endif  // SHUTTLE_PKG_SV

`ifndef SHUTTLE_META_SVH
`define SHUTTLE_META_SVH

// ── Metadata: passed with each delivery, mirrors shuttle::Meta on the C++ side ──
class shuttle_meta;
  string  topic_name;
  string  type_tag;
  longint topic_seq;
  // Simulation time at publish, in femtoseconds (C++ Meta::stamp is a
  // weave::time_point of the same instant).
  longint stamp;
  // Correlation id of this frame, assigned by the publisher (0 = uncorrelated).
  // Echo it when publishing a response to a request (see `shuttle_publisher::publish_*`).
  int unsigned corr_id;
  function new(string topic_name, string type_tag, longint topic_seq, longint stamp,
               int unsigned corr_id = 0);
    this.topic_name = topic_name;
    this.type_tag   = type_tag;
    this.topic_seq  = topic_seq;
    this.stamp      = stamp;
    this.corr_id    = corr_id;
  endfunction
endclass

// ── Frame pull: byte stream of the C++ dispatch context → SV dynamic array ──
// Protocol: shuttle_c_frame_len_() gives the length, SV allocates the array, and
// shuttle_c_frame_payload_() fills it in one DPI call (a memcpy on the C++ side
// when the array is contiguous) — one crossing per frame instead of one per word.
// Relies on the single-active-process invariant: callable only inside the
// shuttle_sv_dispatch_[_nb] body.
function automatic void shuttle_frame_bytes_(output byte b[]);
  int n = shuttle_c_frame_len_();
  b = new [n];
  if (n > 0) shuttle_c_frame_payload_(b);
endfunction

`endif  // SHUTTLE_META_SVH

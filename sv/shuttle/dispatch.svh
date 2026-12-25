`ifndef SHUTTLE_DISPATCH_SVH
`define SHUTTLE_DISPATCH_SVH

// ── DPI export implementations: callback entries of the C++ broker ─────
// Dispatch of `serial`/`ordered`: called from the C++ delivery task; this task
// runs in the SV process hosting that task and may legally consume
// simulation time. The payload is obtained via the frame-pull protocol (see
// the header of this file).
task automatic shuttle_sv_dispatch_(input int sub_id, input string topic_name,
                                   input string type_tag, input longint topic_seq,
                                   input longint stamp, input int unsigned corr_id);
  shuttle_meta m = new(topic_name, type_tag, topic_seq, stamp, corr_id);
  byte payload[];
  shuttle_frame_bytes_(payload);
  shuttle_registry_::dispatch_(sub_id, payload, m);
endtask

// Dispatch of `publish_now`: runs in the publisher's process context and
// must be zero-delay (the compiler enforces this for a function). The
// payload is obtained via the frame-pull protocol.
function automatic void shuttle_sv_dispatch_nb_(input int sub_id, input string topic_name,
                                               input string type_tag, input longint topic_seq,
                                               input longint stamp,
                                               input int unsigned corr_id);
  shuttle_meta m = new(topic_name, type_tag, topic_seq, stamp, corr_id);
  byte payload[];
  shuttle_frame_bytes_(payload);
  shuttle_registry_::dispatch_nb_(sub_id, payload, m);
endfunction

// Revocation of a running delivery: C++ calls this from the revoking process
// (never from the cancelled one) to run the sink's cleanup hook on exactly the
// frame its callback received. A function, not a task: the hook must not
// consume time. The payload still travels the frame-pull channel. Returns 0 on
// success; any nonzero value is a cleanup failure.
function automatic int shuttle_sv_revoke_(input int sub_id, input string topic_name,
                                          input string type_tag, input longint topic_seq,
                                          input longint stamp, input int unsigned corr_id);
  shuttle_meta m = new(topic_name, type_tag, topic_seq, stamp, corr_id);
  byte payload[];
  shuttle_frame_bytes_(payload);
  return shuttle_registry_::dispatch_cleanup_(sub_id, payload, m);
endfunction

`endif  // SHUTTLE_DISPATCH_SVH

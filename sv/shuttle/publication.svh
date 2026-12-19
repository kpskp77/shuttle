`ifndef SHUTTLE_PUBLICATION_SVH
`define SHUTTLE_PUBLICATION_SVH

// ── Publication completion handle (corresponds to shuttle::Publication) ──
// SV has no exceptions: subscriber failures surface via first_error(), and the user decides how to
// handle them.
//
// The deferred trigger is a separate class in a separate file (sv/shuttle/trigger.svh, the twin of
// include/shuttle/trigger.hpp), included after this one because after_pub takes this handle.
class shuttle_publication;
  local int pub_id_;
  function new(int pub_id);
    pub_id_ = pub_id;
  endfunction
  function int id();
    return pub_id_;
  endfunction
  function bit valid();
    return pub_id_ > 0;
  endfunction
  function bit done();
    return valid() && shuttle_c_pub_done_(pub_id_) != 0;
  endfunction
  // Block until all subscriber callbacks complete; timeout_fs = 0 means
  // wait forever (unit: femtoseconds)
  task wait_done(longint timeout_fs = 0);
    int status;
    if (!valid()) return;
    shuttle_c_wait_pub_(pub_id_, timeout_fs, status);
    if (status == SHUTTLE_WAIT_TIMEOUT)
      trace_pub_().error($sformatf("wait on Publication %0d timed out", pub_id_));
    else if (status == SHUTTLE_WAIT_FAILED) begin
      // A subscriber failure carries its own text; an internal error only has the DPI error
      // channel.
      automatic string why = first_error();
      if (why == "") why = shuttle_c_last_error_();
      trace_pub_().error($sformatf("wait on Publication %0d failed: %s", pub_id_, why));
    end else if (status == SHUTTLE_WAIT_CANCELLED)
      // Revoked while this wait was parked at a blocking point. Not an error and not a failure: the broker
      // settles the target as revoked, and whoever answers for it must not.
      trace_pub_().trace($sformatf("wait on Publication %0d was cancelled: the frame is revoked",
                                  pub_id_));
    else
      trace_pub_().trace($sformatf("publication %0d done (%0d/%0d subscribers finished)",
                                  pub_id_, finished(), subscriber_count()));
  endtask
  // ── Visibility counters (same names and semantics as C++ Publication) ──
  // Target subscriber count of this frame (snapshot at publish time, including the deferred part)
  function int subscriber_count();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 0) : 0;
  endfunction
  // Subscribers finished (successfully or not)
  function int finished();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 1) : 0;
  endfunction
  // Subscribers skipped by policy, to whom this frame will not be delivered
  function int skipped();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 2) : 0;
  endfunction
  // Subscribers deferred to the background serial chain, delivered later
  function int deferred();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 3) : 0;
  endfunction
  // Subscribers unsubscribed after the snapshot, never entered the callback (already counted in finished)
  function int retired();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 4) : 0;
  endfunction
  // Subscribers the publisher revoked before they finished (counted in finished)
  function int revoked();
    return valid() ? shuttle_c_pub_stat_(pub_id_, 5) : 0;
  endfunction
  // ── Revocation ──
  // Revoke this frame: targets not started are dropped, running callbacks get
  // their cleanup hook and are cancelled. 1 = this call revoked the frame,
  // 0 = already done or already revoked (idempotent per frame).
  function bit revoke();
    if (!valid()) return 0;
    return shuttle_c_pub_revoke_(pub_id_) == 1;
  endfunction
  // Whether revocation was ever accepted for this frame (stays 1 after completion)
  function bit revoke_requested();
    return valid() && shuttle_c_pub_revoking_(pub_id_) != 0;
  endfunction
  // Error message of the first failed subscriber (empty = no failure)
  function string first_error();
    if (!valid()) return "";
    return shuttle_c_pub_error_(pub_id_);
  endfunction
endclass

// ── Batch revocation (corresponds to shuttle::revoke_topic / revoke_all) ──
// Revoke every in-flight publication whose topic name matches `pattern` (NATS
// wildcards) / every in-flight publication; returns how many frames this call
// newly revoked. Active set only: future frames, retained values and topic
// sequence numbers are untouched, and neither call waits for the cancelled
// deliveries to unwind.
function automatic int shuttle_revoke_topic(string pattern);
  return shuttle_c_revoke_topic_(pattern);
endfunction

function automatic int shuttle_revoke_all();
  return shuttle_c_revoke_all_();
endfunction

// ── Batch waiting (corresponds to shuttle::wait_topic / wait_all) ─────────
// Wait for the in-flight publications matching `pattern` (NATS wildcards) /
// every in-flight publication, snapshotted when the task starts: frames
// published after that point are not waited for. A revoked frame still
// completes and satisfies the wait; failures are not aggregated. timeout_fs=0
// waits forever.
task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
  int status;
  shuttle_c_wait_topic_(pattern, timeout_fs, status);
  if (status == SHUTTLE_WAIT_TIMEOUT)
    trace_pub_().error($sformatf("wait_topic '%s' timed out", pattern));
  else if (status == SHUTTLE_WAIT_FAILED)
    trace_pub_().error($sformatf("wait_topic '%s' failed: %s", pattern,
                                 shuttle_c_last_error_()));
  else if (status == SHUTTLE_WAIT_CANCELLED)
    trace_pub_().trace($sformatf("wait_topic '%s' was cancelled", pattern));
  else
    trace_pub_().trace($sformatf("wait_topic '%s' completed", pattern));
endtask

task automatic shuttle_wait_all(longint timeout_fs = 0);
  int status;
  shuttle_c_wait_all_(timeout_fs, status);
  if (status == SHUTTLE_WAIT_TIMEOUT)
    trace_pub_().error("wait_all timed out");
  else if (status == SHUTTLE_WAIT_FAILED)
    trace_pub_().error($sformatf("wait_all failed: %s", shuttle_c_last_error_()));
  else if (status == SHUTTLE_WAIT_CANCELLED)
    trace_pub_().trace("wait_all was cancelled");
  else
    trace_pub_().trace("wait_all completed");
endtask

// ── Quiescence (corresponds to shuttle::quiesce_topic / quiesce_all) ──────
// Wait until no active publication matches `pattern` / no active publication
// remains. Unlike the waits above, frames published while this task is
// parked are picked up by the next pass. timeout_fs=0 waits forever.
task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
  int status;
  shuttle_c_quiesce_topic_(pattern, timeout_fs, status);
  if (status == SHUTTLE_WAIT_TIMEOUT)
    trace_pub_().error($sformatf("quiesce_topic '%s' timed out", pattern));
  else if (status == SHUTTLE_WAIT_FAILED)
    trace_pub_().error($sformatf("quiesce_topic '%s' failed: %s", pattern,
                                 shuttle_c_last_error_()));
  else if (status == SHUTTLE_WAIT_CANCELLED)
    trace_pub_().trace($sformatf("quiesce_topic '%s' was cancelled", pattern));
  else
    trace_pub_().trace($sformatf("quiesce_topic '%s' completed", pattern));
endtask

task automatic shuttle_quiesce_all(longint timeout_fs = 0);
  int status;
  shuttle_c_quiesce_all_(timeout_fs, status);
  if (status == SHUTTLE_WAIT_TIMEOUT)
    trace_pub_().error("quiesce_all timed out");
  else if (status == SHUTTLE_WAIT_FAILED)
    trace_pub_().error($sformatf("quiesce_all failed: %s", shuttle_c_last_error_()));
  else if (status == SHUTTLE_WAIT_CANCELLED)
    trace_pub_().trace("quiesce_all was cancelled");
  else
    trace_pub_().trace("quiesce_all completed");
endtask

`endif  // SHUTTLE_PUBLICATION_SVH

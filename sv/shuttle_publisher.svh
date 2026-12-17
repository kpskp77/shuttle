`ifndef SHUTTLE_PUBLISHER_SVH
`define SHUTTLE_PUBLISHER_SVH

// ── Shared protocol helpers ────────────────────────────────────────────
// Used by shuttle_publisher and shuttle_requester: both need the same conversion to
// the DPI open-array form and the same trigger scalars.

// Queue → dynamic array (DPI open-array parameters require dynamic arrays;
// VCS does not support unpacked arrays as function return types)
function automatic void shuttle_q2a_(const ref byte q[$], output byte a[]);
  a = new [q.size()];
  foreach (q[i]) a[i] = q[i];
endfunction

// Trigger → (trig_kind, trig_arg, trig_name) scalars; null means start
// immediately
function automatic void shuttle_trig_scalars_(shuttle_trigger trig, output int kind,
                                            output longint arg, output string name);
  kind = SHUTTLE_TRIG_NONE;
  arg  = 0;
  name = "";
  if (trig != null) begin
    kind = trig.kind_;
    // An SV-side condition carries the registry id; the built-in kinds carry their own argument.
    arg  = (kind == SHUTTLE_TRIG_SV) ? longint'(trig.publish_id()) : trig.arg_;
    name = trig.edge_name_;
  end
endfunction

// ── Typed publisher ────────────────────────────────────────────────────
// The type parameter T must satisfy the message-class convention at the top
// of this file (pack() + localparam type_tag).
class shuttle_publisher #(type T = byte);
  local string topic_;
  function new(string topic);
    topic_ = topic;
  endfunction

  // ── Publish family: names correspond 1:1 to publish_now / publish_serial /
  //    publish_ordered / publish_unordered on the C++ side; the scheduling
  //    flavor is in the function name — there is no mode argument ──────────

  // Message → dynamic array needed by the DPI open array (pack() produces a
  // queue; see the message-class convention at the top of this file)
  local function void pack_payload_(T msg, output byte payload[]);
    byte q[$];
    msg.pack(q);
    shuttle_q2a_(q, payload);
  endfunction

  // pub_id → handle; returns null on failure. loud=1 additionally logs at error level.
  // `publish_now` stays silent (under the reject policy, failure is the
  // expected outcome; the reason goes through shuttle_c_last_error_() and out
  // as a debug line); `serial`/`ordered`/`unordered` log because they are
  // fire-and-forget async interfaces where a failure must be visible
  // immediately.
  local function shuttle_publication wrap_(int pid, string what, bit loud);
    if (pid <= 0) begin
      if (loud)
        trace_pub_().error($sformatf("%s publish failed (topic='%s'): %s", what, topic_,
                                    shuttle_c_last_error_()));
      else  // publish_now: the reason is the only voice there is
        trace_pub_().debug($sformatf("%s publish failed (topic='%s'): %s", what, topic_,
                                    shuttle_c_last_error_()));
      return null;
    end
    trace_pub_().trace($sformatf("%s publish on '%s' accepted (pub %0d)", what, topic_, pid));
    begin
      shuttle_publication h = new(pid);
      return h;
    end
  endfunction

  // `publish_now`: synchronous callbacks on the publisher's stack; never
  // reaches a blocking point (invokes all subscribers with a nonblocking entry).
  // policy: how to handle targets whose entry is blocking (cannot be called
  //         on the caller's stack, i.e. the shuttle_sink invoke task);
  //         defaults to SHUTTLE_NOW_DEFER (hand to the background serial
  //         chain, callback later).
  //         — one registration has exactly one entry; the policy only sees
  //         that entry and is independent of whether the topic also has
  //         nonblocking subscribers.
  // Returns this frame's handle (same type as `serial`/`ordered`): the
  // nonblocking part has fully finished when it returns, skipped targets are
  // in skipped(), and deferred targets are still on the background chain —
  // done()/wait_done() cover that part.
  // Returns null on failure (see shuttle_c_last_error_()).
  function shuttle_publication publish_now(T msg, int policy = SHUTTLE_NOW_DEFER);
    byte payload[];
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_now_(topic_, T::type_tag, payload, policy, 0), "now", 1'b0);
  endfunction

  // `publish_serial`: background single-chain, in-order callbacks
  // (topic-level FIFO); returns the completion handle immediately.
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_serial_(topic_, T::type_tag, payload, kind, arg, name, 0),
                "serial", 1'b1);
  endfunction

  // `publish_ordered`: background, one task per subscriber, concurrent
  // callbacks; returns the completion handle immediately.
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_ordered_(topic_, T::type_tag, payload, kind, arg, name, 0),
                "ordered", 1'b1);
  endfunction

  // `publish_unordered`: background, one task per target, no chain and no
  // order guarantee; returns the completion handle immediately.
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_unordered_(topic_, T::type_tag, payload, kind, arg, name, 0),
                "unordered", 1'b1);
  endfunction

  // Responder shorthand: publish `msg` as the answer to `request`. The frame inherits
  // request.corr_id, which is what lets the C++ side route it to its Call. This is the SV
  // counterpart of serve() and the *only* place correlation is visible; publish_now /
  // publish_serial / publish_ordered / publish_unordered stay unaware of it (they leave corr_id 0), so a
  // publisher never has to think about correlation.
  //
  // It goes out through publish_now so that a nonblocking C++ requester has the answer on
  // its stack before this call returns (no task switch). `skip` keeps the rule that a blocking
  // entry on the response topic is simply never a reply target (counted in skipped()).
  function shuttle_publication reply(T msg, shuttle_meta request);
    byte payload[];
    pack_payload_(msg, payload);
    return wrap_(
        shuttle_c_publish_now_(topic_, T::type_tag, payload, SHUTTLE_NOW_SKIP, request.corr_id),
        "reply", 1'b1);
  endfunction

  // retained (latched): once enabled, the broker caches the latest frame
  // and new subscribers receive it immediately
  function void set_retained(bit r);
    string state = "cleared";
    if (r) state = "enabled";
    trace_pub_().debug($sformatf("retained %s for topic '%s'", state, topic_));
    shuttle_c_set_retained_(topic_, r);
  endfunction

endclass

`endif  // SHUTTLE_PUBLISHER_SVH

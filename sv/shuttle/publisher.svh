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
// T is the value type; C is the byte codec (defaults to T, whose reflected
// methods encode/decode it, or pass a codec such as shuttle_codec_i32 for a native
// type). The broker type identity is resolved from T through the tag registry
// (shuttle_type_tag #(T)::get()); it is independent of C and equals the C++ tag
// for reflected classes and canonical builtin scalars, e.g.
// shuttle_publisher #(int, shuttle_codec_i32) carries "i32".
class shuttle_publisher #(type T = byte, type C = T);
  local string topic_;
  local string tag_;
  local bit    valid_;
  local string error_;

  // Construction declares the concrete topic's type binding eagerly. Failure
  // leaves the handle invalid, keeps the reason in last_error(), and logs at
  // error level so a bad constructor cannot disappear unnoticed.
  function new(string topic);
    topic_ = topic;
    tag_   = shuttle_type_tag #(T)::get();
    valid_ = 0;
    error_ = "";
    if (shuttle_c_declare_topic_(topic_, tag_) == 0) begin
      valid_ = 1;
    end else begin
      error_ = shuttle_c_last_error_();
      trace_pub_().error($sformatf("publisher construction failed (topic='%s'): %s", topic_,
                                   error_));
    end
  endfunction

  function bit valid();
    return valid_;
  endfunction

  function string last_error();
    return error_;
  endfunction

  // ── Publish family: names correspond 1:1 to publish_now / publish_serial /
  //    publish_ordered / publish_unordered on the C++ side; the scheduling
  //    flavor is in the function name — there is no mode argument ──────────

  // Message → dynamic array needed by the DPI open array. The static codec entry
  // also lets a handle payload be null without dereferencing a null `this`.
  local function void pack_payload_(T msg, output byte payload[]);
    byte q[$];
    C::encode(q, msg);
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
  //         on the caller's stack, i.e. the shuttle_sink `shuttle_invoke` task);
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
    if (!valid_) return null;
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_now_(topic_, tag_, payload, policy, 0), "now", 1'b0);
  endfunction

  // `publish_serial`: background single-chain, in-order callbacks
  // (topic-level FIFO); returns the completion handle immediately.
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    if (!valid_) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_serial_(topic_, tag_, payload, kind, arg, name, 0),
                "serial", 1'b1);
  endfunction

  // `publish_ordered`: background, one task per subscriber, concurrent
  // callbacks; returns the completion handle immediately.
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    if (!valid_) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_ordered_(topic_, tag_, payload, kind, arg, name, 0),
                "ordered", 1'b1);
  endfunction

  // `publish_unordered`: background, one task per target, no chain and no
  // order guarantee; returns the completion handle immediately.
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
    byte payload[];
    int kind;
    longint arg;
    string name;
    if (!valid_) return null;
    shuttle_trig_scalars_(trig, kind, arg, name);
    pack_payload_(msg, payload);
    return wrap_(shuttle_c_publish_unordered_(topic_, tag_, payload, kind, arg, name, 0),
                "unordered", 1'b1);
  endfunction

  // Responder answer: publish `msg` as the answer to `request`. The frame inherits
  // request.corr_id, which is what lets the C++ side route it to its RequestHandle. This is the *only*
  // place correlation is visible; publish_now / publish_serial / publish_ordered /
  // publish_unordered stay unaware of it (they leave corr_id 0), so a publisher never has to
  // think about correlation.
  //
  // It goes out through publish_now so that a nonblocking C++ requester has the answer on
  // its stack before this call returns (no task switch). `skip` keeps the rule that a blocking
  // entry on the response topic is simply never a reply target (counted in skipped()).
  //
  // A revoked request is never answered: when reply() runs inside the callback of a request
  // frame whose revocation has been accepted, the answer is withheld and null is returned
  // without an error-level log. A callback that could not be interrupted at all (out-of-weave
  // blocking such as a plain SV #delay) therefore cannot answer a requester that already gave up.
  function shuttle_publication reply(T msg, shuttle_meta request);
    byte payload[];
    if (!valid_) return null;
    if (shuttle_c_frame_revoked_() != 0) begin
      trace_pub_().debug($sformatf("reply withheld: request frame revoked (topic='%s')", topic_));
      return null;
    end
    pack_payload_(msg, payload);
    return wrap_(
        shuttle_c_publish_now_(topic_, tag_, payload, SHUTTLE_NOW_SKIP, request.corr_id),
        "reply", 1'b1);
  endfunction

endclass

`endif  // SHUTTLE_PUBLISHER_SVH

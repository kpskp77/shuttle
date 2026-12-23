// ============================================================================
// shuttle_tests_ref.sv — objects crossing by reference through the broker
//
// A reference is one more codec: the handle class uses the ordinary reflection macros with
// `shuttle_this(shuttle_ref #(T)) as its only entry, so the standard publisher, mailbox,
// subscription and requester/serve carry a handle as its payload unchanged. The table that maps
// the 4-byte id to the object stays internal; the object class FObj carries a queue and a nested
// handle, i.e. the things the encoding fundamentally cannot hold, so resolving to the same
// handle is the only way a receiver can see them at all.
//
// case_ref_xlang pairs with tests/shuttle_tests_ref.cpp, whose FObj struct mirrors the
// 4-byte reference and routes it back untouched without resolving it.
// ============================================================================

module shuttle_tests_ref;
  timeunit 1ns; timeprecision 1ps;

  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_now / weave_ns: time never leaves the femtosecond scale
  import shuttle_tests_runner::*;

  // The object that crosses by reference: a plain class, no reflection, free to hold anything.
  class FObj;
    int          v;
    string       s;
    FObj         inner;
    int unsigned hist[$];
    function new(int v_ = 0, string s_ = "");
      v = v_;
      s = s_;
    endfunction
    `shuttle_reflect_begin(FObj)
      `shuttle_this(shuttle_ref #(FObj))
    `shuttle_reflect_end
  endclass

  // Queues of references are the ordinary vector codec over shuttle_ref #(T).
  class FObjVecMsg;
    FObj objs[$];
    `shuttle_reflect_begin(FObjVecMsg)
      `shuttle_field(objs, shuttle_vec_ref #(FObj))
    `shuttle_reflect_end
  endclass

  // Callback form: the sink receives the ordinary payload and decodes the handle itself.
  // One class can hold one entry of each kind — invoke is a task, invoke_nb a function.
  class FWatch implements shuttle_sink, shuttle_sink_nb;
    int  n;
    FObj last;
    function new();
      n    = 0;
      last = null;
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      n++;
      last = FObj::unpack(payload);
    endtask
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      n++;
      last = FObj::unpack(payload);
    endfunction
  endclass

  // A blocking sink may consume simulation time: the delivery task enters out-of-weave blocking in the delay and
  // simulation time advances, instead of the chain deadlocking. A nonblocking sink cannot express this —
  // the compiler rejects a timing control in a function.
  class FSlow implements shuttle_sink;
    int     n;
    FObj    last;
    longint stamp;
    function new();
      n     = 0;
      last  = null;
      stamp = 0;
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      last = FObj::unpack(payload);
      #(100ns);
      stamp = weave_now();
      n++;
    endtask
  endclass

  task automatic case_ref_vector();
    automatic FObjVecMsg m = new();
    automatic FObj       a = new (11, "a");
    automatic FObj       b = new (22, "b");
    automatic byte       q[$];
    automatic byte       raw[];
    automatic FObjVecMsg got;
    m.objs.push_back(a);
    m.objs.push_back(b);
    FObjVecMsg::encode(q, m);
    check(q.size() == 12, "ref.vec_size");
    check(q[0] == 8'h00 && q[1] == 8'h00 && q[2] == 8'h00 && q[3] == 8'h02,
          "ref.vec_count");
    raw = new[q.size()];
    foreach (q[i]) raw[i] = q[i];
    got = FObjVecMsg::unpack(raw);
    check(got != null, "ref.vec_unpack");
    if (got != null) begin
      check(got.objs.size() == 2, "ref.vec_elements");
      if (got.objs.size() == 2) begin
        check(got.objs[0] == a, "ref.vec_same_first_handle");
        check(got.objs[1] == b, "ref.vec_same_second_handle");
      end
    end
    shuttle_ref #(FObj)::clear();
  endtask

  task automatic case_ref_basic();
    automatic shuttle_publisher #(FObj) pub = new ("ref.basic");
    automatic shuttle_mailbox #(FObj)  box = new ("ref.basic");
    automatic shuttle_mailbox_item #(FObj) item;
    automatic FObj                     obj = null;
    automatic FObj                     got = null;
    automatic shuttle_publication      h = null;
    obj = new (7, "seven");
    h   = pub.publish_serial(obj);
    check(h != null, "ref.basic_published");
    if (h != null) h.wait_done();
    check(box.size() == 1, "ref.basic_frame");
    check(box.try_recv(item), "ref.basic_recv");
    got = item.value;
    check(got == obj, "ref.same_handle");
    check(got != null && got.v == 7 && got.s == "seven", "ref.fields");
    check(box.try_recv(item) == 0 && item == null, "ref.basic_drained_item");
    shuttle_ref #(FObj)::free(obj);
  endtask

  task automatic case_ref_mutation();
    automatic shuttle_publisher #(FObj) pub = new ("ref.mutate");
    automatic FWatch                    watch = new ();
    automatic shuttle_subscription      sub = null;
    automatic FObj                      obj = null;
    automatic shuttle_publication       h = null;
    sub = shuttle_subscribe("ref.mutate", watch, FObj::type_tag);
    check(sub != null, "ref.mutate_subscribed");
    obj = new (1, "");
    h   = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    check(watch.n == 1 && watch.last == obj, "ref.mutate_delivered");
    // Same handle on the receiver side: what the sender does after the publish is visible.
    obj.hist.push_back(42);
    obj.v = 2;
    check(watch.last.hist.size() == 1 && watch.last.hist[0] == 42, "ref.shared_queue");
    check(watch.last.v == 2, "ref.shared_field");
    sub.unsubscribe();
    shuttle_ref #(FObj)::free(obj);
  endtask

  task automatic case_ref_modes();
    automatic shuttle_publisher #(FObj) pub = new ("ref.modes");
    automatic shuttle_mailbox #(FObj)  box = new ("ref.modes");
    automatic shuttle_mailbox_item #(FObj) item;
    automatic FObj                     obj = null;
    automatic FObj                     got = null;
    automatic shuttle_publication      h = null;
    obj = new (3, "");
    // publish_now reaches the mailbox's nonblocking entry inline; publish_ordered goes
    // through the background chain. Both carry the same reference.
    check(pub.publish_now(obj) != null, "ref.modes_now");
    h = pub.publish_ordered(obj);
    if (h != null) h.wait_done();
    check(box.size() == 2, "ref.modes_frames");
    check(box.try_recv(item) && item.value == obj, "ref.modes_same_handle");
    check(box.try_recv(item) && item.value == obj, "ref.modes_same_handle_2");
    shuttle_ref #(FObj)::free(obj);
  endtask

  task automatic case_ref_callbacks();
    automatic shuttle_publisher #(FObj) pub = new ("ref.callbacks");
    automatic FWatch                    blocking_watch = new ();
    automatic FWatch                    nb_watch = new ();
    automatic shuttle_subscription      blocking_sub = null;
    automatic shuttle_subscription      nb_sub = null;
    automatic FObj                      obj = null;
    automatic shuttle_publication       h = null;
    blocking_sub = shuttle_subscribe("ref.callbacks", blocking_watch, FObj::type_tag);
    nb_sub = shuttle_subscribe_nb("ref.callbacks", nb_watch, FObj::type_tag);
    check(blocking_sub != null && nb_sub != null, "ref.callbacks_subscribed");
    obj = new (5, "five");
    // publish_now reaches nonblocking entries only; SKIP (not the default DEFER, which would
    // still land the frame on the blocking subscriber through the background chain).
    void'(pub.publish_now(obj, SHUTTLE_NOW_SKIP));
    check(nb_watch.n == 1, "ref.callbacks_nb_inline");
    check(blocking_watch.n == 0, "ref.callbacks_blocking_skipped");
    // serial reaches both: nonblocking inline, blocking on the delivery task.
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    check(nb_watch.n == 2 && blocking_watch.n == 1, "ref.callbacks_serial_both");
    check(blocking_watch.last == obj && nb_watch.last == obj, "ref.callbacks_handles");
    // Unsubscribing stops delivery; the other registration is untouched.
    blocking_sub.unsubscribe();
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    check(blocking_watch.n == 1 && nb_watch.n == 3, "ref.callbacks_unsubscribed");
    nb_sub.unsubscribe();
    shuttle_ref #(FObj)::free(obj);
  endtask

  // Reference receiver whose registration carries a cleanup hook: the hook runs in the revoking
  // process and gets the *resolved* handle (the same object invoke got), while the callback
  // itself runs on — it is parked in a plain SV delay, which is out-of-weave blocking — and the
  // target is still counted revoked. The broker decides that; the sink declares nothing.
  class FRevoke implements shuttle_cleanup_sink;
    int     n;
    int     hook_n;
    FObj    last;
    FObj    hook_last;
    longint hook_seq;
    function new();
      n         = 0;
      hook_n    = 0;
      last      = null;
      hook_last = null;
      hook_seq  = -1;
    endfunction
    virtual task invoke(input byte payload[], input shuttle_meta meta);
      last = FObj::unpack(payload);
      n++;
      #(10ns);  // no cooperation, no declaration: the callback simply keeps running
    endtask
    virtual function void cleanup(input byte payload[], input shuttle_meta meta);
      hook_last = FObj::unpack(payload);
      hook_n++;
      hook_seq = meta.topic_seq;
    endfunction
  endclass

  // One receiver, two reference types. SV has no overloading, so FMulti implements the untyped
  // nonblocking entry once and decodes each arm through the codec — the multi-type shape every
  // untyped sink uses.
  class SObj;
    int v;
    function new(int v_ = 0);
      v = v_;
    endfunction
    `shuttle_reflect_begin(SObj)
      `shuttle_this(shuttle_ref #(SObj))
    `shuttle_reflect_end
  endclass

  class FMulti implements shuttle_sink_nb;
    int  f_n;
    int  s_n;
    FObj last_f;
    SObj last_s;
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      if (meta.type_tag == "FObj") begin
        last_f = FObj::unpack(payload);
        f_n++;
      end else if (meta.type_tag == "SObj") begin
        last_s = SObj::unpack(payload);
        s_n++;
      end
    endfunction
  endclass

  task automatic case_ref_multi();
    automatic FMulti                    multi = new ();
    automatic shuttle_publisher #(FObj) fpub = new ("ref.multi.f");
    automatic shuttle_publisher #(SObj) spub = new ("ref.multi.s");
    automatic FObj                      fobj = new (13, "thirteen");
    automatic SObj                      sobj = new (14);
    automatic shuttle_subscription       fsub = null;
    automatic shuttle_subscription       ssub = null;
    automatic shuttle_publication        h = null;
    // The same sink object, two registrations: whichever tag the frame carries picks the arm.
    fsub = shuttle_subscribe_nb("ref.multi.f", multi, FObj::type_tag);
    ssub = shuttle_subscribe_nb("ref.multi.s", multi, SObj::type_tag);
    check(fsub != null && ssub != null, "ref.multi_subscribed");
    h = fpub.publish_serial(fobj);
    if (h != null) h.wait_done();
    h = spub.publish_serial(sobj);
    if (h != null) h.wait_done();
    check(multi.f_n == 1 && multi.last_f == fobj, "ref.multi_first_type");
    check(multi.s_n == 1 && multi.last_s == sobj, "ref.multi_second_type");
    // Nothing was dropped into the other arm.
    check(multi.f_n + multi.s_n == 2, "ref.multi_no_extra_delivery");
    fsub.unsubscribe();
    ssub.unsubscribe();
    shuttle_ref #(FObj)::free(fobj);
    shuttle_ref #(SObj)::free(sobj);
  endtask

  task automatic case_ref_retained();
    automatic shuttle_publisher #(FObj) pub = new ("ref.retained");
    automatic shuttle_mailbox #(FObj)  box = null;
    automatic shuttle_mailbox_item #(FObj) item;
    automatic FObj                     obj = null;
    automatic FObj                     got = null;
    automatic shuttle_publication      h = null;
    obj = new (9, "nine");
    obj.hist.push_back(1);
    pub.set_retained(1);
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    // A subscriber that arrives after the publish still resolves: the retained frame carries
    // the reference, and the table lookup happens when the retained frame is delivered.
    box = new ("ref.retained");
    check(box.size() == 1, "ref.retained_replayed");
    check(box.try_recv(item), "ref.retained_recv");
    got = item.value;
    check(got == obj && got.hist.size() == 1, "ref.retained_same_handle");
    shuttle_ref #(FObj)::free(obj);
  endtask

  task automatic case_ref_lifetime();
    automatic shuttle_publisher #(FObj) pub = new ("ref.lifetime");
    automatic shuttle_mailbox #(FObj)  box = new ("ref.lifetime");
    automatic shuttle_mailbox_item #(FObj) item;
    automatic FObj                     obj = null;
    automatic FObj                     other = null;
    automatic FObj                     got = null;
    automatic shuttle_publication      h = null;
    obj = new (1, "one");
    other = new (2, "two");
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    check(box.size() == 1, "ref.lifetime_frames");
    check(box.try_recv(item), "ref.lifetime_first_recv");
    got = item.value;
    check(got == obj, "ref.lifetime_first");
    // shuttle_ref #(FObj)::free drops the reference binding; publishing the same object again
    // binds a fresh one
    // (ids are never reused, so a stale frame can never alias another object).
    shuttle_ref #(FObj)::free(obj);
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    h = pub.publish_serial(other);
    if (h != null) h.wait_done();
    check(box.size() == 2, "ref.lifetime_frames_2");
    check(box.try_recv(item), "ref.lifetime_after_free_recv");
    got = item.value;
    check(got == obj, "ref.lifetime_after_free");
    check(box.try_recv(item), "ref.lifetime_other_recv");
    got = item.value;
    check(got == other, "ref.lifetime_other");
    // shuttle_ref #(FObj)::clear() drops every binding for this type; the next publish rebinds.
    shuttle_ref #(FObj)::clear();
    h = pub.publish_serial(other);
    if (h != null) h.wait_done();
    check(box.try_recv(item), "ref.lifetime_after_clear_recv");
    got = item.value;
    check(got == other, "ref.lifetime_after_clear");
    shuttle_ref #(FObj)::clear();
  endtask

  // Reference inside a value message: request/response uses the *existing* shuttle_requester and
  // a plain sink answering with shuttle_publisher::reply — a reflected message may carry an
  // object next to its data, and the handle class is its field codec directly.
  class AskObj;
    FObj         obj;
    logic [31:0] mode;
    `shuttle_reflect_begin(AskObj)
      `shuttle_field(obj, FObj)
      `shuttle_field(mode, shuttle_u32)
    `shuttle_reflect_end
  endclass

  class RspVal;
    logic [31:0] mode;
    int          v;
    `shuttle_reflect_begin(RspVal)
      `shuttle_field(mode, shuttle_u32)
      `shuttle_field(v, shuttle_i32)
    `shuttle_reflect_end
  endclass

  class FObjResponder implements shuttle_sink_nb;
    local shuttle_publisher #(RspVal) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      AskObj req;
      RspVal r;
      req    = AskObj::unpack(payload);
      r      = new ();
      // Reading the object here is possible only because the frame carried a reference.
      r.mode = req.mode;
      r.v    = (req.obj != null) ? req.obj.v : -1;
      void'(pub_.reply(r, meta));
    endfunction
  endclass

  task automatic case_ref_requester();
    automatic FObjResponder                       hdl = new ("ref.rq.resp");
    automatic shuttle_subscription                svc = shuttle_subscribe_nb("ref.rq.req", hdl,
                                                                              AskObj::type_tag);
    automatic shuttle_requester #(AskObj, RspVal) rq = new ("ref.rq.req", "ref.rq.resp");
    automatic FObj                                obj = new (41, "forty-one");
    automatic AskObj                              req = new ();
    automatic shuttle_call #(RspVal)              call;
    automatic RspVal                              rsp;
    automatic bit                                 ok = 0;
    check(rq.valid() && svc != null, "ref.rq.valid");
    req.obj  = obj;
    req.mode = 32'd7;
    call     = rq.send_now(req);
    check(call != null, "ref.rq.call");
    if (call != null) call.recv(ok, rsp, 5000 * 10us);
    check(ok && rsp.mode == 32'd7, "ref.rq_reply");
    check(rsp.v == 41, "ref.rq_object_resolved");
    check(rq.stale_responses() == 0, "ref.rq_no_stale");
    shuttle_ref #(FObj)::free(obj);
  endtask

  // Cross-language: the C++ peer sees a plain u32 and routes it back untouched; only the SV side
  // resolves it back to the handle.
  task automatic case_ref_xlang();
    // Cross-language: the default tag is the class token "FObj", the C++ mirror's spelling.
    automatic shuttle_publisher #(FObj) pub = new ("ref.echo.req");
    automatic shuttle_mailbox #(FObj)   box = new ("ref.echo.resp");
    automatic shuttle_mailbox_item #(FObj) item;
    automatic FObj                      obj = null;
    automatic FObj                       got = null;
    automatic shuttle_publication        h = null;
    automatic integer                    i = 0;
    xlang_barrier("case11");
    obj = new (11, "eleven");
    h   = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    while (box.size() == 0 && i < 100_000) begin
      #(10us);
      i++;
    end
    check(box.size() == 1, "ref.xlang_echo_frame");
    check(box.try_recv(item), "ref.xlang_recv");
    got = item.value;
    check(got == obj, "ref.xlang_same_handle");
    check(got != null && got.v == 11 && got.s == "eleven", "ref.xlang_fields");
    shuttle_ref #(FObj)::free(obj);
    g_xlang_done++;
  endtask

  task automatic case_ref_blocking_time();
    automatic shuttle_publisher #(FObj) pub = new ("ref.blocking");
    automatic FSlow                      slow = new ();
    automatic shuttle_subscription       sub = null;
    automatic FObj                       obj = new (23, "twenty-three");
    automatic shuttle_publication        h = null;
    automatic longint                    started = weave_now();
    sub = shuttle_subscribe("ref.blocking", slow, FObj::type_tag);
    check(sub != null, "ref.blocking_subscribed");
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();
    check(slow.n == 1, "ref.blocking_delivered");
    // The callback ran after its own delay: the frame completed only once the task returned.
    check(slow.stamp - started >= weave_ns(100), "ref.blocking_consumed_time");
    sub.unsubscribe();
    shuttle_ref #(FObj)::free(obj);
  endtask

  // ── Revocation of a running reference delivery: the hook sees the resolved handle ──────
  task automatic case_ref_revoke();
    automatic shuttle_publisher #(FObj) pub = new ("ref.revoke");
    automatic FRevoke                    sink = new ();
    automatic shuttle_subscription       sub = null;
    automatic FObj                       obj = new (31, "thirty-one");
    automatic FObj                       obj2 = new (32, "thirty-two");
    automatic shuttle_publication        h = null;
    automatic shuttle_publication        later = null;
    sub = shuttle_subscribe_with_cleanup("ref.revoke", sink, FObj::type_tag);
    check(sub != null, "ref.rev_subscribed");
    h = pub.publish_serial(obj);
    for (int i = 0; i < 10_000 && sink.n == 0; i++) #(1ns);  // let the callback enter
    check(sink.n == 1, "ref.rev_callback_entered");
    check(h.done() == 0, "ref.rev_still_running");
    check(h.revoke() != 0, "ref.rev_accepted");
    check(sink.hook_n == 1, "ref.rev_hook_ran");
    check(sink.hook_last == obj, "ref.rev_hook_same_handle");
    check(sink.hook_seq > 0, "ref.rev_hook_meta");
    h.wait_done();
    check(h.revoked() == 1, "ref.rev_counted_revoked");
    check(h.first_error() == "", "ref.rev_no_failure");
    check(h.revoke() == 0, "ref.rev_idempotent");
    // The chain was released, so a later frame still arrives.
    later = pub.publish_serial(obj2);
    later.wait_done();
    check(sink.n == 2 && sink.last == obj2, "ref.rev_chain_continues");
    sub.unsubscribe();
    shuttle_ref #(FObj)::clear();
  endtask

  task automatic run_cases();
    case_ref_vector();
    case_ref_basic();
    case_ref_mutation();
    case_ref_modes();
    case_ref_callbacks();
    case_ref_revoke();
    case_ref_blocking_time();
    case_ref_multi();
    case_ref_retained();
    case_ref_lifetime();
    case_ref_requester();
  endtask

endmodule

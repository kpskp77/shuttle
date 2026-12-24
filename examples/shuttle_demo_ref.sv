// ============================================================================
// shuttle_demo_ref.sv — objects crossing the broker by reference
//
// Compile order: weave_pkg.sv → sv/shuttle/shuttle_pkg.sv → this file.
// The C++ twin is examples/shuttle_demo_ref.cpp: it mirrors the encoded form with `struct
// Sample { uint32_t object; }` and forwards the frame untouched — a reference is data in the
// encoding, only the owning side resolves it. Both sides use the class/struct token "Sample" as
// the tag.
//
// A reference is one more codec: the ordinary reflection macros with
// `shuttle_this(shuttle_ref #(Sample)) make the handle class an ordinary reflected message
// type, so the standard publisher, mailbox, subscription and requester/serve carry a Sample
// directly, unchanged.
//
// What this module shows:
//   · a publisher, a mailbox and a callback entry over one object — the same trio the value path
//     has, with no id in sight;
//   · the object survives the round trip through C++ and resolves back to the *same* handle, with
//     its state (a queue the encoding could never carry) intact;
//   · `shuttle_ref #(Sample)::free(obj)` is the lifetime verb, and an id nobody holds is a loud error,
//     never a silent alias;
//   · request/response carries a reference by declaring a Sample field directly: the ordinary
//     `shuttle_requester` plus a sink answering with `shuttle_publisher::reply` sends an object
//     next to its data, and the responder reads that object.
// ============================================================================

module shuttle_demo_ref;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import weave_pkg::*;  // weave_us / weave_now: durations and stamps in femtoseconds

  // The object: reflected with one whole-handle field; its own members stay out of the encoding.
  class Sample;
    int unsigned seq;
    int unsigned hist[$];
    function new(int unsigned seq_ = 0);
      seq = seq_;
    endfunction
    `shuttle_reflect_begin(Sample)
      `shuttle_this(shuttle_ref #(Sample))
    `shuttle_reflect_end
  endclass

  // Callback form of the same delivery: the sink decodes the handle from the ordinary payload.
  class SampleWatch implements shuttle_sink_nb;
    int    count = 0;
    Sample last;
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      count++;
      last = shuttle_packer #(Sample)::unpack(payload);
    endfunction
  endclass

  // The C++ interposer republishes a ready frame on "ref.demo.ready"; this sink only counts
  // frames — the payload is a reference this side never resolves (no object behind it).
  class ReadyWatch implements shuttle_sink_nb;
    int count = 0;
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      count++;
    endfunction
  endclass

  // Request/response with a reference in the request. A reflected message may declare a Sample
  // field like any other codec, so the request carries 4 encoded bytes and the responder sees
  // the same handle.
  class SampleAsk;
    Sample       obj;
    logic [31:0] mode;
    `shuttle_reflect_begin(SampleAsk)
      `shuttle_field(obj, Sample)
      `shuttle_field(mode, shuttle_u32)
    `shuttle_reflect_end
  endclass

  class SampleAnswer;
    logic [31:0] mode;
    int          seq;
    `shuttle_reflect_begin(SampleAnswer)
      `shuttle_field(mode, shuttle_u32)
      `shuttle_field(seq, shuttle_i32)
    `shuttle_reflect_end
  endclass

  // Reads the object the request carried: possible only because the field resolved through the
  // table to the sender's handle, not to a copy. A plain sink answers through pub.reply, which
  // echoes meta.corr_id back to the requester.
  class SampleEcho implements shuttle_sink_nb;
    local shuttle_publisher #(SampleAnswer, SampleAnswer, SampleAnswer::type_tag) pub_;
    function new(string resp_topic);
      pub_ = new (resp_topic);
    endfunction
    virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
      SampleAsk req;
      SampleAnswer r;
      req    = shuttle_packer #(SampleAsk)::unpack(payload);
      r      = new ();
      r.mode = req.mode;
      r.seq  = (req.obj != null) ? req.obj.seq + req.obj.hist.size() : -1;
      void'(pub_.reply(r, meta));
    endfunction
  endclass

  task automatic run();
    automatic shuttle_publisher #(Sample, Sample, Sample::type_tag)        pub = new ("ref.demo.req");
    automatic shuttle_mailbox #(Sample, Sample, Sample::type_tag)          box = new ("ref.demo.resp");
    automatic SampleWatch                        watch = new ();
    automatic ReadyWatch                         ready = new ();
    automatic shuttle_subscription               hit = shuttle_subscribe_nb("ref.demo.req", watch,
                                                                              Sample::type_tag);
    automatic shuttle_subscription               hello = shuttle_subscribe_nb("ref.demo.ready",
                                                                              ready, "Sample");
    automatic Sample                             obj = new (3);
    automatic Sample                             got = null;
    automatic shuttle_mailbox_item #(Sample)     item;
    automatic shuttle_publication                h;
    automatic shuttle_publisher #(Sample, Sample, Sample::type_tag)        fin = new ("ref.demo.done");

    // The echo topic must have a subscriber before the request goes out; the C++ ready frame
    // says it is there, and bounds the handshake so a broken demo fails instead of hanging. The
    // C++ side keeps republishing until "ref.demo.done" arrives, so a ready frame sent before
    // this subscription is not lost.
    for (int i = 0; i < 5000 && ready.count == 0; i++) #(10us);
    if (ready.count == 0) $error("reference demo: the C++ interposer never announced itself");

    obj.hist.push_back(1);
    h = pub.publish_serial(obj);
    if (h != null) h.wait_done();

    for (int i = 0; i < 5000 && box.size() == 0; i++) #(10us);
    if (!box.try_recv(item)) $error("reference demo: the echoed reference never came back");
    got = item.value;
    if (got != obj) $error("reference demo: the echo resolved to another object");
    if (got != null && got.hist.size() != 1)
      $error("reference demo: the object lost its state");
    if (watch.count != 1 || watch.last != obj)
      $error("reference demo: the callback entry saw another object");

    // Request/response carrying a reference: the ordinary shuttle_requester plus a plain sink
    // does the work, because the reference is just a field of the request message. The responder
    // is nonblocking, so the answer is already queued when send_now returns.
    begin
      automatic SampleEcho                                   echo_h = new ("ref.demo.answer");
      automatic shuttle_subscription                         svc    = shuttle_subscribe_nb(
          "ref.demo.ask", echo_h, SampleAsk::type_tag);
      automatic shuttle_requester #(SampleAsk, SampleAnswer, SampleAsk, SampleAnswer, SampleAsk::type_tag, SampleAnswer::type_tag) rq     = new ("ref.demo.ask",
          "ref.demo.answer");
      automatic SampleAsk                 ask    = new ();
      automatic shuttle_call #(SampleAnswer) call;
      automatic SampleAnswer              answer;
      automatic bit                       ok;

      if (svc == null) $error("reference demo: responder registration failed");
      if (!rq.valid()) $error("reference demo: requester: %0s", rq.last_error());
      ask.obj  = obj;
      ask.mode = 32'd9;
      call     = rq.send_now(ask);
      if (call == null) $error("reference demo: the reference request was not published");
      call.recv(ok, answer, weave_us(1));
      if (ok != 1 || answer == null || answer.mode != 32'd9)
        $error("reference demo: the reference request got no answer");
      if (answer.seq != int'(obj.seq + obj.hist.size()))
        $error("reference demo: the responder saw another object");
      svc.unsubscribe();
    end

    // Tell the C++ interposer the round trip is over, so it can return: whoever forwards a
    // reference must stay subscribed for as long as the request is in flight.
    fin.publish_now(obj);

    // Drop the binding: from here the object is unreachable by reference, which is the only
    // lifetime rule the user has to remember.
    shuttle_ref #(Sample)::free(obj);
  endtask

endmodule

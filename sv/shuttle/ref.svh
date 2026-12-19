`ifndef SHUTTLE_REF_SVH
`define SHUTTLE_REF_SVH

// ── Reference messaging: objects travel by reference, the frame carries an id ──
// A broker frame is a value with declared fields, so a class holding a queue, a nested
// handle or an interface can never be a payload. This file is the sanctioned way to send
// one anyway, without learning a new mechanism: the payload is a 4-byte id and the type tag
// defaults to $typename(T), so the frame is an ordinary value frame — name ∩ type targeting, retained
// replay, triggers, serial/ordered/unordered/now ordering and cross-language routing all behave
// exactly as for a reflected message class.
//
//   class FObj;  // the object: any class, no reflection needed
//     int v; int hist[$];
//   endclass
//
//   shuttle_ref_publisher #(FObj) pub = new("demo.obj");
//   shuttle_publication h = pub.publish_serial(obj);      // same quartet as shuttle_publisher
//   shuttle_ref_mailbox #(FObj) box = new("demo.obj");    // same shape as shuttle_mailbox
//   automatic shuttle_ref_mailbox_item #(FObj) item;
//   if (box.try_recv(item)) ...                           // item.value === obj
//
// The id table below is internal — users never see an id. Only the owning side resolves;
// a peer that just forwards the frame treats the payload as data.
//
// Request/response needs no reference flavour either: shuttle_requester and shuttle_serve carry
// any reflected message, and a message may embed a reference next to its data through
// shuttle_ref_codec (typedef + `shuttle_field`, see the codec section below).
//
// Constraints that follow from "the id is a table index":
//   · T must be the *same* class type on every side that names it (declare it in a package
//     or in a file both sides include): the table is per-T. The default tag is $typename(T),
//     which carries the declaring scope ("my_module.FObj"), so a *cross-language* peer passes
//     the mirror's spelling explicitly — the last argument, exactly like shuttle_mailbox's
//     type_tag — and a C++ peer reflects that name on a struct with one u32 field.
//   · the table holds a strong reference. The publisher drops an object with free(obj)
//     (or clear()) once no in-flight or retained frame carries it; a frame whose id was
//     freed is a loud error line at delivery, never a silent alias onto another object.
//   · ids are allocated monotonically and never reused.
//
// One class, several reference types. SV has no overloading, so a class cannot implement
// shuttle_ref_sink #(A) and shuttle_ref_sink #(B) at once — both declare invoke_ref, and the
// compiler reports the second as "identifier previously declared" (the same holds for two
// shuttle_ref_sink_nb, which both declare invoke_ref_nb). Three shapes work instead; pick by what
// the receiver needs:
//   · an open-ended type set: implement the untyped shuttle_sink / shuttle_sink_nb once and
//     dispatch on meta.type_tag, one line per arm through shuttle_ref_msg #(T)::unpack(payload) —
//     the mirror of T::unpack(payload) on the value path;
//   · a type hierarchy: one shuttle_ref_sink #(Base) (or its _nb flavour), $cast down inside
//     invoke_ref (the encoded tag is then the base's name, so a subscriber filtering on a derived
//     name does not match);
//   · queue semantics: one shuttle_ref_mailbox #(T) per type, drained by one service loop — no
//     adapter class at all.
// Untyped callbacks that want to stay fully static use one 4-line adapter class per type (each
// implementing the typed interface for one type — blocking or nonblocking — and forwarding to a
// plain method of the owner): distinct classes never share a method name, so nothing collides.

// ── Internal id table (per #(T) specialization) ────────────────────────
// by_id_ is the id → object map; ids_/objs_ is the reverse cache that keeps a re-published
// object on one id. A queue with a linear scan, not an associative array, because VCS 2018.09
// does not accept a handle as an associative-array index.
class shuttle_ref_table_ #(type T);
  static T            by_id_[int unsigned];
  static int unsigned next_ = 1;
  static T            objs_[$];
  static int unsigned ids_[$];

  static function int unsigned id_of_(input T obj);
    if (obj == null) begin
      trace_pub_().error($sformatf("null handle published (tag \"%s\")", $typename(T)));
      return 0;
    end
    foreach (objs_[i])
      if (objs_[i] == obj) return ids_[i];
    begin
      int unsigned id = next_++;
      by_id_[id] = obj;
      objs_.push_back(obj);
      ids_.push_back(id);
      return id;
    end
  endfunction

  static function T of_id_(input int unsigned id);
    if (id == 0) return null;  // malformed frame: shuttle_ref_unpack_ already spoke
    if (by_id_.exists(id)) return by_id_[id];
    trace_sub_().error(
        $sformatf("frame carries unknown object id %0d (tag \"%s\") — freed, or sent by another type",
                  id, $typename(T)));
    return null;
  endfunction

  // Quiet probe, for callers that must not trip the loud path.
  static function bit known_(input int unsigned id);
    return by_id_.exists(id);
  endfunction

  static function bit free_obj_(input T obj);
    foreach (objs_[i]) begin
      if (objs_[i] == obj) begin
        by_id_.delete(ids_[i]);
        objs_.delete(i);
        ids_.delete(i);
        return 1;
      end
    end
    return 0;
  endfunction
endclass

// ── Encoded form: one u32 through the standard codec ──────────────────
// The reference is encoded by shuttle_u32, i.e. exactly the codec a reflected `logic [31:0]`
// field uses, so the bytes are the C++ Reader/Writer's big-endian u32 with no second byte
// layout to keep in sync. A malformed frame (cannot happen through the broker) is reported
// once here and yields id 0, which no table entry ever has.
function automatic void shuttle_ref_pack_(input int unsigned id, output byte payload[]);
  byte q[$];
  shuttle_u32::pack_obj(q, id);
  shuttle_q2a_(q, payload);
endfunction

function automatic int unsigned shuttle_ref_unpack_(input byte payload[]);
  int          pos = 0;
  int unsigned id;
  if (payload.size() != 4) begin
    trace_sub_().error($sformatf("a reference frame must be 4 bytes, got %0d", payload.size()));
    return 0;
  end
  shuttle_u32::unpack_into(payload, pos, id);
  return id;
endfunction

// ── Whole-frame resolve: payload → handle ─────────────────────────────
// For a sink that receives several reference types. A typed sink cannot be implemented twice by
// one class (see the header), so such a receiver implements shuttle_sink_nb once and dispatches
// on meta.type_tag — this is the one-liner per arm, and no id reaches the caller:
//
//   virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
//     if (meta.type_tag == "FObj") last_f = shuttle_ref_msg #(FObj)::unpack(payload);
//     else if (meta.type_tag == "SObj") last_s = shuttle_ref_msg #(SObj)::unpack(payload);
//   endfunction
class shuttle_ref_msg #(type T);
  static function T unpack(input byte payload[]);
    return shuttle_ref_table_ #(T)::of_id_(shuttle_ref_unpack_(payload));
  endfunction
endclass

// ── Codec: a reference as a field of an ordinary message ───────────────
// A value message may embed references; `shuttle_field` takes a codec *name*, so a
// parameterized codec arrives through a typedef:
//
//   typedef shuttle_ref_codec #(FObj) FObj_link;
//   class AskObj;
//     FObj         obj;      // 4 bytes in the encoding, resolved through the table
//     logic [31:0] mode;
//     `shuttle_reflect_begin(AskObj)
//       `shuttle_field(obj, FObj_link)
//       `shuttle_field(mode, shuttle_u32)
//     `shuttle_reflect_end
//   endclass
//
// This is why the reference path has no requester of its own: request/response, serve,
// mailbox and publisher already carry any reflected message, and a message may carry an
// object next to its data. Vector fields and nested messages compose the same way (wrap the
// codec in the usual shim, see sv/shuttle/codec.svh).
class shuttle_ref_codec #(type T);
  static function void pack_obj(ref byte q[$], input T v);
    if (v == null) begin
      trace_pub_().error($sformatf("packing a null reference (tag \"%s\")", $typename(T)));
      shuttle_u32::pack_obj(q, 0);
      return;
    end
    shuttle_u32::pack_obj(q, shuttle_ref_table_ #(T)::id_of_(v));
  endfunction

  static function void unpack_into(const ref byte b[], ref int pos, output T v);
    int unsigned id;
    shuttle_u32::unpack_into(b, pos, id);
    v = shuttle_ref_table_ #(T)::of_id_(id);  // null + an error line on an id nobody holds
  endfunction
endclass

// ── Callback interfaces ────────────────────────────────────────────────
// Three interfaces, one entry kind each plus the hook, mirroring shuttle_sink / shuttle_sink_nb /
// shuttle_cleanup_sink. invoke_ref is a task, so a blocking receiver may consume simulation time
// (it runs inside the topic's background delivery task, on the serial chain). invoke_ref_nb is a
// function and must not suspend (it is invoked inline, also by publish_now). cleanup_ref is the ref
// flavour of the hook: it runs in the revoking process, before the delivery task is cancelled, and
// receives the *resolved* handle. Resolving the handle itself never costs time; what a blocking
// receiver does with it afterwards is its own business. The _ref spelling, rather than a bare
// invoke / invoke_nb / cleanup, is what keeps a class that consumes value frames and reference
// frames at once possible — see "SV has no overloading" above.
interface class shuttle_ref_sink #(type T);
  pure virtual task invoke_ref(input T value, input shuttle_meta meta);
endclass

interface class shuttle_ref_sink_nb #(type T);
  pure virtual function void invoke_ref_nb(input T value, input shuttle_meta meta);
endclass

// A blocking reference receiver whose registration also carries a cleanup hook: the ref twin of
// shuttle_cleanup_sink. Extending the task sink keeps it one object — the receiver and the hook are
// the same class — and, as on the value side, implementing it says where the cleanup runs, not
// whether the subscriber can be revoked.
interface class shuttle_ref_cleanup_sink #(type T) extends shuttle_ref_sink #(T);
  pure virtual function void cleanup_ref(input T value, input shuttle_meta meta);
endclass

// Adapter per entry kind: each resolves the id and hands the handle over. Distinct
// method names, so one receiver class may implement both interfaces and hold an entry of each kind.
class shuttle_ref_cb_ #(type T) implements shuttle_sink;
  local shuttle_ref_sink #(T) sink_;
  function new(shuttle_ref_sink #(T) sink);
    sink_ = sink;
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    T obj = shuttle_ref_msg #(T)::unpack(payload);
    if (obj != null) sink_.invoke_ref(obj, meta);  // null = the table already reported it
  endtask
endclass

class shuttle_ref_cb_nb_ #(type T) implements shuttle_sink_nb;
  local shuttle_ref_sink_nb #(T) sink_;
  function new(shuttle_ref_sink_nb #(T) sink);
    sink_ = sink;
  endfunction
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    T obj = shuttle_ref_msg #(T)::unpack(payload);
    if (obj != null) sink_.invoke_ref_nb(obj, meta);
  endfunction
endclass

// Adapter for a registration with a hook: the id is resolved for both calls, so the
// hook sees the same handle the callback did.
class shuttle_ref_cb_cleanup_ #(type T) implements shuttle_cleanup_sink;
  local shuttle_ref_cleanup_sink #(T) sink_;
  function new(shuttle_ref_cleanup_sink #(T) sink);
    sink_ = sink;
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    T obj = shuttle_ref_msg #(T)::unpack(payload);
    if (obj != null) sink_.invoke_ref(obj, meta);
  endtask
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    T obj = shuttle_ref_msg #(T)::unpack(payload);
    if (obj != null) sink_.cleanup_ref(obj, meta);
  endfunction
endclass

// ── Publisher: the same quartet as shuttle_publisher, taking an object handle ──
class shuttle_ref_publisher #(type T);
  local string topic_;
  local string type_tag_;
  local T      seen_[$];  // objects this publisher handed out ids for (for free/clear)

  // type_tag: defaults to $typename(T) (which includes the declaring scope); pass the mirror's
  // spelling when a peer in another language, or a value-typed subscriber, must match it. Never
  // empty (rejected at the DPI boundary) and never "*" — the wildcard belongs to subscriptions.
  function new(string topic, string type_tag = $typename(T));
    topic_ = topic;
    type_tag_ = type_tag;
  endfunction

  local function int unsigned remember_(input T obj);
    int unsigned id = shuttle_ref_table_ #(T)::id_of_(obj);
    if (id == 0) return 0;
    foreach (seen_[i])
      if (seen_[i] == obj) return id;
    seen_.push_back(obj);
    return id;
  endfunction

  local function shuttle_publication wrap_(int pid, string what, bit loud);
    if (pid <= 0) begin
      if (loud)
        trace_pub_().error($sformatf("%s publish failed (topic='%s'): %s", what, topic_,
                                    shuttle_c_last_error_()));
      return null;
    end
    begin
      shuttle_publication h = new(pid);
      return h;
    end
  endfunction

  function shuttle_publication publish_now(T obj, int policy = SHUTTLE_NOW_DEFER);
    byte payload[];
    int unsigned id = remember_(obj);
    if (id == 0) return null;
    shuttle_ref_pack_(id, payload);
    return wrap_(shuttle_c_publish_now_(topic_, type_tag_, payload, policy, 0), "now", 1'b0);
  endfunction

  function shuttle_publication publish_serial(T obj, shuttle_trigger trig = null);
    byte payload[];
    int unsigned id = remember_(obj);
    int kind;
    longint arg;
    string name;
    if (id == 0) return null;
    shuttle_ref_pack_(id, payload);
    shuttle_trig_scalars_(trig, kind, arg, name);
    return wrap_(shuttle_c_publish_serial_(topic_, type_tag_, payload, kind, arg, name, 0), "serial", 1'b1);
  endfunction

  function shuttle_publication publish_ordered(T obj, shuttle_trigger trig = null);
    byte payload[];
    int unsigned id = remember_(obj);
    int kind;
    longint arg;
    string name;
    if (id == 0) return null;
    shuttle_ref_pack_(id, payload);
    shuttle_trig_scalars_(trig, kind, arg, name);
    return wrap_(shuttle_c_publish_ordered_(topic_, type_tag_, payload, kind, arg, name, 0), "ordered",
                1'b1);
  endfunction

  function shuttle_publication publish_unordered(T obj, shuttle_trigger trig = null);
    byte payload[];
    int unsigned id = remember_(obj);
    int kind;
    longint arg;
    string name;
    if (id == 0) return null;
    shuttle_ref_pack_(id, payload);
    shuttle_trig_scalars_(trig, kind, arg, name);
    return wrap_(shuttle_c_publish_unordered_(topic_, type_tag_, payload, kind, arg, name, 0),
                 "unordered", 1'b1);
  endfunction

  function void set_retained(bit r);
    shuttle_c_set_retained_(topic_, r);
  endfunction

  // Drop the id bound to obj: call once no in-flight or retained frame carries it. Frames still
  // in flight after this are a loud error at delivery (never a silent alias). `free` (not
  // `release`) because VCS 2018.09 reserves the latter.
  function void free(T obj);
    void'(shuttle_ref_table_ #(T)::free_obj_(obj));
    foreach (seen_[i])
      if (seen_[i] == obj) begin
        seen_.delete(i);
        break;
      end
  endfunction

  // Drop every id this publisher handed out (teardown).
  function void clear();
    foreach (seen_[i]) void'(shuttle_ref_table_ #(T)::free_obj_(seen_[i]));
    seen_.delete();
  endfunction
endclass

// ── Callback subscription: entry chosen by the factory called ──────────
// ::blocking mirrors shuttle_subscribe (the callback runs on the serial chain, inside a background
// delivery task, and may consume simulation time); ::nonblocking mirrors shuttle_subscribe_nb
// (invoked inline, also by publish_now, and must not suspend). The entry kind fixes the sink kind:
// a task sink can only be registered blocking, a function sink only nonblocking. The tag defaults
// to $typename(T) and takes the subscription spelling otherwise: a mirror's tag, or "*" for every
// type (the C++ subscribe_bytes counterpart).
class shuttle_ref_subscription #(type T);
  local shuttle_subscription sub_;

  static function shuttle_ref_subscription #(T) blocking(string topic, shuttle_ref_sink #(T) sink,
                                                         string type_tag = $typename(T));
    shuttle_ref_subscription #(T) sub = new ();
    shuttle_ref_cb_ #(T) cb;
    if (sink == null) begin
      trace_sub_().error($sformatf("reference subscription without a sink (topic='%s')", topic));
      return sub;
    end
    cb       = new (sink);
    sub.sub_ = shuttle_subscribe(topic, cb, type_tag);
    return sub;
  endfunction

  static function shuttle_ref_subscription #(T) nonblocking(string topic,
                                                            shuttle_ref_sink_nb #(T) sink,
                                                            string type_tag = $typename(T));
    shuttle_ref_subscription #(T) sub = new ();
    shuttle_ref_cb_nb_ #(T) cb;
    if (sink == null) begin
      trace_sub_().error($sformatf("reference subscription without a sink (topic='%s')", topic));
      return sub;
    end
    cb       = new (sink);
    sub.sub_ = shuttle_subscribe_nb(topic, cb, type_tag);
    return sub;
  endfunction

  // ::with_cleanup mirrors shuttle_subscribe_with_cleanup: the same blocking entry, plus the hook
  // the registration carries. Every target is revocable either way; this only says where the
  // cleanup of a revoked frame runs. There is no nonblocking twin — a function entry cannot carry
  // a hook.
  static function shuttle_ref_subscription #(T) with_cleanup(string topic,
                                                             shuttle_ref_cleanup_sink #(T) sink,
                                                             string type_tag = $typename(T));
    shuttle_ref_subscription #(T) sub = new ();
    shuttle_ref_cb_cleanup_ #(T) cb;
    if (sink == null) begin
      trace_sub_().error($sformatf("reference subscription without a sink (topic='%s')", topic));
      return sub;
    end
    cb = new (sink);
    sub.sub_ = shuttle_subscribe_with_cleanup(topic, cb, type_tag);
    return sub;
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function int id();
    return (sub_ == null) ? 0 : sub_.id();
  endfunction

  function void unsubscribe();
    if (sub_ != null) sub_.unsubscribe();
  endfunction
endclass

// ── Mailbox: the shuttle_mailbox shape, queueing resolved handles ──────
// One frame becomes one item: the resolved handle plus the frame's metadata, mirroring
// C++ MailboxItem<T> and shuttle_mailbox_item on the untyped side.
class shuttle_ref_mailbox_item #(type T);
  T            value;
  shuttle_meta meta;

  function new(T value, shuttle_meta meta);
    this.value = value;
    this.meta  = meta;
  endfunction
endclass

// The adapter is the nonblocking entry (pushing never blocks); retained
// frames are replayed into the queue at construction, resolved at that moment.
class shuttle_ref_mailbox_sink_ #(type T) implements shuttle_sink_nb;
  typedef shuttle_ref_mailbox_item #(T) ref_item_t;
  local weave_notify                  wake_;  // wakeup carrier; not latched: the queue is the state
  local shuttle_ref_mailbox_item #(T) q_[$];
  local int                           capacity_;
  local int                           overflow_;
  local bit                           closed_;
  local longint                       received_;
  local longint                       overflowed_;
  local longint                       unresolved_;

  function new(int capacity, int overflow);
    capacity_ = capacity;
    overflow_ = overflow;
    closed_   = 0;
    wake_     = new ();
  endfunction

  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    int unsigned id = shuttle_ref_unpack_(payload);
    ref_item_t   item;
    if (id == 0) begin
      unresolved_++;  // malformed frame: shuttle_ref_unpack_ already spoke
      return;
    end
    if (!shuttle_ref_table_ #(T)::known_(id)) begin
      unresolved_++;
      trace_mailbox_().error(
          $sformatf("reference mailbox got an unknown object id %0d (tag \"%s\")", id, $typename(T)));
      return;
    end
    if (closed_) return;
    if (capacity_ > 0 && q_.size() >= capacity_) begin
      if (overflow_ == SHUTTLE_OVERFLOW_DROP_NEWEST) begin
        overflowed_++;
        return;
      end
      void'(q_.pop_front());
      overflowed_++;
    end
    item = new (shuttle_ref_table_ #(T)::of_id_(id), meta);
    q_.push_back(item);
    received_++;
    wake_.notify();
  endfunction

  function bit try_recv(output shuttle_ref_mailbox_item #(T) item);
    if (q_.size() == 0) begin
      item = null;
      return 0;
    end
    item = q_.pop_front();
    return 1;
  endfunction

  task automatic recv(output bit ok, output shuttle_ref_mailbox_item #(T) item,
                      input longint timeout_fs = 0);
    bit     hit;
    bit     has_deadline;
    longint deadline;
    ok           = 0;
    item         = null;
    has_deadline = (timeout_fs > 0);
    if (has_deadline) deadline = weave_now() + timeout_fs;
    forever begin
      if (q_.size() > 0) begin
        item = q_.pop_front();
        ok   = 1;
        return;
      end
      if (closed_) return;
      // The deadline is checked here, not from the wait's `hit`: a notification latches nothing.
      if (has_deadline) begin
        if (weave_now() >= deadline) return;
        wake_.wait_notify_for(deadline - weave_now(), hit);
      end else begin
        wake_.wait_notify();
      end
    end
  endtask

  function int size();
    return q_.size();
  endfunction

  function longint received();
    return received_;
  endfunction

  function longint overflowed();
    return overflowed_;
  endfunction

  function longint unresolved();
    return unresolved_;
  endfunction

  function bit closed();
    return closed_;
  endfunction

  function void close();
    if (closed_) return;
    closed_ = 1;
    // Closed, not notified: weave_notify::close() never suspends, so this verb stays a
    // nonblocking function and the event goes away with the queue it woke.
    wake_.close();
  endfunction
endclass

class shuttle_ref_mailbox #(type T);
  local shuttle_subscription          sub_;
  local shuttle_ref_mailbox_sink_ #(T) sink_;

  function new(string topic, string type_tag = $typename(T), int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
    sink_ = new (capacity, overflow);
    sub_  = shuttle_subscribe_nb(topic, sink_, type_tag);
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function bit try_recv(output shuttle_ref_mailbox_item #(T) item);
    return sink_.try_recv(item);
  endfunction

  task automatic recv(output bit ok, output shuttle_ref_mailbox_item #(T) item,
                      input longint timeout_fs = 0);
    sink_.recv(ok, item, timeout_fs);
  endtask

  function int size();
    return sink_.size();
  endfunction

  function longint received();
    return sink_.received();
  endfunction

  function longint overflowed();
    return sink_.overflowed();
  endfunction

  function longint unresolved();
    return sink_.unresolved();
  endfunction

  function bit closed();
    return sink_.closed();
  endfunction

  function void close();
    if (sub_ != null) sub_.unsubscribe();
    sink_.close();
  endfunction
endclass

`endif  // SHUTTLE_REF_SVH

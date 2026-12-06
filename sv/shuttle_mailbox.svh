`ifndef SHUTTLE_MAILBOX_SVH
`define SHUTTLE_MAILBOX_SVH

// ── Mailbox: a subscription with a queue (mirror of shuttle::Mailbox<T>) ──
// "Wait for the next frame" instead of "let a callback handle each frame".
// A mailbox **is one subscriber**: it registers through shuttle_subscribe_nb
// (nonblocking entry — pushing into the queue never blocks), so it joins the
// target set, counts in shuttle_publication::subscriber_count() and receives
// retained replays exactly like any other subscription.
//
// Whole implementation is pure SV: the queue is an SV queue and the wakeup goes
// through weave's public SV pulse (weave_pulse: fire / wait_pulse /
// wait_pulse_for), so a mailbox needs no DPI entry point at all.
//
// Ordering: queue order = callback invocation order (serial = join order,
// concurrent = this subscriber's chain order, i.e. publish order, now =
// registration order).
// Capacity: capacity == 0 is unbounded; a bounded mailbox drops the oldest or
// the newest item and counts it in overflowed() (no blocking, no exceptions).
// The type_tag is required, exactly as on the subscription entry points: a tag
// filters by type, "*" accepts every frame under the pattern, and an empty tag
// is rejected at the DPI boundary.
//
// try_recv / recv hand back one shuttle_mailbox_item: the encoded payload bytes plus the
// publication metadata. It is the SV mirror of shuttle::MailboxItem<T> — the payload field
// is `value` on both sides, and only its type differs: C++ holds the decoded T, this
// untyped mailbox holds the raw encoded bytes (the typed mirror is shuttle_ref_mailbox
// #(T), which hands back a shuttle_ref_mailbox_item #(T) holding the resolved handle).
class shuttle_mailbox_item;
  byte         value[];
  shuttle_meta meta;
  function new(input byte d[], input shuttle_meta m);
    value = d;  // dynamic array assignment copies
    meta = m;
  endfunction
endclass

// The queue, the counters and the wakeup carrier. This is also the landing
// implementation of the nonblocking entry: pushing never blocks, so it is a
// legal export function body.
class shuttle_mailbox_sink_ implements shuttle_sink_nb;
  local weave_pulse     wake_;  // wakeup carrier; a fire is not latched, the queue is the state
  local shuttle_mailbox_item q_[$];
  local int             capacity_;
  local int             overflow_;
  local string          pattern_;  // diagnostics only: the pattern this queue subscribes to
  local bit             closed_;
  local longint         received_;
  local longint         overflowed_;

  function new(int capacity, int overflow, string pattern);
    capacity_ = capacity;
    overflow_ = overflow;
    pattern_  = pattern;
    closed_   = 0;
    wake_     = new ();
  endfunction

  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    push_(payload, meta);
  endfunction

  function void push_(input byte payload[], input shuttle_meta meta);
    if (closed_) return;  // closed: no new frames (queued ones stay readable)
    if (capacity_ > 0 && q_.size() >= capacity_) begin
      if (overflow_ == SHUTTLE_OVERFLOW_DROP_NEWEST) begin
        overflowed_++;
        trace_mailbox_().debug($sformatf(
            "mailbox '%s': queue full (capacity %0d), dropping the newest frame (overflowed %0d)",
            pattern_, capacity_, overflowed_));
        return;
      end
      q_.pop_front();  // DROP_OLDEST (and the default)
      overflowed_++;
      trace_mailbox_().debug($sformatf(
          "mailbox '%s': queue full (capacity %0d), dropping the oldest frame (overflowed %0d)",
          pattern_, capacity_, overflowed_));
    end
    begin
      shuttle_mailbox_item it = new(payload, meta);
      q_.push_back(it);
    end
    received_++;
    wake_.fire();  // schedules the waiters present now, never runs them inline
  endfunction

  function bit try_recv(output shuttle_mailbox_item item);
    if (q_.size() == 0) begin
      item = null;
      return 0;
    end
    item = q_.pop_front();
    return 1;
  endfunction

  // Blocking receive: suspends the calling process until a frame arrives, the
  // timeout expires (timeout_fs == 0 means wait forever), or the mailbox is
  // closed and drained. ok == 0 reports the two latter cases. The bound is
  // femtoseconds (weave_ns/weave_us/...), the simulation-wide unit, so a caller
  // in any timescale reads the same number.
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);
    bit     hit;
    bit     has_deadline;
    longint deadline;
    ok           = 0;
    item         = null;
    has_deadline = (timeout_fs > 0);
    if (has_deadline) deadline = weave_sv_now_fs() + timeout_fs;
    forever begin
      if (q_.size() > 0) begin
        item = q_.pop_front();
        ok   = 1;
        return;
      end
      if (closed_) return;  // drained and closed: nothing will ever arrive
      // The deadline is checked here, not from the wait's `hit`: a pulse latches
      // nothing, so the queue above is the only state, and a push and the
      // timeout may land in the same time slot.
      if (has_deadline) begin
        if (weave_sv_now_fs() >= deadline) return;
        wake_.wait_pulse_for(deadline - weave_sv_now_fs(), hit);
      end else begin
        wake_.wait_pulse();  // no timeout leg: wait forever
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

  function bit closed();
    return closed_;
  endfunction

  function void close();
    if (closed_) return;
    trace_mailbox_().debug($sformatf("mailbox '%s': closed (queue %0d)", pattern_, q_.size()));
    closed_ = 1;
    // Closed, not fired: weave_pulse::close() never suspends (it releases the parked
    // waiters and destroys the id right there, or hands it to the last waiter out), so
    // this verb stays a nonblocking function and the event goes away with the state it
    // woke. A push after close still queues — fire() on a closed pulse is a no-op, and
    // the queue is the state.
    wake_.close();
  endfunction
endclass

class shuttle_mailbox;
  local shuttle_subscription         sub_;   // nonblocking registration
  local shuttle_mailbox_sink_ sink_; // owns the queue; must outlive the registration

  function new(string pattern, string type_tag, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
    sink_ = new(capacity, overflow, pattern);
    sub_  = shuttle_subscribe_nb(pattern, sink_, type_tag);
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function bit try_recv(output shuttle_mailbox_item item);
    return sink_.try_recv(item);
  endfunction

  task automatic recv(output bit ok, output shuttle_mailbox_item item,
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

  function bit closed();
    return sink_.closed();
  endfunction

  // Idempotent: unsubscribe and wake every waiter. Queued frames stay readable.
  function void close();
    if (sub_ != null) sub_.unsubscribe();
    sink_.close();
  endfunction
endclass

`endif  // SHUTTLE_MAILBOX_SVH

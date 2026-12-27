`ifndef SHUTTLE_MAILBOX_SVH
`define SHUTTLE_MAILBOX_SVH

// ── Mailbox: a subscription with a queue (mirror of shuttle::Mailbox<T>) ──
// "Wait for the next frame" instead of "let a callback handle each frame".
// A mailbox **is one subscriber**: it registers through shuttle_subscriber #(T)::sub_nb
// (nonblocking entry — pushing into the queue never blocks), so it joins the
// target set, counts in shuttle_publication::subscriber_count() and honours
// wildcard patterns exactly like any other subscription.
//
// Whole implementation is pure SV: the queue is an SV queue and the wakeup goes
// through weave's SV-only notification (weave_notify: notify / wait_notify /
// wait_notify_for), so a mailbox needs no DPI entry point at all.
//
// Ordering: queue order = callback invocation order (serial = join order,
// ordered = this subscriber's chain order, i.e. publish order, now =
// registration order).
// Capacity: capacity == 0 is unbounded; a bounded mailbox drops the oldest or
// the newest item and counts it in overflowed() (no blocking, no exceptions).
//
// Typed and raw twins of the C++ pair: shuttle_mailbox #(T, C) is Mailbox<T>
// — C is the byte codec (defaults to T) and the broker type identity comes from
// shuttle_type_tag #(T)::get(); it registers through shuttle_subscriber #(T) and decodes through
// shuttle_packer #(T, C) inside the nonblocking callback, so try_recv / recv
// hand back a shuttle_mailbox_item #(T) whose value is already the T
// (MailboxItem<T> on the C++ side).
// shuttle_mailbox_bytes is mailbox_bytes: it registers through the raw byte entry
// (shuttle_subscribe_bytes_nb) and keeps the
// encoded payload bytes for wildcard readers or types without an SV counterpart.

typedef byte shuttle_bytes_t[];

class shuttle_mailbox_item #(type T = shuttle_bytes_t);
  T value;
  shuttle_meta meta;
  function new(input T d, input shuttle_meta m);
    value = d;  // dynamic array assignment copies
    meta = m;
  endfunction
endclass

// The queue, the counters and the wakeup carrier. A sink subclass adds only the
// byte-to-value conversion, so the typed and bytes mailboxes share the whole
// queue implementation.
class shuttle_mailbox_queue_ #(type T);
  local weave_notify              wake_;  // wakeup carrier; not latched: the queue is the state
  local shuttle_mailbox_item #(T) q_[$];
  local int                       capacity_;
  local int                       overflow_;
  local string                    pattern_;  // diagnostics only: the pattern this queue subscribes to
  local bit                       closed_;
  local longint                   received_;
  local longint                   overflowed_;

  function new(int capacity, int overflow, string pattern);
    capacity_ = capacity;
    overflow_ = overflow;
    pattern_  = pattern;
    closed_   = 0;
    wake_     = new ();
  endfunction

  function void push_(input T value, input shuttle_meta meta);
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
      shuttle_mailbox_item #(T) it = new(value, meta);
      q_.push_back(it);
    end
    received_++;
    wake_.notify();  // schedules the waiters present now, never runs them inline
  endfunction

  function bit try_recv(output shuttle_mailbox_item #(T) item);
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
  task automatic recv(output bit ok, output shuttle_mailbox_item #(T) item,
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
      if (closed_) return;  // drained and closed: nothing will ever arrive
      // The deadline is checked here, not from the wait's `hit`: a notification
      // latches nothing, so the queue above is the only state, and a push and
      // the timeout may land in the same time slot.
      if (has_deadline) begin
        if (weave_now() >= deadline) return;
        wake_.wait_notify_for(deadline - weave_now(), hit);
      end else begin
        wake_.wait_notify();  // no timeout leg: wait forever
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
    // Closed, not notified: weave_notify::close() never suspends (it releases the parked
    // waiters and destroys the id right there, or hands it to the last waiter out), so
    // this verb stays a nonblocking function and the event goes away with the state it
    // woke. A push after close still queues — notify() on a closed notification is a
    // no-op, and the queue is the state.
    wake_.close();
  endfunction
endclass

// Typed nonblocking entry: decode happens here, on the delivery stack, so the
// queue stores T values and a reader never touches payload bytes.
class shuttle_mailbox_sink_ #(type T, type C = T) extends shuttle_mailbox_queue_ #(T)
    implements shuttle_sink_nb;
  function new(int capacity, int overflow, string pattern);
    super.new(capacity, overflow, pattern);
  endfunction

  virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
    push_(shuttle_packer #(T, C)::unpack(payload), meta);
  endfunction
endclass

// Raw nonblocking entry: the payload bytes are the queue item.
class shuttle_mailbox_sink_bytes_ extends shuttle_mailbox_queue_ #(shuttle_bytes_t)
    implements shuttle_sink_nb;
  function new(int capacity, int overflow, string pattern);
    super.new(capacity, overflow, pattern);
  endfunction

  virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
    push_(payload, meta);
  endfunction
endclass

class shuttle_mailbox #(type T, type C = T);
  local shuttle_subscription         sub_;   // nonblocking registration
  local shuttle_mailbox_sink_ #(T, C) sink_; // owns the queue; must outlive the registration

  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
    sink_ = new(capacity, overflow, pattern);
    sub_  = shuttle_subscriber #(T)::sub_nb(pattern, sink_);
  endfunction

  function bit valid();
    return sub_ != null;
  endfunction

  function bit try_recv(output shuttle_mailbox_item #(T) item);
    return sink_.try_recv(item);
  endfunction

  task automatic recv(output bit ok, output shuttle_mailbox_item #(T) item,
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

class shuttle_mailbox_bytes;
  local shuttle_subscription         sub_;   // nonblocking registration
  local shuttle_mailbox_sink_bytes_ sink_;

  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
    sink_ = new(capacity, overflow, pattern);
    sub_  = shuttle_subscribe_bytes_nb(pattern, sink_);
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

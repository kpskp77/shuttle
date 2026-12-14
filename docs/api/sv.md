# SystemVerilog API

Compile `sv/shuttle_pkg.sv` after `weave_pkg.sv` and `simlog_pkg.sv`, then `import shuttle_pkg::*;`. The constants mirror the C++ enums (`SHUTTLE_NOW_DEFER`, `SHUTTLE_CAP_BLOCKING`, `SHUTTLE_TRIG_DELAY`, …).

## Message declaration

```systemverilog
class UartTx;
  logic [31:0] addr;
  logic [31:0] data;
  `shuttle_reflect_begin(UartTx)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

The reflect macros generate `type_tag`, `pack`, `unpack`, and the codec
surface, byte-for-byte equal to the C++ layout. Codec helper classes:
`shuttle_u8/u16/u32/u64`, `shuttle_i8/i16/i32/i64`, `shuttle_f32/f64`,
`shuttle_bool`, `shuttle_string`; inheritance via `` `shuttle_base(Base) ``.
A hand-written codec follows the same convention (`{>>{...}}` streaming,
strings with a 32-bit length prefix).

## Publishing

```systemverilog
shuttle_publisher #(UartTx) pub = new("uart0.tx");

shuttle_publication h0 = pub.publish_now(tx);                    // SHUTTLE_NOW_DEFER
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);                 // trig = null: immediate
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(10_000));
shuttle_publication h4 = pub.publish_concurrent(tx, shuttle_trigger::after_edge(clk_edge));

pub.set_retained(1);
pub.reply(resp, req_meta);        // responder shorthand: echoes req_meta.corr_id
```

`publish_*` return `null` on failure (reason via `shuttle_c_last_error_()`;
`serial`/`concurrent` also log an error line).

## Subscribing

```systemverilog
class Monitor implements shuttle_sink;                 // blocking entry
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
  endtask
endclass

class FastMon implements shuttle_sink_nb;              // nonblocking entry
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
  endfunction
endclass

Monitor mon = new;
FastMon fast = new;
shuttle_subscription sub  = shuttle_subscribe("uart0.tx", mon, UartTx::type_tag);
shuttle_subscription subn = shuttle_subscribe_nb("uart0.*", fast, UartTx::type_tag);
sub.unsubscribe();                // idempotent
```

## Waiting, triggers

```systemverilog
h2.wait_done();                   // blocks this process; timeout_fs = 0: forever
h2.wait_done(1_000_000);          // femtoseconds
h2.done(); h2.subscriber_count(); h2.finished();
h2.skipped(); h2.deferred(); h2.retired();
h2.first_error();                 // "" = no failure (SV has no exceptions)

shuttle_trigger::after_delay(fs);        // simulation delay
shuttle_trigger::after_pub(h);           // another publication completes
weave_edge clk_edge = new("clk");        // weave edge, by name (VCS 2018.09: no inline new())
shuttle_trigger::after_edge(clk_edge);
w.after(3);                              // an interface edge, three times (see below)

shuttle_wait_topic("uart0.*");           // active frames at this call
shuttle_wait_all();                      // every active frame
shuttle_wait_all(1_000_000);             // timeout in femtoseconds; 0 = forever

shuttle_quiesce_topic("uart0.*");        // wait until none matches
shuttle_quiesce_all();                   // wait until nothing is active
shuttle_quiesce_all(1_000_000);          // timeout in femtoseconds; 0 = forever
```

The batch waits take the same active-set snapshot as `shuttle_revoke_topic` /
`shuttle_revoke_all`; frames published afterwards are not included. They return
status through the trace, not a failure list; a timed call that expires logs the
timeout. Inside a delivery callback `shuttle_wait_all()` is fatal for the same
reason as C++ — it includes the frame being delivered — while
`shuttle_wait_topic()` is fatal only when the pattern names that frame. The
quiesce tasks have the same rule and additionally pick up frames published while
they wait; a timed quiesce that expires logs the timeout.

An interface signal's edge is written where the signal lives, and a class or a package has no
`always`. So a macro writes two classes around one edge expression — an interface wrapper that holds
the vif, and the trigger it hands out:

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)              // both edges
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)          // package or file scope
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)

uart_pos_watch w = new(vif);             // vif: the `virtual uart_if` the wrapper holds
pub.publish_serial(tx, w.after());       // one posedge
pub.publish_serial(tx, w.after(3));      // three of them
uart_pos_watch w2 = new(vif2);           // a second interface instance: its own wrapper
```

Polarity is the macro name, not a runtime parameter. The count is an argument of `after(n)`, so one
wrapper serves every count, and each call returns its own trigger — own sticky flag, own `fire()`, so
"release this frame early" never releases another frame's condition. Hoist the result when the same
condition is published repeatedly (`shuttle_trigger t = w.after(3);`); every call allocates a trigger
and a registry id.

The two classes are a handful of lines each without the macro: the wrapper holds `virtual uart_if vif`
and its `after(n)` builds the trigger; the generated `_<CLASS>_trigger_` extends `shuttle_trigger`, holds
the same vif plus the count, registers itself, and overrides `wait_ready()` with
`repeat (count_) @(posedge vif_.clk)`. Nothing in it names an interface-specific type beyond that one
expression, so the edge expression is the only part a package cannot provide. A condition that
also gates (`@(posedge vif_.clk iff vif_.ready)`) or combines several signals is a `shuttle_trigger`
subclass with `wait_ready()`, next section.

Nothing runs between frames either: the edge is waited for on demand, inside the delivery process of
the frame that needs it — no checker process, no per-edge DPI crossing, nothing armed while nobody
waits.

One difference from a plain `weave_edge`: a native `@` is a wait weave cannot see, so a revoked frame
is settled at once and never delivered, but that unit's process stays parked until the edge or a
`fire()` arrives. When the same signal is also published as a `weave_edge`, `after_edge(e)` keeps
`Edge::wait()` and with it a wait that a revocation cancels where it stands.

## Trigger conditions written in SV

A condition the framework does not model — a handshake, a state machine, several signals at once —
is a `shuttle_trigger` subclass: override `wait_ready()`, write the wait the design needs, publish
with the object. A constructed trigger *is* an SV-side condition — there is no factory to bind it.

```systemverilog
class UartReadyTrigger extends shuttle_trigger;
  virtual uart_if vif;
  function new(virtual uart_if v);
    vif = v;
  endfunction
  virtual task wait_ready();               // runs on demand, in the frame's delivery process
    @(posedge vif.clk iff vif.ready);
  endtask
endclass

UartReadyTrigger     t = new(vif);                   // kind = SHUTTLE_TRIG_SV from construction
shuttle_publication  h = pub.publish_serial(tx, t);  // snapshot now, deliver after the condition
if (abort) t.fire();                                // manual early release: deliver now
t.fired();                                           // released early, the frame delivered
```

Nothing runs while no frame waits, so a condition on the design costs one DPI crossing per frame
and nothing in between — no process is armed. The id is allocated at the first publish, so a
subclass never registers anything itself.
Sharing is the object's: every frame published with the same trigger enters its own `wait_ready()`,
and one `fire()` releases them all (sticky, so a frame created afterwards does not wait either).
A bare `shuttle_trigger` has no condition but the release:

```systemverilog
shuttle_trigger gate = new();   // no condition but the release
shuttle_publication h1 = pub.publish_serial(a, gate);
shuttle_publication h2 = pub.publish_serial(b, gate);   // both deferred, one condition
gate.fire();                                            // both delivered
```

`fire()` means *the condition holds*, so released frames are delivered normally and later frames
skip the wait; `h.revoke()` is the other verb — it settles a target without delivering and leaves
the trigger untouched for the frames that share it. A wait overridden with a raw `@` is invisible
to weave: a revoked frame is still settled at once and still never delivered, but that callback's
process stays parked until the condition holds or `fire()` lands (the same boundary a bare
`#delay` inside a callback already has). `drop()` drops the object's registry entry when a long
run is done with it; a frame published afterwards fails instead of waiting.

## Revoking a frame

Revocation reaches an SV callback through the waits the framework owns: a `wait_done()` on a
publication that is still in flight returns `SHUTTLE_WAIT_CANCELLED` immediately, and every later
`wait_done()` in the same callback throws the cancellation further. A callback parked in
a plain `#delay` or an `@` on an SV event cannot be interrupted — the revocation waits for it to
return, and the target is still counted `revoked` (the `shuttle_serve` adapters drop an answer
computed after the revocation, so a revoked request is never answered; the settlement rules are in
[concepts](../concepts.md#revoking-a-frame-in-flight)).

```systemverilog
class Mon implements shuttle_cleanup_sink;             // blocking entry + cleanup hook
  shuttle_publication gate;                           // a frame this callback waits on
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
    gate.wait_done();                                 // cancelled when the frame is revoked
    // ...
  endtask
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    // runs in the revoking process, before the cancel: must not consume time, must be idempotent
  endfunction
endclass

shuttle_subscription sub = shuttle_subscribe_with_cleanup("uart0.tx", mon, UartTx::type_tag);
h2.revoke();  h2.revoked();  h2.revoke_requested();
shuttle_revoke_topic("uart0.*");  shuttle_revoke_all();
```

A callback that never waits on anything keeps running to completion — the frame did arrive, and a
service that answered from inside a `#delay` is still counted `revoked` with its answer withheld.

## Mailbox

```systemverilog
shuttle_mailbox mb = new("dev.resp", Resp::type_tag, 16,
                         SHUTTLE_OVERFLOW_DROP_OLDEST);
bit ok; shuttle_mailbox_item item;
mb.recv(ok, item);                 // blocks; timeout_fs is the third argument (0 = forever)
mb.recv(ok, item, weave_us(1));    // 1 µs bound, built with weave_us
if (mb.try_recv(item)) use(item.value, item.meta);   // nonblocking
mb.size(); mb.received(); mb.overflowed(); mb.closed(); mb.close();
```

`shuttle_mailbox_item` is the SV mirror of `MailboxItem<T>`: `value` is the encoded
payload (`byte[]`) and `meta` is the publication metadata. The plain mailbox is
untyped, so the payload stays bytes; `shuttle_ref_mailbox #(T)` hands back a
`shuttle_ref_mailbox_item #(T)` instead, whose `value` is the resolved handle.

The second argument is required here too: `"*"` accepts every type,
`Resp::type_tag` accepts only `Resp` frames, and an empty tag is refused.

## Request / response

```systemverilog
class Doubler implements shuttle_responder_nb #(Req, Resp);
  virtual function Resp respond_nb(input Req req, input shuttle_meta meta);
    return ...;
  endfunction
endclass

Doubler doubler = new;
shuttle_serve #(Req, Resp) svc = shuttle_serve #(Req, Resp)::nonblocking(
    "dev.req", "dev.resp", doubler);     // ::nonblocking drives respond_nb on the caller's stack

// The blocking shape answers from a task, so it may consume simulation time first; the reply is
// still the handler's value, it just arrives on the background chain.
class SlowDoubler implements shuttle_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    #(10ns);
    resp = ...;
  endtask
endclass

shuttle_serve #(Req, Resp) slow = shuttle_serve #(Req, Resp)::blocking(
    "dev.slow.req", "dev.slow.resp", new SlowDoubler);

// ::with_cleanup adds the hook a revocation runs before releasing the responder;
// the handler implements shuttle_cleanup_responder (respond plus cleanup), and the
// hook gets the decoded request respond was handed.
class GuardedDoubler implements shuttle_cleanup_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    resp = ...;
  endtask
  virtual function void cleanup(input Req req, input shuttle_meta meta);
    // release what respond acquired; runs in the revoking process, before the cancel
  endfunction
endclass

shuttle_serve #(Req, Resp) guarded = shuttle_serve #(Req, Resp)::with_cleanup(
    "dev.guard.req", "dev.guard.resp", new GuardedDoubler);

shuttle_requester #(Req, Resp) client = new("dev.req", "dev.resp");
shuttle_call #(Resp) call = client.send_serial(req);   // send_now / send_concurrent
Resp out[$];
call.wait_all(out, weave_us(1));         // also wait_for(n, out, timeout_fs), recv(...)
call.cancel();                           // stop accepting replies
call.revoke();                           // revoke the request frame as well
call.corr_id(); call.publication(); call.cancelled();
client.inflight(); client.stale_responses(); client.last_error();
```

## Object references

The codec subset is a *cross-language* constraint: SV and C++ have different
type systems, so a message that crosses the boundary can only carry what both
sides encode — a restriction you accept once and design around. Inside one
language there is no such excuse, yet an SV class holding a queue, a nested
handle or an interface still cannot be a value payload. **Reference messaging**
closes that gap: the object stays on the SV side and the frame carries a
4-byte internal id (tagged `$typename(T)` by default), so the topic behaves
like any other — name ∩ type targeting, retained replay, triggers, ordering.
A cross-language peer can still relay the frame as opaque data; only the
owning side resolves the id.

The standalone facades are `shuttle_ref_publisher #(T)`,
`shuttle_ref_subscription #(T)` (`::blocking` / `::with_cleanup` /
`::nonblocking` factories over `shuttle_ref_sink` / `shuttle_ref_cleanup_sink` /
`shuttle_ref_sink_nb`), and `shuttle_ref_mailbox #(T)` (`recv` / `try_recv` hand back a
`shuttle_ref_mailbox_item #(T)`); each takes an optional `type_tag` that
defaults to `$typename(T)`. A value message embeds a reference next to its data through
`typedef shuttle_ref_codec #(T) alias;` plus `` `shuttle_field(f, alias) ``.
Lifetime verbs are `free(obj)` and `clear()` only; ids are monotonic and never
reused.


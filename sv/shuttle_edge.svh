// ============================================================================
// shuttle_edge.svh — an interface signal's edge, watched from a class
//
// This is the trigger side of `@(posedge vif.clk)`. An `always` is not legal in
// a class, and a package cannot name a signal it does not know, so the edge
// expression is the user's code and everything around it is the framework's:
//
//   class clk_watch extends shuttle_edge_watch;
//     virtual uart_if vif;
//     function new(virtual uart_if v, string name = "uart.clk");
//       super.new(name); vif = v; start();
//     endfunction
//     virtual task watch();
//       forever begin @(posedge vif.clk); fire(); end
//     endtask
//   endclass
//
//   clk_watch w = new(vif);                     // running from the constructor on
//   pub.publish_serial(tx, shuttle_trigger::after_watch(w));
//
// The same class in one line, at package or compilation-unit scope (a class
// declaration is legal there — inside another class body it is not, and no
// module is needed). Polarity is the macro name, never a runtime parameter:
//
//   `shuttle_edge_watch_class(uart_clk_watch, uart_if, clk, "uart.clk")        // both edges
//   `shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk, "uart.clk_pos")
//   `shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk, "uart.clk_neg")
//
//   uart_pos_watch w  = new(vif);                        // every posedge, already running
//   uart_pos_watch w2 = new(vif2, "uart1.clk_pos");      // second instance: its own edge name
//
// The watcher fires on *every* edge and carries no count: how many fires a frame
// waits for belongs to the frame, so it is `after_watch(w, n)` — the same
// watcher serves a frame that waits one edge and a frame that waits three. The
// counting lives in the waiter (`after_watch`'s trigger counts on the SV side,
// in `wait_edges(n)`), which runs inside the frame's own delivery process: one
// `after_watch` frame does not arm a weave wait at all, so it costs nothing
// until it runs and nothing crosses the boundary. Weave cannot see that native
// wait, which is the revocation boundary of every SV-side trigger: revoking the
// frame settles it at once and it is never delivered, but the process stays
// parked on the edge until the edge (or a `fire()`) arrives.
//
// Start: the generated constructor assigns `vif` and calls `start()` last, so
// `new` returns a running watcher and no separate start step exists. A
// hand-written subclass does the same at the end of its own constructor. Never
// from the base constructor: SV resolves a virtual call made there against the
// base class, so `start()` would park on this file's pure virtual `watch()` and
// the subclass's `vif` would still be null. `start()` stays public and
// idempotent (a second call is a no-op) for subclasses that start late.
//
// Lifetime: `start()` forks the watcher with `join_none` and the loop touches
// only class properties, so the watcher outlives the process that started it —
// including a constructor called from an `initial` that ends at time 0
// (verified on VCS 2018.09). A `disable fork` in that process still kills it,
// so construct the watcher from a long-lived context — the constructor of the
// agent that owns it, not a short-lived helper task. There is no stop, exactly
// like the `always` block this replaces.
//
// The base class names nothing interface-specific: `vif.<signal>` has to be
// written statically, because SV has no structural polymorphism over interface
// members. That is why the edge expression cannot be an argument to a package
// function, and why this file ends at "give me the edge, I do the rest".
//
// One edge name per signal instance. The macros default the name to NAME and the constructor
// takes a second argument, because the same interface type used twice (two UARTs) must not share
// an edge: a fire from one instance would otherwise deliver a frame waiting on the other.
//
// Naming: `handle()` is not called `edge()` — VCS 2018.09 rejects `edge` as a
// reserved word (see "VCS 2018.09 constraints" in docs/backends.md).
// ============================================================================
`ifndef SHUTTLE_EDGE_SVH
`define SHUTTLE_EDGE_SVH

virtual class shuttle_edge_watch;
  protected weave_edge e_;
  protected bit        started_ = 0;
  protected event      fired_ev_;  // one `->` per fire(): the on-demand wait, see wait_edges()

  // name: diagnostic identity and the weave edge name, i.e. what `after_edge(handle())` uses. An
  // `after_watch(w, n)` frame never touches the name — it waits on this class's own event — so the
  // same watcher is usable without the name being unique; keep it unique anyway, because the
  // `weave_edge` table is shared and `after_edge` resolves through it.
  function new(string name = "edge_watch");
    e_ = new(name);
  endfunction

  // The only thing a watcher implements: the edge expression plus fire(). No count here — see
  // shuttle_trigger::after_watch(w, n), which is where a frame says how many it waits for.
  pure virtual task watch();

  // Called by the subclass constructor (the macro writes that call); public and idempotent so a
  // hand-written subclass can start late instead. A virtual call from *this* constructor is not an
  // option: SV dispatches it against this class, and the subclass's `vif` is not assigned yet.
  function void start();
    if (started_) return;
    started_ = 1;
    fork
      watch();
    join_none
  endfunction

  // The weave_edge of this watcher, for `after_edge(handle())` — the C++ path, which waits through
  // `Edge::wait()` and is therefore cancelled mid-count on revocation. `after_watch` does not use it.
  function weave_edge handle();
    return e_;
  endfunction

  // Whether start() has taken effect (the constructor of a generated class makes this true).
  function bit started();
    return started_;
  endfunction

  function void fire();
    e_.fire();    // the cross-language edge: `after_edge` and the C++ waiters
    ->fired_ev_;  // this watcher's SV side: `after_watch` waits here, on demand
  endfunction

  // n fires, waited on demand — `after_watch`'s condition. A native @ on purpose: it runs inside
  // the frame's own delivery process and has to be abandonable by `shuttle_trigger::fire()`, which
  // a DPI-blocking wait (`weave_edge::wait_edge`) cannot be, and it must not park a C++ import.
  task wait_edges(int n = 1);
    repeat (n) @(fired_ev_);
  endtask
endclass

// CLASS: the generated watcher class; IF: the interface type; SIG: its signal;
// NAME: the edge name of the first instance (the constructor takes another). Expand at
// package or compilation-unit scope, never inside a class body.

// Both edges of SIG (any change of a 1-bit signal).
`define shuttle_edge_watch_class(CLASS, IF, SIG, NAME) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v, string name = NAME); \
      super.new(name); \
      vif = v; \
      start(); \
    endfunction \
    virtual task watch(); \
      forever begin \
        @(vif.SIG); \
        fire(); \
      end \
    endtask \
  endclass

// The rising edge of SIG.
`define shuttle_posedge_watch_class(CLASS, IF, SIG, NAME) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v, string name = NAME); \
      super.new(name); \
      vif = v; \
      start(); \
    endfunction \
    virtual task watch(); \
      forever begin \
        @(posedge vif.SIG); \
        fire(); \
      end \
    endtask \
  endclass

// The falling edge of SIG.
`define shuttle_negedge_watch_class(CLASS, IF, SIG, NAME) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v, string name = NAME); \
      super.new(name); \
      vif = v; \
      start(); \
    endfunction \
    virtual task watch(); \
      forever begin \
        @(negedge vif.SIG); \
        fire(); \
      end \
    endtask \
  endclass

`endif  // SHUTTLE_EDGE_SVH

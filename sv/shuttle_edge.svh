// ============================================================================
// shuttle_edge.svh — an interface signal's edge, as a trigger
//
// `@(posedge vif.clk)` is procedural code and `always` exists only in module/interface scope, so a
// package or an agent cannot hold one. The edge expression is therefore the user's code, and
// everything around it is the framework's: the class below is a `shuttle_trigger`, so a frame
// publishing with it waits for the edge *on demand*, inside its own delivery process — no checker
// process runs between frames, no edge crosses the DPI boundary, and nothing is armed while no
// frame waits.
//
//   class uart_clk_trigger extends shuttle_edge_watch;
//     virtual uart_if vif;
//     function new(virtual uart_if v);
//       super.new();                 // registers this object as an SV-side condition
//       vif = v;
//     endfunction
//     virtual task wait_ready();     // the only thing a watcher implements
//       @(posedge vif.clk);          // repeat (3) @(posedge vif.clk) for a counted wait
//     endtask
//   endclass
//
//   uart_clk_trigger t = new(vif);
//   pub.publish_serial(tx, t);       // snapshot now, deliver on the next posedge
//   t.fire();                        // manual early release: deliver now, sticky afterwards
//
// The same class in one line, at package or compilation-unit scope (a class declaration is legal
// there — inside another class body it is not, and no module is needed). Polarity is the macro
// name, never a runtime parameter:
//
//   `shuttle_edge_watch_class(uart_clk_trigger, uart_if, clk)        // both edges
//   `shuttle_posedge_watch_class(uart_pos_trigger, uart_if, clk)
//   `shuttle_negedge_watch_class(uart_neg_trigger, uart_if, clk)
//
//   uart_pos_trigger t = new(vif);                  // one object, one condition
//   uart_pos_trigger t2 = new(vif2);                // another interface instance: its own object
//
// Counts and gates belong to the override, because the wait is the frame's own: `repeat (n) @(...)`
// for n edges, `@(posedge vif.clk iff vif.ready)` for a gated one, `fork ... join_any` for a
// handshake. Two counts are two trigger objects, which cost nothing while nobody waits.
//
// Revocation boundary: a native `@` is a wait weave cannot see (`Task::cancel` cannot unwind it).
// A revoked frame is settled at once and never delivered — `dispatch` re-checks the target's
// terminal state when the wait returns — but that unit's SV process stays parked until the edge (or
// a `fire()`) arrives. This is the same boundary an SV callback has with a bare `#delay`; a C++
// waiter does not have it, because `after_edge(weave_edge)` keeps `Edge::wait()`.
//
// The base class names nothing interface-specific: `vif.<signal>` has to be written statically,
// because SV has no structural polymorphism over interface members. That is why the edge
// expression cannot be an argument to a package function, and why this file ends at "give me the
// wait, I do the rest".
// ============================================================================
`ifndef SHUTTLE_EDGE_SVH
`define SHUTTLE_EDGE_SVH

virtual class shuttle_edge_watch extends shuttle_trigger;
  // Register this object as an SV-side condition: a watcher is published with directly, so it must
  // not reach publish() with `kind == NONE` (that is immediate, i.e. no wait at all).
  function new();
    super.new();
    make_sv_condition();
  endfunction

  // The edge expression, waited on demand in the frame's delivery process. `repeat (n) @(...)` for
  // a counted wait; `fire()` abandons it (the release latch races this task in wait_release()).
  pure virtual task wait_ready();
endclass

// CLASS: the generated trigger class; IF: the interface type; SIG: its signal. Expand at package
// or compilation-unit scope, never inside a class body.

// Both edges of SIG (any change of a 1-bit signal).
`define shuttle_edge_watch_class(CLASS, IF, SIG) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v); \
      super.new(); \
      vif = v; \
    endfunction \
    virtual task wait_ready(); \
      @(vif.SIG); \
    endtask \
  endclass

// The rising edge of SIG.
`define shuttle_posedge_watch_class(CLASS, IF, SIG) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v); \
      super.new(); \
      vif = v; \
    endfunction \
    virtual task wait_ready(); \
      @(posedge vif.SIG); \
    endtask \
  endclass

// The falling edge of SIG.
`define shuttle_negedge_watch_class(CLASS, IF, SIG) \
  class CLASS extends shuttle_edge_watch; \
    virtual IF vif; \
    function new(virtual IF v); \
      super.new(); \
      vif = v; \
    endfunction \
    virtual task wait_ready(); \
      @(negedge vif.SIG); \
    endtask \
  endclass

`endif  // SHUTTLE_EDGE_SVH

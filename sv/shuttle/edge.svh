// ============================================================================
// sv/shuttle/edge.svh — an interface signal's edge, as a trigger factory
//
// `@(posedge vif.clk)` is procedural code and `always` exists only in module/interface scope, so a
// package or an agent cannot hold one. What a class *can* hold is the interface handle plus that one
// expression, which is why the macro writes two classes:
//
//   - the wrapper (`uart_pos_watch`): one per interface instance, built once, holding the vif. It is
//     not a trigger — it is what a package-side agent carries, and its `after(n)` returns triggers.
//   - the trigger it hands out (`uart_pos_watch_trigger`, one per `after(n)` call): a
//     `shuttle_trigger`, so it is published directly, released by `fire()`, and sticky after it
//     releases.
//
//   uart_pos_watch w = new(vif);            // once, where the agent is built
//   pub.publish_serial(tx, w.after());      // one posedge
//   pub.publish_serial(tx, w.after(3));     // three of them
//
// The count is an argument of `after(n)`, not a class or a constructor: one wrapper serves every
// count, and each trigger is its own condition — own `fire()`, own sticky flag. Hoist the result
// (`shuttle_trigger t = w.after(3);`) when the same condition is published repeatedly; every call
// allocates a trigger and a registry id.
//
// Both classes are written at package or compilation-unit scope, side by side: a nested class is a
// type only after its declaration is read, and not every tool of this vintage accepts one at all.
//
// Nothing runs between frames: the edge is waited for once per edge, inside the delivery process of
// the frame that needs it — no checker process, no per-edge DPI, nothing armed while nobody waits.
//
//   `shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)        // both edges
//   `shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)
//   `shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)
//
// Polarity is the macro name, never a runtime parameter. Gating (`@(posedge vif.clk iff vif.ready)`)
// and multi-signal conditions are a `shuttle_trigger` subclass with `wait_ready()` (see docs/concepts.md).
//
// Revocation boundary: a native `@` is out-of-weave blocking (`Task::cancel` cannot unwind it).
// A revoked frame is settled at once and never delivered — `dispatch` re-checks the target's
// terminal state when the wait returns — but that unit's SV process stays parked until the edge (or
// a `fire()`) arrives. This is the same boundary an SV callback has with a bare `#delay`; a C++
// waiter does not have it, because `after_edge(weave_edge)` keeps `Edge::wait()`.
//
// `vif.<signal>` has to be written statically, because SV has no structural polymorphism over
// interface members. That is why the edge expression cannot be an argument to a package function,
// and why the macro exists at all.
// ============================================================================
`ifndef SHUTTLE_EDGE_SVH
`define SHUTTLE_EDGE_SVH

// CLASS: the wrapper the user names; IF: the interface type; SIG: its signal. `new(vif)` builds the
// wrapper, `w.after(n)` a trigger of class `_<CLASS>_trigger_`. Both are written at package or file
// scope, and the trigger class comes first in the expansion: a class is a type only once its
// declaration has been read, so the wrapper's `after()` cannot name a class declared below it.

// Both edges of SIG (any change of a 1-bit signal).
`define shuttle_edge_watch_class(CLASS, IF, SIG) \
  class _``CLASS``_trigger_ extends shuttle_trigger; \
    virtual IF vif_; \
    int count_ = 1; \
    function new(virtual IF v, int n = 1); \
      super.new(); \
      vif_ = v; \
      count_ = (n < 1) ? 1 : n; \
    endfunction \
    virtual task wait_ready(); \
      repeat (count_) @(vif_.SIG); \
    endtask \
  endclass \
  class CLASS; \
    virtual IF vif_; \
    function new(virtual IF v); \
      vif_ = v; \
    endfunction \
    function shuttle_trigger after(int n = 1); \
      _``CLASS``_trigger_ t = new(vif_, n); \
      return t; \
    endfunction \
  endclass

// The rising edge of SIG.
`define shuttle_posedge_watch_class(CLASS, IF, SIG) \
  class _``CLASS``_trigger_ extends shuttle_trigger; \
    virtual IF vif_; \
    int count_ = 1; \
    function new(virtual IF v, int n = 1); \
      super.new(); \
      vif_ = v; \
      count_ = (n < 1) ? 1 : n; \
    endfunction \
    virtual task wait_ready(); \
      repeat (count_) @(posedge vif_.SIG); \
    endtask \
  endclass \
  class CLASS; \
    virtual IF vif_; \
    function new(virtual IF v); \
      vif_ = v; \
    endfunction \
    function shuttle_trigger after(int n = 1); \
      _``CLASS``_trigger_ t = new(vif_, n); \
      return t; \
    endfunction \
  endclass

// The falling edge of SIG.
`define shuttle_negedge_watch_class(CLASS, IF, SIG) \
  class _``CLASS``_trigger_ extends shuttle_trigger; \
    virtual IF vif_; \
    int count_ = 1; \
    function new(virtual IF v, int n = 1); \
      super.new(); \
      vif_ = v; \
      count_ = (n < 1) ? 1 : n; \
    endfunction \
    virtual task wait_ready(); \
      repeat (count_) @(negedge vif_.SIG); \
    endtask \
  endclass \
  class CLASS; \
    virtual IF vif_; \
    function new(virtual IF v); \
      vif_ = v; \
    endfunction \
    function shuttle_trigger after(int n = 1); \
      _``CLASS``_trigger_ t = new(vif_, n); \
      return t; \
    endfunction \
  endclass

`endif  // SHUTTLE_EDGE_SVH

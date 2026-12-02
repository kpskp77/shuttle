`ifndef SHUTTLE_TRIGGER_SVH
`define SHUTTLE_TRIGGER_SVH

// ── Deferred trigger (corresponds to shuttle::Trigger, include/shuttle/trigger.hpp) ──
// Snapshot semantics match C++: the subscriber set and the message copy are locked in at the moment
// of the publish call; the trigger only decides when the background callback process starts.
//
// Included after shuttle_edge.svh and shuttle_publication.svh, because after_watch takes a
// shuttle_edge_watch and after_pub takes a shuttle_publication. Unlike the C++ header — whose
// after(const weave::Task&) makes it independent of publication.hpp — the SV form addresses a
// frame by publication id, because the frame itself lives in C++ and a `shuttle_publication` is
// only its handle. Consumers (shuttle_publisher.svh, shuttle_requester.svh, shuttle_ref.svh)
// come later in the package order.
class shuttle_trigger;
  int     kind = SHUTTLE_TRIG_NONE;
  longint arg  = 0;
  // NB: not named `edge` — VCS 2018.09 rejects it as a reserved word (as with `small`).
  string  edge_name = "";
  static function shuttle_trigger none();
    shuttle_trigger t = new();
    return t;
  endfunction
  // Simulation delay (femtoseconds)
  static function shuttle_trigger after_delay(longint fs);
    shuttle_trigger t = new();
    t.kind = SHUTTLE_TRIG_DELAY;
    t.arg  = fs;
    return t;
  endfunction
  // Another publication completes (success or failure both count as done)
  static function shuttle_trigger after_pub(shuttle_publication h);
    shuttle_trigger t = new();
    t.kind = SHUTTLE_TRIG_PUB;
    t.arg  = h.id();
    return t;
  endfunction
  // A weave edge (clock/reset/any handshake) fires. Only the *name* crosses the boundary: C++
  // resolves it in weave's edge table, so the edge stays one object for both languages.
  // Edge semantics, not a latch: a fire() that happens before the frame's delivery process has
  // registered its wait is lost, and the frame stays pending until the next fire().
  // One fire: `arg` stays 0 and C++ clamps it to 1. Use after_watch(w, n) to count.
  static function shuttle_trigger after_edge(weave_edge e);
    shuttle_trigger t = new();
    if (e == null || e.id < 0)
      trace_trigger().error("after_edge needs a weave_edge (declare one with new(\"name\") first)");
    t.kind = SHUTTLE_TRIG_EDGE;
    t.edge_name = (e == null) ? "" : e.name;
    return t;
  endfunction
  // The class form (sv/shuttle_edge.svh): a watcher carries its own weave_edge. Not an `after_edge`
  // overload — VCS 2018.09 rejects overloaded methods inside a class.
  //
  // n = how many fires this frame waits for (`repeat` on the waiting side: C++ loops
  // Edge::wait() n times, so the count is per frame and one watcher serves them all). n < 1 is
  // clamped to 1: a frame that waits for zero edges would never consume a wakeup and never start.
  static function shuttle_trigger after_watch(shuttle_edge_watch w, int n = 1);
    shuttle_trigger t = new();
    if (w == null) begin
      trace_trigger().error("after_watch needs a shuttle_edge_watch (pass the watcher, not null)");
      return t;
    end
    t.kind = SHUTTLE_TRIG_EDGE;
    t.arg  = (n < 1) ? 1 : n;
    t.edge_name = w.handle().name;
    return t;
  endfunction
endclass

`endif  // SHUTTLE_TRIGGER_SVH

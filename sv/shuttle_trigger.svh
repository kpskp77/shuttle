`ifndef SHUTTLE_TRIGGER_SVH
`define SHUTTLE_TRIGGER_SVH

// ── Deferred trigger (corresponds to shuttle::Trigger, include/shuttle/trigger.hpp) ──
// Snapshot semantics match C++: the subscriber set and the message copy are locked in at the moment
// of the publish call; the trigger only decides when the background callback process starts.
//
// Two families share this class:
//   - the built-in kinds (delay / pub / edge): the condition is evaluated on the C++ side and this
//     object is only the recipe that describes it (kind + arg + edge name);
//   - an SV-side condition (SHUTTLE_TRIG_SV: `after_custom` and `after_watch`): the object owns the
//     wait. It is entered on demand, inside the frame's own delivery process, when the frame is due
//     — a condition on the design (a clock edge, a handshake) costs nothing while no frame waits for
//     it and costs one DPI crossing per frame. wait_ready() is the override point, fire() the
//     manual release.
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

  // ── SV-side conditions (SHUTTLE_TRIG_SV) ────────────────────────────────────────────────
  // The id is the whole binding: only it travels across the DPI boundary (in `arg`), the object
  // and all of its state stay here. Ids are monotonic and never reused, so a released id can never
  // address a newer trigger — its wait reports "gone" instead of waiting on the wrong condition.
  protected int   sv_id_ = -1;
  protected bit   fired_ = 0;
  protected event fired_ev_;  // the release edge; `fired_` is the sticky half (see wait_ready)
  // after_watch's condition: the watcher plus this frame's fire count, waited on demand in
  // wait_ready(). Null for every other kind.
  protected shuttle_edge_watch watch_;
  protected int                watch_count_ = 1;
  static shuttle_trigger sv_by_id_[int];
  static int             sv_next_id_ = 0;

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
  // One fire: `arg` stays 0 and C++ clamps it to 1. To count, wrap a watcher class instead:
  // after_watch(w, n) counts on the SV side, without an edge name.
  static function shuttle_trigger after_edge(weave_edge e);
    shuttle_trigger t = new();
    if (e == null || e.id < 0)
      trace_trigger().error("after_edge needs a weave_edge (declare one with new(\"name\") first)");
    t.kind = SHUTTLE_TRIG_EDGE;
    t.edge_name = (e == null) ? "" : e.name;
    return t;
  endfunction
  // The class form (sv/shuttle_edge.svh): a watcher carries the edge expression. Not an `after_edge`
  // overload — VCS 2018.09 rejects overloaded methods inside a class.
  //
  // An SV-side condition, not the C++ edge path: the frame waits on the watcher's own event, on
  // demand, in its delivery process (wait_ready). Nothing is armed while no frame waits, nothing
  // crosses the boundary, and fire() can abandon the wait. The price is the boundary of every
  // SV-side condition: a revocation settles the frame at once and it is never delivered, but the
  // parked wait ends only when the edge (or fire()) arrives.
  //
  // n = how many fires this frame waits for — counted here, per frame, so one watcher serves a
  // one-edge frame and a three-edge frame. n < 1 is clamped to 1: a frame that waits for zero edges
  // would never consume a wakeup and never start.
  static function shuttle_trigger after_watch(shuttle_edge_watch w, int n = 1);
    shuttle_trigger t = new();
    if (w == null) begin
      trace_trigger().error("after_watch needs a shuttle_edge_watch (pass the watcher, not null)");
      return t;
    end
    t.watch_       = w;
    t.watch_count_ = (n < 1) ? 1 : n;
    return after_custom(t);
  endfunction

  // ── SV-side condition: the wait runs in SV, on demand ───────────────────────────────────
  // The condition. Entered in the frame's own delivery process when the frame is due: implement it
  // as the plain wait the design needs (`repeat (3) @(posedge vif.clk);`, `@(vif.valid);`), with no
  // background watcher and no registration. The base implementation is after_watch's counted
  // watcher fires, or — for manual() and a bare subclass — the manual release alone.
  //
  // An override needs no bookkeeping around fire(): wait_release() runs this task and the release
  // latch side by side, so a fire() abandons an overriding wait (a native @ included) as soon as
  // it lands. Overriders that want to react to it may still read fired().
  virtual task wait_ready();
    if (watch_ != null)
      watch_.wait_edges(watch_count_);
    else
      wait_fire();
  endtask

  // Internal, called by the DPI export: run the condition and the manual release together and drop
  // whichever is still waiting when the other one finishes. Public only because the export is a
  // package-level task; a consumer never calls this.
  //
  // The kill runs in a private child process and is spelled `disable fork`, never `disable <name>`:
  // a named block is one statement shared by every activation of this method, so naming it ends the
  // arms of *every* frame waiting on this object, and those frames would be released before their
  // condition holds. A fork of its own keeps the kill local to this invocation's two arms, and it
  // also keeps `disable fork` away from this process's other children — the timer service weave
  // forks from the first process that arms a deadline, for one.
  task wait_release();
    if (fired_) return;
    fork
      begin
        fork
          wait_ready();
          wait_fire();
        join_any
        disable fork;
      end
    join
  endtask

  // Release every frame waiting on this object, and every frame that publishes with it later
  // (sticky — a late wait returns at once). Idempotent. This is the "the condition holds now" verb
  // and nothing else: a frame released this way is delivered normally, while revoking a publication
  // (`shuttle_publication::revoke()`) is the one verb that settles it without delivering.
  function void fire();
    if (kind != SHUTTLE_TRIG_SV) begin
      trace_trigger().error("fire() needs an SV-side trigger (shuttle_trigger::manual() or after_custom)");
      return;
    end
    if (fired_) return;
    fired_ = 1;
    ->fired_ev_;
  endfunction

  // Whether fire() has already released this trigger (a wait entered now returns immediately).
  function bit fired();
    return fired_;
  endfunction

  // Drop the registry entry: a frame created afterwards cannot wait on this object any more and
  // reports an error, while a wait already in flight keeps the object and is unaffected. Optional —
  // a run may keep every trigger alive to its end; this is what keeps a long run's registry bounded.
  function void drop();
    if (sv_id_ < 0) return;
    if (sv_by_id_.exists(sv_id_)) sv_by_id_.delete(sv_id_);
    sv_id_ = -1;
  endfunction

  // A trigger whose only condition is fire(): publish with it and release the frame when SV is
  // ready. Same object as after_custom(new), named for the common case.
  static function shuttle_trigger manual();
    shuttle_trigger t = new();
    return after_custom(t);
  endfunction

  // Publish on an SV-side condition: `t` carries the wait (a subclass overriding wait_ready(), the
  // plain manual latch, or after_watch's counted edges) and fire() releases it. The publish is the
  // same deferred publish as the built-in kinds: snapshot at the call, delivery starts when the wait
  // ends, one wait per frame, so every frame publishing with one object shares its condition and is
  // released by the same fire().
  static function shuttle_trigger after_custom(shuttle_trigger t);
    if (t == null) begin
      trace_trigger().error("after_custom needs a shuttle_trigger (pass the trigger, not null)");
      return none();
    end
    if (t.kind != SHUTTLE_TRIG_NONE && t.kind != SHUTTLE_TRIG_SV) begin
      trace_trigger().error("after_custom needs an SV-side trigger (a subclass or shuttle_trigger::manual())");
      return none();
    end
    t.kind = SHUTTLE_TRIG_SV;
    t.arg  = id_of(t);
    return t;
  endfunction

  // Internal: the registry id of `t`, allocated on first use.
  static function int id_of(shuttle_trigger t);
    if (t.sv_id_ < 0) begin
      t.sv_id_ = sv_next_id_;
      sv_next_id_ += 1;
      sv_by_id_[t.sv_id_] = t;
    end
    return t.sv_id_;
  endfunction

  // Internal: the object behind an id, null once it was released.
  static function shuttle_trigger from_id(int id);
    if (sv_by_id_.exists(id)) return sv_by_id_[id];
    return null;
  endfunction

  // Internal: the release latch, a plain wait on this object's own edge. The flag is written before
  // the edge, and both are observed without a scheduling point in between, so a fire() that lands
  // between the check and the @ is never lost (the systemc/sv analogue of a durable wait).
  protected task wait_fire();
    if (!fired_) @(fired_ev_);
  endtask
endclass

// The C++ side of an SV-side trigger: the frame's own delivery process blocks here until the
// condition holds or fire() releases it, so the frame's delivery starts exactly then. `status` 1
// means the id is gone (the trigger was released after the frame was created): C++ reports that as
// a `<trigger>` failure on the frame — no SV exception crosses the boundary, so a stale id is data.
//
// The wait is entered from the delivery unit's weave task (a C++→SV export call, which freezes this
// SV process with the C++ stack, exactly like weave's own wait); every other frame keeps running.
task automatic shuttle_sv_trigger_wait(input int trig_id, output int status);
  shuttle_trigger t = shuttle_trigger::from_id(trig_id);
  if (t == null) begin
    status = 1;
    return;
  end
  status = 0;
  t.wait_release();
endtask

`endif  // SHUTTLE_TRIGGER_SVH

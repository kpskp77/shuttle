`ifndef SHUTTLE_SUBSCRIPTION_SVH
`define SHUTTLE_SUBSCRIPTION_SVH

// ── Callback interfaces: existing classes implement them to plug in, without
//    spending the single-inheritance slot ──────────────────────────────────
interface class shuttle_sink;
  // Blocking callback: the adapter for the blocking entry —
  // invoked by the delivery units of `serial`/`ordered`/`unordered` and by the defer
  // section of `publish_now` (runs in a background simulation process, may
  // consume time)
  pure virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  // Nonblocking callback: the adapter for the nonblocking
  // entry — invoked synchronously by `publish_now` inside the publisher's
  // process, and also by `serial`/`ordered`/`unordered` (the compiler enforces zero
  // blocking)
  pure virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
endclass

// Cleanup hook: a blocking subscriber whose registration also carries one.
// `shuttle_cleanup` runs in the revoking process (the publisher's, not the cancelled
// one) when a frame targeting this subscriber is revoked while its callback is
// running — before the callback is cancelled at its next in-weave blocking point.
// It must not block, must be idempotent, and must release whatever `shuttle_invoke`
// acquired; `payload`/`meta` are exactly what `shuttle_invoke` was handed and are only
// valid for the duration of the call. Every target of a frame is revocable;
// implementing this class only says where the cleanup runs. What the target ends
// up counted as is decided by the broker: a revoked frame's target is revoked
// whether or not the callback got the cancellation (see shuttle_c_wait_pub_).
interface class shuttle_cleanup_sink extends shuttle_sink;
  // Returns 0 on success; any nonzero value is a cleanup failure and is
  // recorded as the target's Failure (future error codes may be assigned).
  pure virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
endclass

// ── Subscription registry: sub_id → callback object ─────────────────────
// DPI export names must be static, so C++ callbacks always enter via
// shuttle_sv_dispatch_[_nb] and this registry dispatches them to user objects
// by sub_id.
class shuttle_registry_;
  static local int             next_id_  = 1;
  static local shuttle_sink    sinks_[int];
  static local shuttle_sink_nb sinks_nb_[int];
  // Registrations with a cleanup hook only: an id that appears here has one.
  static local shuttle_cleanup_sink sinks_cleanup_[int];
  // Unsubscribed ids: the C++ side may still have in-flight deliveries (the
  // subscriber set was snapshotted at publish time); when such a delivery
  // arrives, drop it silently (not an SV-side error) but report it back via
  // shuttle_c_sub_retired_ so the frame records this subscriber's terminal
  // state as retired (instead of a phantom delivered); an id that was never
  // registered is still an error.
  static local bit             retired_[int];

  static function automatic int add_(shuttle_sink s, shuttle_sink_nb snb,
                                   shuttle_cleanup_sink sc = null);
    int id = next_id_++;
    if (s   != null) sinks_[id]         = s;
    if (snb != null) sinks_nb_[id]      = snb;
    if (sc  != null) sinks_cleanup_[id] = sc;
    return id;
  endfunction

  static function automatic void remove_(int id);
    sinks_.delete(id);
    sinks_nb_.delete(id);
    sinks_cleanup_.delete(id);
    retired_[id] = 1;
  endfunction

  // Blocking dispatch (`serial`/`ordered`): called by the exported task shuttle_sv_dispatch_
  static task automatic dispatch_(int id, const ref byte payload[], shuttle_meta meta);
    if (!sinks_.exists(id)) begin
      // In-flight delivery after unsubscribing: dropped silently on the SV
      // side (no line of its own), but C++ must be told, otherwise it would record
      // this delivery as delivered (a phantom success).
      if (retired_.exists(id)) begin
        trace_sub_().trace($sformatf("sid %0d retired: delivery arrived after unsubscribe",
                                    id));
        shuttle_c_sub_retired_(id);
        return;
      end
      trace_sub_().error($sformatf("subscriber %0d does not exist or lacks the blocking entry",
                                  id));
      return;
    end
    sinks_[id].shuttle_invoke(payload, meta);
  endtask

  // Cleanup dispatch: called by the exported function shuttle_sv_revoke_ from the
  // revoking process. Returns 0 on success and nonzero on failure. A retired id
  // has no cleanup to run (the subscriber left, its callback cannot be running
  // any more); an id that was never registered with a cleanup hook is a
  // broker/registry mismatch and is an error.
  static function automatic int dispatch_cleanup_(int id, const ref byte payload[], shuttle_meta meta);
    if (!sinks_cleanup_.exists(id)) begin
      if (!retired_.exists(id)) begin
        trace_sub_().error($sformatf("subscriber %0d has no cleanup entry", id));
        return 1;
      end
      return 0;
    end
    return sinks_cleanup_[id].shuttle_cleanup(payload, meta);
  endfunction

  // Nonblocking dispatch (`publish_now`): called by the exported function shuttle_sv_dispatch_nb_
  static function automatic void dispatch_nb_(int id, const ref byte payload[], shuttle_meta meta);
    if (!sinks_nb_.exists(id)) begin
      if (retired_.exists(id)) begin
        trace_sub_().trace($sformatf("sid %0d retired: nonblocking delivery arrived after unsubscribe",
                                    id));
        shuttle_c_sub_retired_(id);
        return;
      end
      trace_sub_().error(
          $sformatf("subscriber %0d lacks the nonblocking entry (publish_now must not dispatch to it)",
                    id));
      return;
    end
    sinks_nb_[id].shuttle_invoke_nb(payload, meta);
  endfunction
endclass

// ── Subscription handle ────────────────────────────────────────────────
class shuttle_subscription;
  local int    id_;
  local bit    active_;
  function new(int id);
    id_ = id;
    active_ = 1;
  endfunction
  // Counters stay readable after unsubscribe (same semantics as C++ Subscription)
  function longint received();
    return shuttle_c_sub_stat_(id_, 0);
  endfunction
  function longint dropped();
    return shuttle_c_sub_stat_(id_, 1);
  endfunction
  function longint revoked();
    return shuttle_c_sub_stat_(id_, 2);
  endfunction
  // Explicit unsubscribe (idempotent); no deliveries after unsubscribing
  // (in-progress deliveries are unaffected)
  function void unsubscribe();
    if (!active_) return;
    active_ = 0;
    // No line of its own: the broker's remove_sub reports this event (shuttle.sub,
    // "subscriber removed: sv sid N ..."), and one event keeps one voice.
    shuttle_c_unsubscribe_(id_);
    shuttle_registry_::remove_(id_);
  endfunction
endclass

// ── Subscription entry points ──────────────────────────────────────────
// ── Subscription: the entry is decided by *which function is called* ───
// One-to-one with C++ subscribe(pattern, fn) / subscribe(pattern, nb(fn)):
//   shuttle_subscribe    → register the blocking entry (export task, may consume simulation time)
//   shuttle_subscribe_nb → register the nonblocking entry (export function,
//                            zero delay, enforced by the compiler)
// To get both entries on one object, register twice (two subscribers, two
// callbacks per frame). The type_tag is a required argument of every entry
// point — whether a registration is type-filtered is a decision at the call
// site, never a parameter someone forgot — and an empty tag is rejected (the
// error line below: no subscriber, no silent wildcard). A concrete type_tag
// on a concrete topic binds that topic eagerly through the DPI declaration
// entry, and a mismatch with its binding is reported on the C++ side. A
// wildcard pattern only carries the tag for per-frame type filtering. "*" is
// the wildcard: the registration then matches every frame under the pattern
// whatever its tag, which is the SV counterpart of C++ subscribe_bytes (an SV
// sink receives bytes anyway, so the broker never reinterprets its payload).
// For "two behaviors behind the same entry", create two objects — SV has no
// closures, which is equivalent to two lambdas on the C++ side.
// The entry is no longer inferred from "which interface classes the class
// implements": the old implementation's $cast probing was exactly the root
// cause of subscriber_count and `publish_now` behavior diverging between C++
// and SV for the same configuration.
// Internal: shared implementation of the two public registration functions
// (VCS 2018.09 rejects local functions inside packages, so this is not
// declared local; the naming convention marks it internal)
function automatic shuttle_subscription shuttle_register_(string pattern, shuttle_sink s,
                                                shuttle_sink_nb snb, string type_tag,
                                                int caps,
                                                shuttle_cleanup_sink sc = null);
  int sid = shuttle_registry_::add_(s, snb, sc);
  automatic shuttle_subscription sub;
  // The SV-local id goes to C++ as sv_sid and comes back verbatim at
  // dispatch time; the broker retains the external subscriber state by sv_sid
  // so handle queries stay readable after unsubscribe.
  automatic int rc = shuttle_c_subscribe_(pattern, caps, type_tag, sid, (sc == null) ? 0 : 1);
  if (rc != 0) begin
    shuttle_registry_::remove_(sid);
    trace_sub_().error(
        $sformatf("subscribe failed (pattern='%s'): %s", pattern, shuttle_c_last_error_()));
    return null;
  end
  // The broker's register_sub reports this registration (shuttle.sub, "subscriber
  // registered: sv sid N pattern=... kind=cap=filter="), so the registry adds no
  // second line for the same event.
  sub = new(sid);
  return sub;
endfunction

// blocking entry (SV: export task): ≙ C++ subscribe(pattern, fn)
function automatic shuttle_subscription shuttle_subscribe(string pattern, shuttle_sink cb,
                                                          string type_tag);
  return shuttle_register_(pattern, cb, null, type_tag, SHUTTLE_CAP_BLOCKING);
endfunction

// nonblocking entry (SV: export function): ≙ C++ subscribe(pattern, nb(fn))
function automatic shuttle_subscription shuttle_subscribe_nb(string pattern, shuttle_sink_nb cb,
                                                             string type_tag);
  return shuttle_register_(pattern, null, cb, type_tag, SHUTTLE_CAP_NONBLOCKING);
endfunction

// blocking entry with a cleanup hook: ≙ C++ subscribe(pattern, fn,
// on_cleanup). Every target is revocable; this overload only registers where the
// cleanup runs, and only a blocking entry can carry a hook (why: see
// docs/architecture.md, "Revocation is a decision taken while the frame is in
// flight") — there is no nonblocking variant.
function automatic shuttle_subscription shuttle_subscribe_with_cleanup(
    string pattern, shuttle_cleanup_sink cb, string type_tag);
  return shuttle_register_(pattern, cb, null, type_tag, SHUTTLE_CAP_BLOCKING, cb);
endfunction

`endif  // SHUTTLE_SUBSCRIPTION_SVH

`ifndef SHUTTLE_DPI_SVH
`define SHUTTLE_DPI_SVH

// ── DPI: imports (provided by libshuttle.so on the C++ side) ───────────
// All are context imports: the implementations may call back into the
// exports below (dispatch / time).
import "DPI-C" context function int shuttle_c_publish_now(
    string topic, string type_tag, byte payload[], int now_policy, int unsigned corr_id = 0);
import "DPI-C" context function int shuttle_c_publish_serial(
    string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg,
    string trig_name, int unsigned corr_id = 0);
import "DPI-C" context function int shuttle_c_publish_concurrent(
    string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg,
    string trig_name, int unsigned corr_id = 0);
import "DPI-C" context task shuttle_c_wait_pub(
    int pub_id, longint timeout_fs, output int status);
import "DPI-C" context function int shuttle_c_pub_done(int pub_id);
// Publication counter query: kind 0=expected 1=finished 2=skipped-by-policy
// 3=deferred 4=retired 5=revoked
import "DPI-C" context function int shuttle_c_pub_stat(int pub_id, int kind);
// Revocation of one frame: 1 = accepted, 0 = already done or already revoked,
// -1 = unknown pub_id (an error). shuttle_c_pub_revoking reports whether
// revocation was ever accepted for this frame.
import "DPI-C" context function int shuttle_c_pub_revoke(int pub_id);
import "DPI-C" context function int shuttle_c_pub_revoking(int pub_id);
// Batch revocation over the active set: how many frames this call newly
// revoked (0 also covers a malformed pattern — see shuttle_c_last_error).
import "DPI-C" context function int shuttle_c_revoke_topic(string pattern);
import "DPI-C" context function int shuttle_c_revoke_all();
import "DPI-C" context function string shuttle_c_pub_error(int pub_id);
// Report back to C++ when an in-flight delivery reaches an already-unsubscribed id
// (no error — just lets C++ record that delivery as retired)
import "DPI-C" context function void shuttle_c_sub_retired(int sv_sid);
// Whether the frame of the delivery now in flight is revoked (0 outside a
// delivery). This is the one revocation fact an SV callback cannot observe for
// itself. The responder adapters read it to drop an answer they must not
// publish; the broker settles the target as revoked from its own record, so no
// terminal state is ever declared on the SV side. shuttle_c_wait_pub
// additionally answers SHUTTLE_WAIT_CANCELLED when the revocation cancelled the
// wait itself.
import "DPI-C" context function int shuttle_c_frame_revoked();
import "DPI-C" context function int shuttle_c_subscribe(
    string topic, int caps, string type_tag, int sv_sid);
// Registration with a cleanup hook: the blocking entry plus
// shuttle_cleanup_sink::cleanup, which C++ runs when a frame targeting this
// subscriber is revoked while its callback is running. Every target is
// revocable; the hook only decides where the cleanup runs.
import "DPI-C" context function int shuttle_c_subscribe_with_cleanup(
    string topic, string type_tag, int sv_sid);
import "DPI-C" context function void shuttle_c_unsubscribe(int sv_sid);
import "DPI-C" context function void shuttle_c_set_retained(string topic, bit retained);
// Request/response: the corr_id allocation point.
// The correlation id sequence lives on the C++ side (the Requester's counter),
// so an SV Requester shares one id sequence with C++.
// shuttle_c_take_corr_id never returns 0.
import "DPI-C" context function int shuttle_c_take_corr_id();
import "DPI-C" context function string shuttle_c_last_error();

// Frame-pull protocol: before calling shuttle_sv_dispatch[_nb], C++ sets the
// current frame's byte stream as process-level context; SV pulls it inside the
// export body: frame_len() gives the length, the SV side allocates the dynamic
// array, and frame_payload() copies the whole frame into it — one crossing per
// frame, a memcpy on the C++ side (the array is SV-owned because VCS 2018.09's
// svdpi.h has no svCreateArray).
import "DPI-C" context function int shuttle_c_frame_len();
import "DPI-C" context function void shuttle_c_frame_payload(output byte payload[]);

// ── DPI: exports (provided by this package, called back by the C++ broker) ──
// Same precedent as weave: exports live inside the package (verified on
// VCS); if a target simulator rejects in-package exports, move these
// entries into a module — the protocol is unchanged.
export "DPI-C" task shuttle_sv_dispatch;
export "DPI-C" function shuttle_sv_dispatch_nb;
export "DPI-C" function shuttle_sv_revoke;
// The SV-side end of a SHUTTLE_TRIG_SV trigger: C++ enters this inside the frame's own delivery
// task and blocks until the trigger's condition holds or fire() releases it. Status 1 = the trigger
// id is gone (released after the frame was created).
export "DPI-C" task shuttle_sv_trigger_wait;

`endif  // SHUTTLE_DPI_SVH

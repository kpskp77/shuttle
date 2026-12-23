`ifndef SHUTTLE_DPI_SVH
`define SHUTTLE_DPI_SVH

// ── DPI: imports (provided by libshuttle.so on the C++ side) ───────────
// All are context imports: the implementations may call back into the
// exports below (dispatch / time).
import "DPI-C" context function int shuttle_c_publish_now_(
    string topic, string type_tag, byte payload[], int now_policy, int unsigned corr_id = 0);
import "DPI-C" context function int shuttle_c_publish_serial_(
    string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg,
    string trig_name, int unsigned corr_id = 0);
import "DPI-C" context function int shuttle_c_publish_ordered_(
    string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg,
    string trig_name, int unsigned corr_id = 0);
import "DPI-C" context function int shuttle_c_publish_unordered_(
    string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg,
    string trig_name, int unsigned corr_id = 0);
// Bind a concrete topic to a type tag without publishing (0 = success,
// 1 = failure; reason in shuttle_c_last_error_). Used by shuttle_publisher's
// constructor; concrete typed SV subscriptions bind inside shuttle_c_subscribe_.
import "DPI-C" context function int shuttle_c_declare_topic_(string topic, string type_tag);
import "DPI-C" context task shuttle_c_wait_pub_(
    int pub_id, longint timeout_fs, output int status);
// Batch completion barriers: wait for the active frames matching a pattern /
// every active frame, snapshotted when the task starts. timeout_fs=0 waits
// forever. The status uses the same codes as shuttle_c_wait_pub_; failures of
// individual frames are not aggregated here.
import "DPI-C" context task shuttle_c_wait_topic_(
    string pattern, longint timeout_fs, output int status);
import "DPI-C" context task shuttle_c_wait_all_(longint timeout_fs, output int status);
// Quiescence: wait until no matching active frame remains. Not a snapshot:
// frames published while the task is parked at a blocking point are picked up by the next pass.
// timeout_fs=0 waits forever; status uses the same codes as the waits above.
import "DPI-C" context task shuttle_c_quiesce_topic_(
    string pattern, longint timeout_fs, output int status);
import "DPI-C" context task shuttle_c_quiesce_all_(longint timeout_fs, output int status);
import "DPI-C" context function int shuttle_c_pub_done_(int pub_id);
// Publication counter query: kind 0=expected 1=finished 2=skipped-by-policy
// 3=deferred 4=retired 5=revoked
import "DPI-C" context function int shuttle_c_pub_stat_(int pub_id, int kind);
// Revocation of one frame: 1 = accepted, 0 = already done or already revoked,
// -1 = unknown pub_id (an error). shuttle_c_pub_revoking_ reports whether
// revocation was ever accepted for this frame.
import "DPI-C" context function int shuttle_c_pub_revoke_(int pub_id);
import "DPI-C" context function int shuttle_c_pub_revoking_(int pub_id);
// Batch revocation over the active set: how many frames this call newly
// revoked (0 also covers a malformed pattern — see shuttle_c_last_error_).
import "DPI-C" context function int shuttle_c_revoke_topic_(string pattern);
import "DPI-C" context function int shuttle_c_revoke_all_();
import "DPI-C" context function string shuttle_c_pub_error_(int pub_id);
// Report back to C++ when an in-flight delivery reaches an already-unsubscribed id
// (no error — just lets C++ record that delivery as retired)
import "DPI-C" context function void shuttle_c_sub_retired_(int sv_sid);
// Whether the frame of the delivery now in flight is revoked (0 outside a
// delivery). This is the one revocation fact an SV callback cannot observe for
// itself. shuttle_publisher::reply reads it to drop an answer to a revoked
// request; the broker settles the target as revoked from its own record, so no
// terminal state is ever declared on the SV side. shuttle_c_wait_pub_
// additionally answers SHUTTLE_WAIT_CANCELLED when the revocation cancelled the
// wait itself.
import "DPI-C" context function int shuttle_c_frame_revoked_();
import "DPI-C" context function int shuttle_c_subscribe_(
    string pattern, int caps, string type_tag, int sv_sid);
// Registration with a cleanup hook: the blocking entry plus
// shuttle_cleanup_sink::cleanup, which C++ runs when a frame targeting this
// subscriber is revoked while its callback is running. Every target is
// revocable; the hook only decides where the cleanup runs.
import "DPI-C" context function int shuttle_c_subscribe_with_cleanup_(
    string pattern, string type_tag, int sv_sid);
import "DPI-C" context function void shuttle_c_unsubscribe_(int sv_sid);
// Subscription counter query: kind 0=received 1=dropped 2=revoked; counters stay
// readable after unsubscribe. Unknown sv_sid returns -1.
import "DPI-C" context function int shuttle_c_sub_stat_(int sv_sid, int kind);
import "DPI-C" context function void shuttle_c_set_retained_(string topic, bit retained);
// Request/response: the corr_id allocation point.
// The correlation id sequence lives on the C++ side (the Requester's counter),
// so an SV Requester shares one id sequence with C++.
// shuttle_c_take_corr_id_ never returns 0.
import "DPI-C" context function int shuttle_c_take_corr_id_();
import "DPI-C" context function string shuttle_c_last_error_();

// Frame-pull protocol: before calling shuttle_sv_dispatch_[_nb], C++ sets the
// current frame's byte stream as process-level context; SV pulls it inside the
// export body: frame_len() gives the length, the SV side allocates the dynamic
// array, and frame_payload() copies the whole frame into it — one crossing per
// frame, a memcpy on the C++ side (the array is SV-owned because VCS 2018.09's
// svdpi.h has no svCreateArray).
import "DPI-C" context function int shuttle_c_frame_len_();
import "DPI-C" context function void shuttle_c_frame_payload_(output byte payload[]);

// ── DPI: exports (provided by this package, called back by the C++ broker) ──
// Same precedent as weave: exports live inside the package (verified on
// VCS); if a target simulator rejects in-package exports, move these
// entries into a module — the protocol is unchanged.
export "DPI-C" task shuttle_sv_dispatch_;
export "DPI-C" function shuttle_sv_dispatch_nb_;
export "DPI-C" function shuttle_sv_revoke_;
// The SV-side end of a SHUTTLE_TRIG_SV trigger: C++ enters this inside the frame's own delivery
// task and blocks until the trigger's condition holds or fire() releases it. Status 1 = the trigger
// id is gone (released after the frame was created).
export "DPI-C" task shuttle_sv_trigger_wait_;

`endif  // SHUTTLE_DPI_SVH

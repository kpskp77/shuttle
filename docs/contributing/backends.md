# Adding a backend

A backend is one implementation of the seven-entry port contract in `src/backend/backend.hpp`; the boundary it serves is described in [backends](../backends.md).

A new backend is a new directory `src/backend/<name>/` whose `bridge.cpp`
provides the seven entries declared in `src/backend/backend.hpp`:

| Entry | Contract |
| --- | --- |
| `available()` | Whether this build has an external (SV) subscriber channel. |
| `dispatch(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | Blocking delivery of `serial`/`ordered`/`unordered`, called in a task context; `handle` is the backend-side number the subscriber received at registration, passed through without interpretation; the meta fields are forwarded verbatim so `Meta` is identical in both languages. |
| `dispatch_nb(...)` | Delivery for `publish_now`, called in the publisher's process context; must not reach a blocking point. |
| `revoke(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | Runs the cleanup hook of a delivery that is in flight (revocation of an external subscriber). Called in the revoking process, never in the cancelled one; must not block or consume time. Returns 0 on success and a nonzero status when the cleanup hook fails; the broker records that status as a `Failure` and settles the target `failed`. |
| `note_retired_delivery()` / `take_retired_delivery()` | The unsubscribe feedback channel: the backend sets a flag when a dispatch finds its target already unsubscribed; the broker collects it after the call to record the delivery as retired. |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | The revocation fact, published by the broker rather than reported by the backend: `Broker::deliver` constructs a `FrameScope` over the frame's `revoke_requested` around `dispatch` / `dispatch_nb`, and the backend exposes it through `frame_revoked()`. The scope is keyed by the delivery task (`weave::current_task()`), not held in one process-wide slot: several blocking entries can be parked at the same time and resume in neither LIFO nor FIFO order, so each task reads the flag of its own frame. Scoped values nest within a task, so a delivery triggered from inside a callback restores the outer one on return. One reader: SV `shuttle_publisher::reply` (withhold an answer). It never settles a target — the broker does that from its own slot, which is what makes the outcome the same for a callback at an in-weave blocking point and one in out-of-weave blocking. |

Neither the broker nor the header changes when a backend is added — unless the
new backend cannot provide delivery at all, in which case the contract itself
is the wrong shape. Time is deliberately not part of this contract: simulation
time is owned by weave, and the broker reads `weave::now()` directly.

The same directory split applies at every level: DPI-C surface, external
facade, `detail::backend` implementation, and SV package sources stay inside
the backend's own directory (or `sv/`) and never enter `backend.hpp` or the
public headers.

### svdpi is the only FFI-carrying backend, and there will never be a second one

Only svdpi has a foreign-function interface to maintain: it is the sole
backend with an external caller, so `dpi.cpp` (the DPI surface) and
`facade.cpp` (the external facade and FFI error channel) live in the svdpi
directory and the systemc build does not compile them. The price is an
explicitly accepted, permanent asymmetry: the svdpi directory sees broker
internals (`broker/broker.hpp`) because `facade.cpp` must orchestrate
preflight, envelope construction, and target-set snapshots, while the systemc
backend knows the broker only through the seven-entry narrow port above. A
future backend with external subscribers would follow the svdpi arrangement —
its own FFI surface in its own directory — and the seven-entry contract would
still be the only face the broker sees.

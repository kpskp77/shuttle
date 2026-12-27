# Adding a backend

A backend is one implementation of the port contract in `src/backend/backend.hpp`; the contract and
the two existing implementations are described in [backends](../backends.md).

To add one:

1. Create `src/backend/<name>/` with a `bridge.cpp` that defines all seven entries and `FrameScope`.
   Keep `available()` accurate: `false` means no external subscriber channel, and a correct broker
   never reaches the delivery entries then.
2. Add `<name>` to the `backend` option in `xmake.lua`. The library target already enumerates
   `src/backend/<name>/**.cpp` from that option; core sources stay separate.
3. Keep every backend-specific piece inside its own directory: FFI surface, external facade,
   internal headers, and any SV package sources under `sv/`. None of them enters `backend.hpp` or a
   public header.
4. Do not add a backend macro, an `#if` around a backend translation unit, or a cross-backend
   include. If delivery cannot be expressed through the existing port, change the contract itself
   instead of adding a side channel.

Neither the broker nor `backend.hpp` changes when a backend is added, unless the new backend cannot
provide delivery at all — then the contract is wrong and has to change as a contract, not as a
backend exception.

Only svdpi carries an FFI. Its `dpi.cpp` (DPI-C surface) and `facade.cpp` (external facade and FFI
error channel) stay in the svdpi directory, and the systemc build does not compile them. This is an
accepted, permanent asymmetry: the svdpi directory may see broker internals (`broker/broker.hpp`)
because `facade.cpp` has to orchestrate preflight, envelope construction and target-set snapshots;
the systemc backend knows the broker only through the seven-entry port. A future backend with
external subscribers follows the svdpi arrangement — its own FFI surface in its own directory —
while the broker still sees only the port.

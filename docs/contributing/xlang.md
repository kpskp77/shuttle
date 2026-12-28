# Adding an external language

An external language interface is one implementation of the port contract in
`src/xlang/xlang.hpp`; the contract and the SV implementation are described in
[external language interfaces](../xlang.md).

To add one:

1. Create `src/xlang/<language>/` with a `bridge.cpp` that defines the language's
   `detail::xlang::Language` table (`dispatch`, `dispatch_nb`, `revoke`) and exposes it to the
   directory's facade. Put the language's own facade, FFI surface, internal headers and
   foreign-language package sources inside the same directory. Add the language to
   `xmake.lua`: gate its `add_requires` and its `src/xlang/<language>/*.cpp` sources on
   `xlang_enabled("<language>")`, so the `shuttle` target adds them and their package requirements
   only when `xlang` enables the language. Do not add a per-language build option or an `#if`
   around its sources; `backend=systemc` always compiles no external interface.
2. Register each external subscriber with the language table (`Broker::register_sub` stores it on
   the subscriber). The broker routes a publish to every matching subscriber regardless of language
   and calls the owning table, so cross-language delivery — SystemVerilog to Python and back, for
   example — needs no direct link between language directories. Keep subscriber handles unique only
   within the table; the broker keys external subscriptions by `(language table, handle)`.
3. Keep every language-specific piece inside its own directory: FFI surface, external facade,
   internal headers, and any foreign package sources. None of them enters `xlang.hpp` or a
   public header. Keep C++ helper names that are private to one language from colliding with
   another language's facade symbols.
4. Do not add a backend macro, an `#if` around an interface translation unit, or a cross-interface
   include. If delivery cannot be expressed through the existing port, change the contract itself
   instead of adding a side channel.

Neither the broker nor `xlang.hpp` changes when a language is added, unless the new language
cannot provide delivery at all — then the contract is wrong and has to change as a contract, not as
a language exception.

`sv` is the first implementation. Its `bridge.cpp` defines the SV table, `dpi.cpp` holds the DPI-C
surface, and `facade.cpp` holds the broker-side facade and FFI error channel; all of them stay in
`src/xlang/sv/`. That facade may see broker internals (`broker/broker.hpp`) because it has to
orchestrate preflight, envelope construction and target-set snapshots, while the broker core still
knows a language only through its `Language` table. A future language follows the same arrangement
with its own FFI surface and facade in its own directory.

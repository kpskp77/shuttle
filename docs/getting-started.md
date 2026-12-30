# Install and build

## Requirements

- xmake 2.8 or newer.
- A C++17 compiler. The library builds as C++17 and its public API is complete there.
- For the `svdpi` simulation backend, a simulator that loads a DPI shared library (this repository
  uses VCS).

## Add the package

shuttle and its dependencies are published in [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo).
Register that repository once, globally or per project:

```console
xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
-- or, inside xmake.lua
add_repositories("eda https://github.com:kpskp77/xmake-repo.git")
```

Then require shuttle. The `backend` config selects weave's simulation backend and pulls the
matching kernel package in. External language interfaces are controlled by `xlang`: `svdpi`
enables `sv` by default, while `systemc` builds no external interface; a direct xmake build can
override it with `--xlang=none` or a comma-separated list.

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })
-- or { backend = "systemc" } for a local C++ run

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi: the simulator loads the target with -sv_lib
    add_files("src/*.cpp")
    add_packages("shuttle")
```

## Compile the SystemVerilog side

The package installs headers and the C++ library; `sv/shuttle/shuttle_pkg.sv` ships with the shuttle source
tree instead. Compile in this order:

1. `weave_pkg.sv` (from the weave source tree)
2. `simlog_pkg.sv` (from the simlog source tree)
3. `sv/shuttle/shuttle_pkg.sv`
4. your testbench

Then `import shuttle_pkg::*;` and construct publishers and subscribers. Add `-timescale=1ps/1ps`:
neither `weave_pkg` nor `simlog_pkg` carries a `timescale`, and VCS rejects a `timescale`-bearing
module that follows one.

The SV message class must mirror the C++ struct: same fields, same order, same type tag. The
reflection macro registers that tag in the SV type tag registry and generates `encode` / `decode`
from the listed field codecs, so the publisher, mailbox, requester and subscriber entries resolve
the type tag from the class and cannot drift.
[Recipes](recipes.md#cross-the-language-boundary) shows the pair.

## Run under the simulator

`libweave`, `libsimlog` and `libspdlog` are shared libraries, so anything loading `libshuttle.so` —
`simv` included — must find them. Start it through `xmake run`, which puts the package directories
on the search path, or set the loader path yourself. Do not copy the libraries next to `simv`.

## Verify this checkout

```bash
just example-sc    # systemc backend, local run; last line "WEAVE TEST PASSED"
just example-vcs   # svdpi backend, SV interface under VCS; judged by "SHUTTLE DEMO PASSED"
just example-all   # examples on both simulation backends
just test-all      # full test suites, both simulation backends
```

On a machine without VCS, `tests/run-eda.sh` prints `[svdpi-test] skipped` and exits 0.
`just example-vcs` and `just test-vcs` then degrade to a compile-only pass; that is still a pass.

## C++ standard

The build uses `set_languages("c++17")`; the public headers require C++17 and no C++20 feature.
`include/shuttle/detail/interface.hpp` is installed for the public templates, not as a user entry
point. Library and user code are always built from the same headers; no binary compatibility across
versions is promised.

## Next

- [Concepts](concepts.md) — the execution model and the vocabulary the rest of the docs use.
- [Recipes](recipes.md) — a first frame, waits, request/response, mailbox, triggers, revocation.
- [API reference](api/index.md) — shared behavior for C++ and SV, with both spellings side by side.

# shuttle

English | [简体中文](README_zh.md)

A **typed publish-subscribe framework** for EDA verification environments. C++ components,
SystemVerilog components, and C++ ↔ SV crossings communicate through one broker, one type system,
and one delivery semantics. Simulation (time, tasks, events) comes from weave; the SV external
language interface carries cross-language frames over DPI.

```mermaid
flowchart TB
    subgraph SIM["shuttle"]
        direction TB
        CP["<b>C++ publish</b>"]
        SP["<b>SV publish</b>"]
        B["<b>broker</b>"]
        CS["<b>C++ subscribe</b>"]
        SS["<b>SV subscribe</b>"]
    end

    CP -->|"publish"| B
    SP -->|"publish (DPI)"| B
    B -->|"deliver"| CS
    B -->|"deliver (DPI)"| SS

    classDef cpp fill:#e8f1fb,stroke:#4a7dbd,stroke-width:1.5px,color:#10233a
    classDef sv fill:#e9f8ef,stroke:#2f9e63,stroke-width:1.5px,color:#0d3b26
    classDef core fill:#fff3dd,stroke:#c98a1a,stroke-width:2px,color:#3d3a00
    class CP,CS cpp
    class SP,SS sv
    class B core
```

Every path goes through the single broker: in-language delivery needs no bridge, and cross-language
delivery crosses the DPI boundary. Shuttle is not an RPC framework, not a bus functional model, and
not a UVM layer. It owns exactly one thing: which of a frame's matching subscribers are called,
when, through which entry, and with what recorded outcome. All concurrency orchestration (tasks,
time, events) is delegated to [weave](https://github.com/kpskp77/weave).

## Install

shuttle is published in [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo). Register the
repository once, then require the package:

```console
xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })
-- or { backend = "systemc" } for a local C++ run

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi: the simulator loads the target with -sv_lib
    add_files("src/*.cpp")
    add_packages("shuttle")
```

`backend = "svdpi"` compiles the SystemVerilog interface; add `sv/shuttle/shuttle_pkg.sv` to the
simv compile order to publish and subscribe from SV as well. `backend = "systemc"` builds the local
C++-only package.

## First frame

```cpp
#include <shuttle/shuttle.hpp>

struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)

shuttle::Publisher<UartTx> pub("uart0.tx");
auto mon = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* blocking entry: may wait */ });

auto h = pub.publish_serial(UartTx{0x11, 0x5A});   // per-topic FIFO, background
h.result();                                        // wait, rethrow the first failure
```

The SystemVerilog half publishes and subscribes on the same topic and type tag; both languages
meet on one broker. C++ handles default `C` to `Codec<T>`, so built-in, reflected and custom codecs
cross to SV or byte subscribers without naming the codec; a type without a codec still works
inside C++. SV handles default their codec to the message class. Pass another codec type as the
second template argument to select a different byte layout. The
[getting-started guide](docs/getting-started.md) covers the SV
compile order, the simulator load path and both simulation backends.

## Documentation

The docs are a VitePress site under [`docs/`](docs/).

| Page | What it answers |
| --- | --- |
| [Getting started](docs/getting-started.md) | install, build, SV compile order, simulator load path, simulation backends |
| [Concepts](docs/concepts.md) | execution model and vocabulary |
| [Recipes](docs/recipes.md) | task-shaped examples |
| [API reference](docs/api/index.md) | concept pages shared by C++ and SystemVerilog |
| [Architecture](docs/architecture.md) | why the implementation is shaped this way |
| [External language interfaces](docs/xlang.md) | external port contract and the SV implementation |
| [Positioning](docs/positioning.md) | what shuttle does not provide, and the limits you will hit |
| [Adding an external language](docs/contributing/xlang.md) | the port contract for a new language |

To preview the site locally:

```bash
just docs-install && just docs-dev
```

## Build and verify this repository

```bash
just example-sc    # systemc backend, local run; last line "WEAVE TEST PASSED"
just example-vcs   # svdpi backend, SV interface under real VCS; judged by "SHUTTLE DEMO PASSED"
just example-all   # examples on both simulation backends
just test-all      # full test suites, both simulation backends
```

`tests/run-eda.sh` prints `[svdpi-test] skipped` and exits 0 on machines without VCS, so the VCS
recipes degrade to a compile-only pass there — that is a pass, not a failure.

## Language standard

The library builds as **C++17**, and the public API is complete there. `Meta::topic_name` and
`Meta::type_tag` are `std::string_view`s into broker-owned storage. `include/shuttle/detail/interface.hpp`
is installed for the public templates, not as a user entry point; library and user code are always
built from the same headers.

## Repository layout

```
include/shuttle/    Public C++ API: shuttle.hpp (umbrella) + one header per subject; detail/ = internal interfaces shared with public templates
src/                Language- and simulation-backend-agnostic translation units
src/broker/         Broker internals: model, routing/validation/binding, dispatch scheduling
src/xlang/       External language boundary (xlang.hpp, Language table, FrameScope in xlang.cpp, shared broker_facade) + one directory per language (sv/)
sv/                 sv/shuttle/shuttle_pkg.sv — the SV-side package (after weave_pkg.sv + simlog_pkg.sv)
examples/           Per-feature demos of the public API, both languages
tests/              Test suites, one subject file per suite in each language; VCS runner
docs/               VitePress documentation site, English at the root and Chinese under zh/
```

[AGENTS.md](AGENTS.md) is the constraint checklist every change is checked against.

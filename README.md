# shuttle

A **typed publish-subscribe framework** for EDA verification environments. C++ components,
SystemVerilog components, and C++ ↔ SV crossings communicate through one broker, one type system,
and one delivery semantics, on either the `svdpi` or the `systemc` backend.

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
$ xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })  -- or backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi: the simulator loads the target with -sv_lib
    add_files("src/*.cpp")
    add_packages("shuttle")
```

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
meet on one broker. The [getting-started guide](docs/getting-started.md) covers the SV compile
order, the simulator load path and both backends.

## Documentation

The docs are a VitePress site under [`docs/`](docs/), English and Chinese side by side.

| | English | 简体中文 |
| --- | --- | --- |
| Getting started | [Install and build](docs/getting-started.md) | [安装与构建](docs/zh/getting-started.md) |
| Concepts | [Execution model and vocabulary](docs/concepts.md) | [执行模型与术语](docs/zh/concepts.md) |
| Recipes | [Task-shaped examples](docs/recipes.md) | [按任务组织的示例](docs/zh/recipes.md) |
| API overview | [Headers and shared contracts](docs/api/index.md) | [头文件与共享契约](docs/zh/api/index.md) |
| C++ API | [Complete surface](docs/api/cpp.md) | [完整公开面](docs/zh/api/cpp.md) |
| SystemVerilog API | [Complete surface](docs/api/sv.md) | [完整公开面](docs/zh/api/sv.md) |
| Design | [Architecture](docs/architecture.md) · [Backends](docs/backends.md) · [Positioning](docs/positioning.md) | [架构](docs/zh/architecture.md) · [后端](docs/zh/backends.md) · [定位](docs/zh/positioning.md) |
| Contributing | [Adding a backend](docs/contributing/backends.md) | [新增后端](docs/zh/contributing/backends.md) |

To preview the site locally:

```bash
just docs-install && just docs-dev
```

## Build and verify this repository

```bash
just example-sc    # systemc backend, local run; last line "WEAVE TEST PASSED"
just example-vcs   # svdpi backend under real VCS; judged by "SHUTTLE DEMO PASSED"
just example-all   # examples on both backends
just test-all      # full test suites, both backends
```

`tests/run-eda.sh` prints `[svdpi-test] skipped` and exits 0 on machines without VCS, so the VCS
recipes degrade to a compile-only pass there — that is a pass, not a failure.

## Language standard and ABI

The library builds as **C++17**, and the public API is complete there. `Meta::topic_name` and
`Meta::type_tag` are `std::string_view`s into broker-owned storage, so upgrading `libshuttle.so`
requires recompiling user translation units against the new headers. Semantics do not change;
layout does.

## Repository layout

```
include/shuttle/    Public C++ API: shuttle.hpp (umbrella) + one header per subject; detail/ = ABI layer
src/                Backend-agnostic translation units
src/broker/         Broker internals: model, routing/validation/binding, dispatch scheduling
src/backend/        Backend boundary (backend.hpp, seven entries) + one backend directory
sv/                 sv/shuttle/shuttle_pkg.sv — the SV-side package (after weave_pkg.sv + simlog_pkg.sv)
examples/           Per-feature demos of the public API, both languages
tests/              Test suites, one subject file per suite in each language; VCS runner
docs/               VitePress documentation site, English at the root and Chinese under zh/
```

[AGENTS.md](AGENTS.md) is the constraint checklist every change is checked against.

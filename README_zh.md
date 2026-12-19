# shuttle

[English](README.md) | 简体中文

面向 EDA 验证环境的**类型化发布-订阅框架**。C++ 组件、SystemVerilog 组件以及两者之间的通信，共用同一个 broker、同一套类型系统、同一套投递语义；后端可选 `svdpi` 或 `systemc`。

```mermaid
flowchart TB
    subgraph SIM["shuttle"]
        direction TB
        CP["<b>C++ 发布</b>"]
        SP["<b>SV 发布</b>"]
        B["<b>broker</b>"]
        CS["<b>C++ 订阅</b>"]
        SS["<b>SV 订阅</b>"]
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

所有路径都经过同一个 broker：同语言投递不碰桥，跨语言投递过一次 DPI 边界。shuttle 不是 RPC 框架，不是总线功能模型，也不是 UVM 适配层。它只管一件事：把一帧送到匹配的订阅者手里，并记下每个目标是否被调用、什么时候被调用、从哪个入口进入、最后是什么结局。任务、时间、事件等并发编排全部交给 [weave](https://github.com/kpskp77/weave)。

## 安装

shuttle 发布在 [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。先注册仓库，再声明包：

```console
$ xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })  -- 或 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi：仿真器用 -sv_lib 加载
    add_files("src/*.cpp")
    add_packages("shuttle")
```

## 发布第一帧

```cpp
#include <shuttle/shuttle.hpp>

struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)

shuttle::Publisher<UartTx> pub("uart0.tx");
auto mon = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* blocking 入口：可以等待 */ });

auto h = pub.publish_serial(UartTx{0x11, 0x5A});   // 每 topic FIFO，后台执行
h.result();                                        // 等待完成；失败时重抛第一个失败
```

SystemVerilog 侧用同样的 topic 和类型标签发布、订阅，两种语言就在同一个 broker 上碰面。[安装与构建](docs/zh/getting-started.md)讲 SV 编译顺序、仿真器加载路径和两个后端。

## 文档

文档是 [`docs/`](docs/) 下的 VitePress 站点，中英文并列。

| | 简体中文 | English |
| --- | --- | --- |
| 开始使用 | [安装与构建](docs/zh/getting-started.md) | [Install and build](docs/getting-started.md) |
| 概念 | [执行模型与术语](docs/zh/concepts.md) | [Execution model and vocabulary](docs/concepts.md) |
| 常见任务 | [按任务组织的示例](docs/zh/recipes.md) | [Task-shaped examples](docs/recipes.md) |
| API 总览 | [头文件与共享契约](docs/zh/api/index.md) | [Headers and shared contracts](docs/api/index.md) |
| C++ API | [完整公开面](docs/zh/api/cpp.md) | [Complete surface](docs/api/cpp.md) |
| SystemVerilog API | [完整公开面](docs/zh/api/sv.md) | [Complete surface](docs/api/sv.md) |
| 设计 | [架构](docs/zh/architecture.md) · [后端](docs/zh/backends.md) · [定位](docs/zh/positioning.md) | [Architecture](docs/architecture.md) · [Backends](docs/backends.md) · [Positioning](docs/positioning.md) |
| 贡献 | [新增后端](docs/zh/contributing/backends.md) | [Adding a backend](docs/contributing/backends.md) |

本地预览：

```bash
just docs-install && just docs-dev
```

## 构建与验证本仓库

```bash
just example-sc    # systemc 后端，本地运行；最后一行 "WEAVE TEST PASSED"
just example-vcs   # svdpi 后端，真实 VCS；以 "SHUTTLE DEMO PASSED" 判过
just example-all   # 两个后端都跑示例
just test-all      # 两个后端的完整测试套件
```

没有 VCS 时，`tests/run-eda.sh` 会打印 `[svdpi-test] skipped` 并返回 0，VCS 相关配方退化为只编译，同样算通过。

## 语言标准与 ABI

库按 **C++17** 构建，公开 API 在 C++17 下完整。`Meta::topic_name` 与 `Meta::type_tag` 是指向 broker 自有存储的 `std::string_view`；升级 `libshuttle.so` 之后，使用它的翻译单元必须用新头文件重新编译。语义不变，ABI 布局会变。

## 目录布局

```
include/shuttle/    公开 C++ API：shuttle.hpp（总头）+ 每主题一个头文件；detail/ = ABI 层
src/                与后端无关的翻译单元
src/broker/         broker 内部：模型、路由/校验/绑定、投递调度
src/backend/        后端边界（backend.hpp，七个条目）+ 一个后端目录
sv/                 sv/shuttle/shuttle_pkg.sv——SV 侧包（在 weave_pkg.sv + simlog_pkg.sv 之后编译）
examples/           公开 API 的分主题示例，两种语言
tests/              测试套件，每套在每种语言下各有一个主题文件；另有 VCS 运行脚本
docs/               VitePress 文档站，英文在根，中文在 zh/
```

[AGENTS.md](AGENTS.md) 是每次改动都要逐条对照的约束清单。

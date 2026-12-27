# 安装与构建

## 环境要求

- xmake 2.8 或更新。
- 支持 C++17 的编译器。库按 C++17 构建，公开 API 在 C++17 下完整可用。
- `svdpi` 后端需要能加载 DPI 动态库的仿真器；本仓库使用 VCS。

## 添加依赖

shuttle 及其依赖都发布在 [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。先添加一次仓库，可以全局添加，也可以写进项目：

```console
$ xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
-- 或者写进 xmake.lua
add_repositories("eda https://github.com:kpskp77/xmake-repo.git")
```

然后声明 shuttle 依赖。`backend` 配置决定链接哪个内核，同时自动带入对应的包：

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })  -- 或 backend = "systemc"

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi：仿真器用 -sv_lib 加载
    add_files("src/*.cpp")
    add_packages("shuttle")
```

## 编译 SystemVerilog 一侧

这个包只安装头文件和 C++ 库；`sv/shuttle/shuttle_pkg.sv` 随 shuttle 源码树提供，不在包里。编译顺序如下：

1. `weave_pkg.sv`（来自 weave 源码树）
2. `simlog_pkg.sv`（来自 simlog 源码树）
3. `sv/shuttle/shuttle_pkg.sv`
4. 你的 testbench

之后 `import shuttle_pkg::*;`，就可以在 SV 里构造 publisher 和 subscriber。编译选项要加 `-timescale=1ps/1ps`：`weave_pkg` 和 `simlog_pkg` 都不带 `timescale`，而 VCS 不允许后面再出现带 `timescale` 的模块。

SV 消息类必须和 C++ 结构体逐字段对应：字段相同、顺序相同、`type_tag` 相同，打包用 `{>>{...}}`。反射宏会把 `type_tag` 登记到 SV 类型标签注册表，publisher、mailbox、requester 和 subscriber 入口因此都从类上解析类型标签，两边不会漂移。两边对应的写法见[常见任务](recipes.md#跨语言边界)。

## 在仿真器里运行

`libweave`、`libsimlog` 和 `libspdlog` 都是动态库，所以加载 `libshuttle.so` 的进程（包括 `simv`）必须能找到它们。用 `xmake run` 启动时，包目录会自动进入搜索路径；也可以自己设置加载路径。不要把库复制到 `simv` 旁边。

## 验证本仓库

```bash
just example-sc    # systemc 后端，本地运行；最后一行 "WEAVE TEST PASSED"
just example-vcs   # svdpi 后端，真实 VCS；以 "SHUTTLE DEMO PASSED" 判过
just example-all   # 两个后端都运行示例
just test-all      # 两个后端的完整测试套件
```

没有 VCS 的机器上，`tests/run-eda.sh` 会打印 `[svdpi-test] skipped` 并返回 0。这时 `just example-vcs` 和 `just test-vcs` 只做编译，编译通过就算过。

## C++ 标准

构建只用 `set_languages("c++17")` 这一个语言开关；公开头文件按 C++17 编译，不需要 C++20 特性。`include/shuttle/detail/interface.hpp` 随包安装，只供公开模板使用，不是用户入口。库和用户代码始终用同一套头文件编译，不承诺跨版本的二进制兼容。

## 接下来

- [概念](concepts.md)：执行模型，以及后文统一使用的术语。
- [常见任务](recipes.md)：第一帧、等待、请求/应答、mailbox、trigger、撤销。
- [API 参考](api/index.md)：C++ 与 SV 共用的行为，两边写法并列。

# 后端

后端负责把 Shuttle 接到仿真环境的外部订阅者通道。它实现 `src/backend/backend.hpp` 里的端口：七个函数加 `FrameScope`。broker 与后端之间的边界就只有这个端口。目标选择、串行链、投递策略、等待、撤销和终态记账都由 broker 决定。后端只把选中的帧送到外部回调，再向 broker 报告两件它自己看不到的事：目标在投递前已经退订，以及当前帧是否已被撤销。

仓库提供两个实现。`svdpi` 带外部订阅者通道，回调进入 SystemVerilog；`systemc` 没有外部订阅者通道，纯 C++ 行为在两个实现下一致，投递入口只是契约占位。`svdpi` 背后的 DPI 符号、SV 包、载荷传输、作用域修正和注册表都属于它的私有实现。它们不是后端接口，不能进入 `backend.hpp`，也不能让另一个后端看见。

## 端口契约

| 入口 | 契约 |
| --- | --- |
| `available()` | 当前构建有没有外部（SV）订阅者通道。 |
| `dispatch(...)` | `serial` / `ordered` / `unordered` 的 blocking 投递，在任务上下文调用：为选中的帧运行外部回调。`handle` 是注册时由后端分配的数字；broker 保存它，再原样传回，不解释它。meta 字段逐项转发，两种语言看到的 `Meta` 相同。 |
| `dispatch_nb(...)` | `publish_now` 的投递，在发布者进程上下文调用；不能进入阻塞点。 |
| `revoke(...)` | 对仍在途的外部投递运行清理钩子。broker 从撤销方进程同步调用，调用方是撤销方，不是被取消的那次投递；它不能阻塞，也要接受目标已经离开投递的情况。成功返回 0；非 0 返回状态由 broker 记成一条 `Failure`，目标按 `failed` 结算。 |
| `note_retired_delivery()` / `take_retired_delivery()` | 在途退订通道：dispatch 发现目标已经退订时置位；broker 在调用结束后收取，把这次投递记成 retired。 |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | broker 在 `dispatch` / `dispatch_nb` 外安装当前帧的撤销标志，后端用 `frame_revoked()` 读取。作用域按投递任务（`weave::current_task()`）分槽，不按进程分：停住的投递以乱序恢复，每个任务必须读到自己的帧。同一任务内可以嵌套，返回后恢复外层。SV 应答路径读取它，用来扣下应答；它从不结算目标，结算由 broker 自己的槽位负责。 |

仿真时间不在契约里。broker 直接读 `weave::now()`，所以任何后端对“现在几点”的答案都相同。路由、类型匹配、链、`publish_now` 策略、等待、撤销决策和完成计数也一样：后端只看到一次选定的外部投递，看不到它背后的策略。

## 两个实现

|  | svdpi | systemc |
| --- | --- | --- |
| 外部通道 | 有，经 DPI 回调 SV | 无 |
| `available()` | `true` | `false` |
| `dispatch` / `dispatch_nb` / `revoke` | 由 `bridge.cpp` 实现，转发进 SV 包 | 抛 `std::logic_error` |
| 退订反馈 | SV 注册表报告投递前已移除的目标 | `take_retired_delivery()` 恒为 false；`note_retired_delivery()` 是空操作 |
| `FrameScope` / `frame_revoked()` | 对当前投递任务有效 | `frame_revoked()` 恒为 false；构造和析构都是空操作 |

`src/backend/svdpi/` 里只有 `bridge.cpp` 实现端口。`facade.cpp` 编排 broker 侧的外部调用，`dpi.cpp` 提供 DPI-C 接口，`svdpi_internal.hpp` 放目录私有声明，SV 那一半在 `sv/shuttle/shuttle_pkg.sv`。载荷如何跨语言传递、作用域如何修正、整数句柄如何映射到 SV 对象，都由这个目录自己决定。以后带外部通道的新后端可以换一套完全不同的传输方式，broker 和 `backend.hpp` 都不受影响。

`src/backend/systemc/bridge.cpp` 只提供契约占位。`dispatch`、`dispatch_nb` 和 `revoke` 抛 `std::logic_error`：配置正确时不会走到这里，而缺少定义只会拖到链接期才暴露。systemc 构建既不编 svdpi 目录，也不编 `sv/shuttle/shuttle_pkg.sv`。发布、订阅、等待和计数在两种构建下完全一致，因为这些路径属于 broker，不由后端决定。

## 构建时选择后端

`xmake.lua` 的 `backend` 选项默认 `svdpi`，另一个值是 `systemc`。它只选中一个目录：`src/backend/<backend>/**.cpp`。核心源码另行枚举，任何规则都不会把两个后端编进同一个库。没有 `SHUTTLE_BACKEND_*` 宏，后端翻译单元里也没有条件编译；两个后端目录互不 include，也看不到对方的符号。`weave` 和 `simlog` 按同一个 `backend` 配置以共享库引入，shuttle 和依赖库始终使用同一个仿真后端。

新后端就是一个实现端口的新目录。只要它还能通过该端口提供投递，`backend.hpp` 里的契约就不用改；具体步骤见[新增后端](contributing/backends.md)。

## 句柄与边界状态

带外部通道的后端不传对象引用，只传整数。每个整数由一边分配，另一边原样带回：

| 句柄 | 分配方 | 保存方 | 带回方式 |
| --- | --- | --- | --- |
| 订阅句柄 | 后端在注册时分配 | broker 的 `Subscriber::handle`，不透明 | `dispatch` / `revoke` 的 `handle` 实参 |
| `pub_id` | broker 在发布时分配 | 外部发布对象 | 发布、等待和查询入口 |

跨边界实现里的进程级状态可以继续用普通全局变量。这条理由对所有后端都成立：单活跃进程契约保证同一时刻只有一个仿真进程能执行 C++ 记账代码，因此不需要锁，也不需要 `thread_local`。链所有权和自我等待诊断属于 broker 层，记在[架构](architecture.md)里，不在本文展开。

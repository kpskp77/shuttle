# 外部语言接口

Shuttle 是一个 C++ broker。它没有自己的仿真后端：仿真内核的时间、任务和事件都来自 weave，shuttle 只通过 weave 的公开 API 使用这些能力。因此 weave 在 `svdpi` 和 `systemc` 两个仿真后端之间切换时，shuttle 的代码和接口都不变。

另一个方向需要 shuttle 自己处理：其他语言要发布、订阅，并且接收 broker 回调。Shuttle 把这段边界称为**外部语言接口**。当前交付的是 DPI 上的 SystemVerilog 接口；以后接入 Python 之类的语言，增加的是另一种外部语言接口，不是另一种后端。多个接口可以同时编进同一个库，并在同一次运行里生效：broker 给每个外部订阅者保存它所属语言的操作表，所以 SV 发布的帧能送到 Python 订阅者，Python 发布的帧也能送到 SV 订阅者，路由规则与其他订阅者相同。接口实现 `src/xlang/xlang.hpp` 里的 `detail::xlang::Language` 表，其中有 `dispatch`、`dispatch_nb` 和 `revoke` 三个入口；另外还有一组所有语言共用的 `FrameScope` / `frame_revoked()`，核心在 `src/xlang/xlang.cpp` 实现这组接口。目标选择、串行链、投递策略、等待、撤销和终态记账都由 broker 决定。接口负责把选中的帧送到外部回调，并向 broker 回报两件它看不到的事：目标在投递前已经退订，以及当前帧是否已被撤销。

外部调用的 broker 侧编排也只有一份：公开 API 里没有对应入口的部分——字节帧发布、外部订阅生命期、按 `pub_id` 查询、完成跟踪和撤销——放在 `src/xlang/broker_facade.hpp/.cpp`，不属于任何语言目录。已有公开入口的操作（批量等待、静止等待、批量撤销）由适配层直接经 `<shuttle/publication.hpp>` 调用。语言目录只保留共享 facade 与自身 FFI 之间的翻译：类型转换、句柄与注册表、载荷传输、作用域修正和错误通道。各语言私有的实现留在自己的目录：DPI 符号、SV 包、载荷传输、作用域修正以及 `src/xlang/sv/` 背后的 SV 注册表，都不属于端口。它们不能进入 `xlang.hpp`，也不能被其他语言目录看见。

## 端口契约

| 入口 | 契约 |
| --- | --- |
| `Language::dispatch(...)` | `serial` / `ordered` / `unordered` 的 blocking 投递，在任务上下文调用：为选中的帧运行外部回调。`handle` 是注册时由接口分配的数字；broker 保存它，再原样传回，不解释它。meta 字段逐项转发，各语言看到的 `Meta` 相同。接口发现目标已经退订并丢掉本次投递时返回 `true`；broker 把这次投递记成 retired。 |
| `Language::dispatch_nb(...)` | `publish_now` 的投递，在发布者进程上下文调用；不能进入阻塞点。目标已经退订时同样返回 `true`。 |
| `Language::revoke(...)` | 对仍在途的投递运行清理钩子。broker 从撤销方进程同步调用，调用方是撤销方，不是被取消的那次投递。它不能阻塞，也要接受目标已经离开投递的情况。成功返回 0；非 0 返回状态由 broker 记成一条 `Failure`，目标按 `failed` 结算。 |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | broker 在 `dispatch` / `dispatch_nb` 外安装当前帧的撤销标志，接口通过 `frame_revoked()` 读取。核心按投递任务（`weave::current_task()`）分槽，不按进程分：停住的投递会乱序恢复，每个任务必须读到自己的帧。同一任务内可以嵌套，返回后恢复外层。SV 应答路径读取它，用它扣下应答；它从不结算目标，目标由 broker 自己的槽位结算。 |

仿真时间不在契约里。broker 直接读 `weave::now()`，所以任何接口（以及任何仿真后端）对“现在几点”的答案都相同。路由、类型匹配、链、`publish_now` 策略、等待、撤销决策和完成计数也一样：接口只看到一次选定的外部投递，看不到它背后的策略。

## SV 实现

`src/xlang/xlang.cpp` 是端口的共享核心，实现所有语言共用的 `FrameScope` 和 `frame_revoked()`；`src/xlang/broker_facade.cpp` 是所有外部调用共用的 broker 侧 facade。`src/xlang/sv/` 只保留 SV 的翻译层：`bridge.cpp` 定义 SV 的 `Language` 表并通过 DPI 转发进 SV 包，`dpi.cpp` 提供 DPI-C 接口和 SV 错误通道，`sv_internal.hpp` 放目录私有声明和 SV 帧拉取通道，SV 那一半在 `sv/shuttle/shuttle_pkg.sv`。载荷如何跨语言传递、作用域如何修正、整数句柄如何映射到 SV 对象，都由这个目录自己决定。以后新增语言沿用共享 facade，只在自己目录实现传输、桥接和 FFI，broker 和 `xlang.hpp` 都不受影响。

只有构建选中某个外部语言接口时，它才参与编译。没有选中任何接口的构建（包括所有 `backend=systemc` 构建）不编译接口源文件，shuttle 也不为它引入语言包依赖；共享端口 `xlang.cpp` 和共享 facade `broker_facade.cpp` 始终参与编译，而程序只能走到自己注册过订阅者的语言表。

## 一次运行里的多个语言

broker 在每个外部 `Subscriber` 上保存指向所属 `Language` 表的指针。投递时读取这张表并调用对应入口；路由、快照、链和计数都与语言无关。注册时语言表随句柄一起传入，所以新增语言不需要中央注册表或构建开关：它的桥接层通过共享 facade 注册外部订阅者，facade 再把语言表交给 `Broker::register_sub`。

跨外部语言接口不传对象引用，只传整数。每个整数由一边分配，另一边原样带回：

| 句柄 | 分配方 | 保存方 | 带回方式 |
| --- | --- | --- | --- |
| 订阅句柄 | 语言表在注册时分配 | broker 的 `Subscriber::handle`，与语言表一起作键，不透明 | 该表的 `dispatch` / `revoke` 的 `handle` 实参 |
| `pub_id` | broker 在发布时分配 | 外部发布对象 | 发布、等待和查询入口 |

订阅句柄按语言分配，所以 broker 的外部订阅表用 `(语言表, handle)` 作键，两种语言不会撞号。`pub_id` 由 broker 分配，在各语言之间唯一。

边界实现里的进程级状态可以继续用普通全局变量。单活跃进程契约保证同一时刻只有一个仿真进程在执行 C++ 记账代码，因此不需要锁，也不需要 `thread_local`。链所有权和自我等待诊断属于 broker 层，记在[架构](architecture.md)里，不在本文展开。

## 构建选择

`xmake.lua` 有两个构建选项。`backend`（`svdpi` 或 `systemc`，默认 `svdpi`）选择 weave 的仿真后端，并原样传给 `weave` 和 `simlog` 包，所以 shuttle 和依赖库始终共用同一个仿真后端。`xlang` 选择编进库的外部语言接口：`auto`（默认）在 `backend=svdpi` 时启用 `sv`，`none` 不启用任何接口，逗号分隔的列表（当前只有 `sv`）启用列出的接口。`backend=systemc` 没有仿真器，因此不论 `xlang` 怎么设都不编外部接口，构建也不需要 `svdpi` 包。未启用的接口不向 shuttle 加入源文件，也不增加包依赖；`backend=svdpi` 且启用 `sv` 时，`src/xlang/sv/*.cpp` 才参与编译，并引入 `svdpi` 包。没有 `SHUTTLE_BACKEND_*` 宏，语言目录内部没有条件编译，各语言目录也不 include 彼此，也看不到彼此的私有符号。

现成的 recipe 同时传入两个选项：`just` 里面向本地 SystemC 运行的 recipe 用 `--backend=systemc --xlang=none`，面向仿真器的 recipe 用 `--backend=svdpi --xlang=sv`。

新外部语言就是一个实现端口的新目录，具体步骤见[新增外部语言](contributing/xlang.md)。

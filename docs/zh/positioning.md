# 定位

shuttle 是一个跑在单个仿真进程里的类型化 pub-sub broker。一帧发给哪些匹配的订阅者、按什么顺序、走哪个入口、每个目标得到什么结果，都由它决定。C++、SystemVerilog 和跨 DPI 边界用的也是同一套规则。它不是通用消息总线，也不是 RPC 框架。

并发模型沿用 [weave](https://github.com/kpskp77/weave)：仿真进程是协程，任一时刻只有一个进程在 CPU 上运行，而且只在显式的 weave 内阻塞点挂起。shuttle 不另设时钟、调度器和线程，也不加锁。

## 提供什么

- **两种语言共用一个 broker。** C++ 和 SystemVerilog 的发布者、订阅者共享 topic、类型标签、顺序和计数器。`svdpi` 后端负责把帧送过边界；`systemc` 后端是同一个 broker，只是没有外部订阅者通道。
- **每次投递都有结果。** 每帧的每个目标都会落到一个终态。`subscriber_count()`、`finished()` 和 `failures()` 直接回答发生了什么，不用猜。
- **回调能力由注册决定。** blocking 入口可以消耗仿真时间，nonblocking 入口不行。发布方式只负责调度，从不替调用者挑入口。
- **优先组合现有原语。** mailbox 是订阅者加队列，requester 是两个 topic 加关联 id，SV 自定义触发条件是按需进入的一次等待。它们都不增加新的投递路径。

## 不提供什么

- 基础模型里不做 RPC 配对。请求/应答是组合出来的语法糖，请求 topic 和应答 topic 只是约定，broker 并不认识它们。
- 跨机器通信、持久化和回放。
- UVM 适配层。
- 普通订阅的背压。`SubOptions::max_pending` 和 `OverflowPolicy` 只有 `Mailbox` 遵守。
- 自己的时钟。仿真时间取自 weave 的 `weave::now()`；也刻意不设 `shuttle::now_fs()` 这类转发包装。

## 已知限制

- SV 侧的错误行不回传 C++。这是协议造成的：要严格传回错误，就得扩展 `dispatch` 的返回值。
- 跨语言载荷只能传值，覆盖声明字段的一个子集，编码里没有 variant、指针、引用或句柄。对象图只能靠内部对象 id 过界，不能直接当载荷。
- `TopicInfo::deferred` 按 topic 累计，`Publication::deferred()` 按帧计数。同一个名字用在了两个粒度上。

## 写给大模型的设计哲学

shuttle 假设 LLM 熟悉 pub-sub 和 asyncio 式调度，但不了解 EDA 仿真语义。框架要把仿真特有的部分摆到明面上，并且做成可计数的：哪些回调能消耗仿真时间，只有一个 CPU 时“投递顺序”究竟能表达什么。

由此得到三条通用规则：

- 入口能力、队列和 topic 约定能组合出需求时，不要再造第二种通信机制。
- 不要留下计数器里看不见的终态。
- 不要给纯头文件组件加 broker 状态。

过去每违反一次，就会多出一个影子系统：一张并行事件表、一种后端专属终态、一份重复的时钟实现。最后都得删掉。

# 后端与 DPI 边界

本文属按面拆分的第三层：讲 shuttle 的两个仿真后端（svdpi、systemc）与 C++ ↔
SystemVerilog DPI 边界，回答两个问题——这条边界为什么是现在这个样子，以及究竟有什么东西
穿过了它。读者是要做集成、移植或评审后端代码的人。本文就是 DPI 边界的权威定义：下面的
import/export 表、协议常量与字节布局本身就是定义。改动必须满足的约束在 [AGENTS.md](../AGENTS.md)
（见 "Guarantees" 与 "Pitfalls in this environment (already hit)"），定位与首次使用在
[README.md](../README.md)，broker 内部——投递调度、终态记账、入口选择——在
[architecture.md](architecture.md)。

## 后端选择 = 换目录，不是宏

`xmake.lua` 用目录枚举选择后端，除此之外什么都没有：

- `backend` 选项（默认 `svdpi`，另一个可选值只有 `systemc`）恰好选中一个目录：
  `add_files("src/*.cpp")` + `add_files("src/broker/*.cpp")` +
  `add_files("src/backend/<backend>/**.cpp")`。核心与后端分开枚举，保证任何递归规则都
  不会把两个后端编译进同一个库。
- 没有 `SHUTTLE_BACKEND_*` 宏，后端翻译单元外面没有 `#if`：两个后端目录互不 include，
  也看不到对方的符号。换后端 = 换目录，所以契约的每个条目都得在编译进来的那个目录里
  有定义（见 "Adding a backend"）。
- `weave` 依赖按 `configs = { shared = true, backend = get_config("backend") }`
  引入，shuttle 与 weave 永远按同一后端构建。下限是 weave 0.1.0——从早先 1.x 线改号而来的
  第一个发布版本，代码没有改动，`weave::fatal` 就是它带的，自我等待诊断经它上报。svdpi
  另需 `svdpi` 包，systemc 另需 `systemc` 包（均为 shared）。
- 每次构建编译什么：`src/*.cpp`（publication、subscription、introspection、
  exception、trigger——后端无关翻译单元）加 `src/broker/*.cpp`（路由、dispatch、
  model）加一个后端目录。svdpi 下该目录是 `facade.cpp` + `bridge.cpp` + `dpi.cpp`；
  systemc 下只有一个 `bridge.cpp`，`facade.cpp`、`dpi.cpp` 与
  `sv/shuttle_pkg.sv` 完全不参与构建。

用真实仿真器跑 svdpi 后端走 `tests/run-eda.sh`——唯一的 VCS 运行器。四个 phony xmake 目标
驱动它：`shuttle_examples_svdpi_vcs`、`shuttle_tests_svdpi_vcs`，以及致命路径的
`shuttle_tests_fatal_cpp_vcs` / `shuttle_tests_fatal_sv_vcs`。前两个把 SV 文件按位次传入（编译
顺序照参数顺序）并用 `SHUTTLE_PASS_MARKER` 指定通过标记，后两个改传 `--expect-fatal --expect
<文本>`；`SHUTTLE_SV_TB` 只是没传 SV 文件时的回退测试平台，`SHUTTLE_SV_PKG` 可换包，供兼容性
探针用。脚本经 `VCS_HOME`/`PATH` 定位 vcs，按 `simlog_pkg.sv` + `weave_pkg.sv` +
`shuttle_pkg.sv` + 测试平台文件的顺序编译，通过 `-sv_root`/`-sv_lib` 带载荷库运行 simv，凭输出
标记判通过，同时要求日志里没有 `Error-[` / `^Error` / `][error]` 三种行形；`PATH` 上没有 vcs 时
打印 `[svdpi-test] skipped` 并以 0 退出。simv
一律经 `xmake run` 启动，因为 xmake 准备好的运行时搜索路径让 simv 能找到
`libshuttle.so` → `libweave.so` 以及它们的 simlog/spdlog 依赖。

### 追踪埋点：这些行落在哪里

诊断契约——`shuttle.*` 的 logger 树、级别约定、`SIMLOG_LEVEL`——定义在
[architecture.md](architecture.md) 的诊断一章。留在这里的只有这些行的物理去向，以及 SV 那一半
的代价。

svdpi 下禁用 `printf` 的硬性理由在宿主进程上：仿真器只收自己输出流里的内容写进 `simv -l`，DPI
库自己的 `printf` 到不了那里，而 simlog 的 svdpi sink 写的正是这个流。svdpi 构建的 sink 经仿真器
自己的输出例程打印（`simv -l sim.log`），systemc 构建的打 stdout。

SV 那一半比 C++ 多付一笔：SystemVerilog 没有变参函数，行的文本在调用点用 `$sformatf` 拼好，因此
即使级别把这一行滤掉，格式化照样发生。所以这些点只放在值得看的路径上，格式也保持短。给手写仿真器
命令行带来两条约束：

- `../simlog/sv/simlog_pkg.sv` 必须排在 `shuttle_pkg.sv` 之前（包要 import
  `simlog_pkg::simlog_logger`），与 `weave_pkg.sv` 同理——`tests/run-eda.sh` 三个都列了。
- 命令行要带 `-timescale=1ps/1ps`。`weave_pkg.sv` 与 `simlog_pkg.sv` 都没有 `timescale`，vcs 不允许
  带 `timescale` 的模块排在这样一个单元之后（`ITSFM`，"has `timescale but previous
  module(s)/package(s) do not"）。`-timescale` 只给没有该指令的单元补默认值，测试平台自己的
  指令不动。

## svdpi 后端

svdpi 后端是唯一带外部订阅者通道的构建，由四块关注点严格分离的代码组成：

| 文件 | 职责 |
| --- | --- |
| `src/backend/svdpi/dpi.cpp` | DPI-C 面：`shuttle_c_*` import（仿真器调用）与 SV export 原型。只做 DPI 类型翻译与错误上报；无 broker 状态。 |
| `src/backend/svdpi/facade.cpp` | 外部门面：`ext_*`（字节帧发布、外部订阅者注册）与 `pub_*`（按 `pub_id` 的查询/等待）。只做 broker 编排；不认识 DPI。 |
| `src/backend/svdpi/bridge.cpp` | `detail::backend` 实现：`available` / `dispatch` / `dispatch_nb` / `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`，以及 `FrameScope` 与帧拉取通道。 |
| `src/backend/svdpi/svdpi_internal.hpp` | 目录私有头：`SvScopeGuard`、`FrameContext`、`g_frame`、协议常量、`ext_*`/`pub_*` 声明。 |
| `sv/shuttle_pkg.sv` | SV 侧包：DPI import/export 声明、常量、订阅注册表与用户 API（`shuttle_publisher`、`shuttle_requester`、`shuttle_call`、`shuttle_responder`、`shuttle_responder_nb`、`shuttle_cleanup_responder`、`shuttle_serve`、`shuttle_subscription`、`shuttle_publication`、`shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class` 宏（各写一个持 vif 的接口包装对象，它的 `after(n)` 返回生成的 `_<CLASS>_trigger_`——一个带次数的 `shuttle_trigger` 子类）、`shuttle_mailbox` / `shuttle_mailbox_item`、`shuttle_ref_publisher` / `shuttle_ref_mailbox` / `shuttle_ref_mailbox_item` / `shuttle_ref_subscription` / `shuttle_ref_sink` / `shuttle_ref_sink_nb` / `shuttle_ref_cleanup_sink` / `shuttle_ref_msg` / `shuttle_ref_codec`）。 |

声明与定义按"谁调用谁"切开：SV 调进 `dpi.cpp`，后者再调 `facade.cpp` 的
`shuttle::detail::*` 函数；broker 经 `src/backend/backend.hpp` 的七入口契约调用 `bridge.cpp`；
`bridge.cpp` 通过 `sv/shuttle_pkg.sv` 声明的 `shuttle_sv_*` export 回调 SV。

### 载荷的两种过界方式：SV→C++ 拷贝，C++→SV 反向拉取

两个方向刻意用不对称的机制：

| 方向 | 入口 | 载荷怎么过界 |
| --- | --- | --- |
| SV → C++ | `shuttle_c_publish_now_` / `_serial` / `_concurrent`（import function） | `byte payload[]` open array；C++ 经 `svGetArrayPtr` 一次 `memcpy` 拷进 `std::vector<std::byte>`（dpi.cpp 的 `read_payload`），布局非规范时退回 `svGetArrElemPtr1` 逐元素。 |
| C++ → SV | `shuttle_sv_dispatch_`（export task）/ `shuttle_sv_dispatch_nb_`（export function） | 不走实参。C++ 调 export 前把帧字节流停放在进程级全局 `g_frame`（经 RAII 的 `FrameContext`）；SV 在 export 函数体内用 `shuttle_c_frame_len_()`（分配这么多字节）+ `shuttle_c_frame_payload_(b)`（填进去）反向拉取——每帧一次 DPI 调用，C++ 侧一次 `memcpy` 拷完。 |

反向拉取是 VCS 2018.09 逼出来的：它的 `svdpi.h` 没有 `svCreateArray`，C++ 构造不了
open array 按值传递；把载荷做实参还会把生命期绑在调用方的栈帧上。所以拉取用的
数组归 SV 所有：`shuttle_c_frame_payload_` 接收 SV 刚分配好的 `byte payload[]`，经
`svGetArrayPtr` 写入（一次 `memcpy`）；模拟器报告布局不连续时退回 `svGetArrElemPtr1`
逐元素写——两种情况都控制在同一次过界之内。这个不加保护的全局之所以安全，
只有一个理由：[AGENTS.md](../AGENTS.md) 的单活跃进程契约（"Guarantees" 第一条）
——export 函数体执行期间没有别的仿真进程能执行 C++ 侧代码，所以拉取途中没有任何东
西能覆盖 `g_frame`。`FrameContext` 是保存/恢复栈（持有旧指针、析构时恢复），这正是嵌
套派发——一个订阅者同步发布给另一个 SV 订阅者——安全的机制。

`shuttle_frame_bytes_` 经 `output byte b[]` 参数返回字节而不是作为函数返回值，是因为
VCS 不接受把非合并数组当函数返回类型。`frame_len` / `frame_payload` 是 svdpi 专属入
口：它们声明在 `svdpi_internal.hpp` 而非 `backend/backend.hpp`，只有 export 函数体
内的代码够得到它们。

### DPI 面

Import——由 libshuttle.so 提供（dpi.cpp），SV 侧调用（`shuttle_pkg.sv`）。全部是
`context` import。

| 符号 | 类别 | 签名 | 用途 |
| --- | --- | --- | --- |
| `shuttle_c_publish_now_` | function | `(string topic, string type_tag, byte payload[], int now_policy, int unsigned corr_id = 0) → int` | 同步发布；返回本帧的 `pub_id`（>0）或失败时的 0（见 `shuttle_c_last_error_`）。返回时 nonblocking 部分已完成。 |
| `shuttle_c_publish_serial_` | function | `(string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg, string trig_name, int unsigned corr_id = 0) → int` | 后台发布，走该 topic 的串行链；返回 `pub_id` 或 0。 |
| `shuttle_c_publish_concurrent_` | function | 同 `_serial` | 后台发布，每订阅者一个任务；返回 `pub_id` 或 0。 |
| `shuttle_c_wait_pub_` | task | `(int pub_id, longint timeout_fs, output int status)` | 挂起调用它的 SV 进程直到该发布完成、到期、被取消或失败；`status` 是 `SHUTTLE_WAIT_*` 码。`timeout_fs <= 0` 表示无限等。`SHUTTLE_WAIT_CANCELLED` 不是失败：它表示调用方正在处理的那帧被撤销了，该入口会把取消重挂到调用任务上，于是 SV 回调余下部分在它下一个 C++ 侧等待点被中断。 |
| `shuttle_c_pub_done_` | function | `(int pub_id) → int` | 发布到达终态时非零。 |
| `shuttle_c_pub_stat_` | function | `(int pub_id, int kind) → int` | 发布计数查询；`kind` 0–5 = target / finished / skipped-by-policy / deferred / retired / revoked；未知 `pub_id` 返回 −1。 |
| `shuttle_c_pub_revoke_` | function | `(int pub_id) → int` | 请求撤销这次发布：1 = 接受，0 = 已终态或已在撤销中，−1 = 未知 `pub_id`。不阻塞：跑清理钩子、取消正在跑的投递、结算永远不会启动的目标，然后返回；完成仍由 `shuttle_c_wait_pub_` / `done()` 负责。 |
| `shuttle_c_pub_revoking_` | function | `(int pub_id) → int` | 这次发布是否接受过撤销（锁存，与结果计数无关）。 |
| `shuttle_c_revoke_topic_` | function | `(string pattern) → int` | 撤销所有在途发布中 `topic_name` 具体名匹配该 NATS 模式的帧；返回本次新推进到撤销中的帧数（第二次调用返回 0）。 |
| `shuttle_c_revoke_all_` | function | `() → int` | 对每一帧在途发布做同一件事。 |
| `shuttle_c_wait_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | 等待调用时在途、主题名匹配该 NATS 模式的帧。`timeout_fs <= 0` 表示一直等，`status` 是 `SHUTTLE_WAIT_*` 码。快照在第一次挂起前取好，之后发布的帧不在等待范围；被撤销的帧仍算完成。在投递中调用、且当前帧主题命中该模式时，是致命错误。 |
| `shuttle_c_wait_all_` | task | `(longint timeout_fs, output int status)` | 等待同一张快照里的全部在途帧；状态码和致命规则与上一条相同。在任何投递回调里，快照都包含正在投递的帧，所以这个调用总是致命的。 |
| `shuttle_c_quiesce_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | 等到在途帧里不再有主题名匹配该 NATS 模式的帧。它不是只取一次快照：每一轮重新读取在途集合，所以下一轮也会检查任务挂起期间发布的帧。`timeout_fs <= 0` 表示一直等；否则截止时仍有匹配帧在途，返回 `SHUTTLE_WAIT_TIMEOUT`。在投递中调用、且当前帧主题命中该模式时，是致命错误。 |
| `shuttle_c_quiesce_all_` | task | `(longint timeout_fs, output int status)` | 等待所有在途帧；其他行为与上一条相同。在任何投递回调里，当前帧总是在途，所以这个调用总是致命的。 |
| `shuttle_c_subscribe_with_cleanup_` | function | `(string topic, string type_tag, int sv_sid) → int` | 登记一个外部 blocking 订阅者，其 sink 同时实现 `shuttle_cleanup_sink`；能力隐含为 blocking（只有 blocking 入口能带钩子，理由见 `docs/architecture.md` 的"撤销是帧在途时做的决定，不是一条新的投递路径"）。成功返回 0。 |
| `shuttle_c_pub_error_` | function | `(int pub_id) → string` | 首个失败订阅者的错误信息（空 = 无失败）。 |
| `shuttle_c_sub_retired_` | function | `(int sv_sid)` | SV 注册表在派发时命中已退订目标后回呼；让 C++ 把这次投递记为 retired 而非 delivered。 |
| `shuttle_c_frame_revoked_` | function | `() → int` | 正在投递给 SV 的这一帧是否已被撤销（0 = 否，不在任何投递里调用也是 0）。responder adapter 在 handler 返回后读它，据此不发布一个已经无人等待的回执。它不是结算通道：目标的终态来自 `Broker::revoke_pub` 接受撤销时记下的槽位。 |
| `shuttle_c_subscribe_` | function | `(string topic, int caps, string type_tag, int sv_sid) → int` | 注册外部订阅者；`caps` 为 1（`SHUTTLE_CAP_BLOCKING`）或 2（`SHUTTLE_CAP_NONBLOCKING`）；`sv_sid` 是 SV 注册表 id，不透明存储、派发时原样带回。成功返回 0。 |
| `shuttle_c_unsubscribe_` | function | `(int sv_sid)` | 按句柄删除外部订阅者。 |
| `shuttle_c_set_retained_` | function | `(string topic, bit retained)` | 开关某 topic 的 retained 锁存器。 |
| `shuttle_c_take_corr_id_` | function | `() → int` | 从 `shuttle::Requester` 用的那个计数器里取下一个请求/响应关联 id，绝不返回 0。留在 C++ 侧，SV 请求者与 C++ 请求者才不会在同一响应 topic 上给两个调用发出同一个 id。 |
| `shuttle_c_last_error_` | function | `() → string` | 本进程最近的错误信息（每个以返回码报错的入口的错误通道）。 |
| `shuttle_c_frame_len_` | function | `() → int` | 帧拉取协议：停放在 `g_frame` 的帧的字节长度。 |
| `shuttle_c_frame_payload_` | function | `(output byte payload[])` | 帧拉取协议：把停放中的帧拷进 SV 侧刚分配的数组（句柄连续时一次 `memcpy`，否则退回逐元素访问）。 |

Export——由 `shuttle_pkg.sv` 提供，C++ broker 回调（原型在 bridge.cpp）：

| 符号 | 类别 | 签名 | 用途 |
| --- | --- | --- | --- |
| `shuttle_sv_dispatch_` | task | `(int sub_id, string topic_name, string type_tag, longint topic_seq, longint stamp, int unsigned corr_id)` | 投递的 blocking 入口：跑在后台仿真进程里，可消耗仿真时间。经帧拉取协议取载荷，再经 `shuttle_registry_` 分发到订阅者的 `shuttle_sink::invoke`。 |
| `shuttle_sv_dispatch_nb_` | function | 同参数 | nonblocking 入口：跑在发布者进程上下文，必须零延迟，落到 `shuttle_sink_nb::invoke_nb`。 |
| `shuttle_sv_revoke_` | function | 同参数 | 被撤销投递的清理钩子：由撤销方进程（永远不是被取消方）的 C++ 调用，落到 `shuttle_cleanup_sink::cleanup`，携带的正是回调收到的那一帧。是 function 不是 task：钩子不许消耗时间。 |
| `shuttle_sv_trigger_wait_` | task | `(int trig_id, output int status)` | 等一个 SV 侧触发条件（`SHUTTLE_TRIG_SV`）：C++ 从该帧的投递 task 调用，export 在 SV 注册表里查 id 并在该进程里跑 `shuttle_trigger::wait_release()`。`status` = 1 表示帧创建之后这个 id 被释放了（该帧记一次 `<trigger>` 失败），所以这个入口是带输出参数的 task，而不是异常通道。 |

meta 字段作为独立 DPI 实参过界、不打包成字节，所以 C++ 日志与 SV `$display` 可以直接
按 `(topic_name, topic_seq)` 对齐。

### 协议常量与帧元信息

数值本身就是协议的一部分：SV 把它们拼成 `localparam`，C++ 用 `code_of(...)` 对同样的
数字比较（作用在 C++ 枚举上），两侧因此不会漂移。

| 族 | 常量 |
| --- | --- |
| 订阅入口（`shuttle_c_subscribe_` 的 `caps`） | `SHUTTLE_CAP_BLOCKING = 1`、`SHUTTLE_CAP_NONBLOCKING = 2`——一次注册恰好是其一；其余值拒绝。 |
| 类型标签（`type_tag`） | 两个方向都必填。`"*"` 是通配，只在订阅侧接受，落成内部的空 filter；`""` 处处拒绝，发布侧连 `"*"` 也拒绝。SV 接口允许省略该实参时默认取 `$typename(T)`。 |
| `publish_now` 策略（`now_policy`） | `SHUTTLE_NOW_REJECT = 0`、`SHUTTLE_NOW_SKIP = 1`、`SHUTTLE_NOW_DEFER = 2`（默认：其余值回落到 defer）。 |
| 触发种类（`trig_kind`） | `SHUTTLE_TRIG_NONE = 0`、`SHUTTLE_TRIG_DELAY = 1`（`trig_arg` = 飞秒）、`SHUTTLE_TRIG_PUB = 2`（`trig_arg` = 另一个 `pub_id`）、`SHUTTLE_TRIG_EDGE = 3`（`trig_name` = `weave_edge` 名，`trig_arg` = 等待几次触发，0 表示一次——只有 `after_edge` 用它）、`SHUTTLE_TRIG_SV = 4`（`trig_arg` = SV 侧触发对象的注册表 id，在它第一次发布时分配，`trig_name` 为空——条件本身就是 SV 里的对象，等待也在 SV 里跑，见《SV 侧触发条件》）。 |
| 等待状态（`shuttle_c_wait_pub_` 的 `status`） | `SHUTTLE_WAIT_OK = 0`、`SHUTTLE_WAIT_TIMEOUT = 1`、`SHUTTLE_WAIT_FAILED = 2`（订阅者失败或内部错误）、`SHUTTLE_WAIT_CANCELLED = 3`（该帧被撤销、等待被取消，不是失败）。 |
| 邮箱溢出 | `SHUTTLE_OVERFLOW_DROP_OLDEST = 0`、`SHUTTLE_OVERFLOW_DROP_NEWEST = 1`（SV 侧没有 `block`/`reject`）。 |
| 发布生命期（`pub_state`） | 0 = running、1 = done、2 = done with failures；−1 = 未知 `pub_id`（`kUnknownPub`）。 |
| 发布计数（`shuttle_c_pub_stat_`） | 0 = target、1 = finished、2 = skipped-by-policy、3 = deferred、4 = retired、5 = revoked。 |

帧 meta（`shuttle::Meta` / `shuttle_meta`）两侧逻辑内容同为五字段：`topic_name`、
`type_tag`、`topic_seq`、`corr_id`、`stamp`。只有 `corr_id` 由发布方写入（0 = 非关
联交换）；其余由 broker 填，`stamp` 来自 `weave::now()` 而非后端。C++ 侧该字段
是 `weave::time_point`，交界处转成 SV 用 `longint` 拼写的飞秒计数。

### 载荷字节布局

由 `include/shuttle/codec.hpp` 定义，`shuttle_pkg.sv` 头部注释中的 SV 消息类约定与之
镜像：

- 字段按声明序编码——无字段名、无填充、无对齐；嵌套 struct 递归展开。
- 整数与浮点为大端（浮点取 IEEE-754 位模式）；枚举按其底层整数类型编码，所以 SV 基类
  型必须同宽。
- `std::string` 与 `std::vector<T>` 带 32 位大端长度前缀、其后按序排元素；
  `std::array` 无前缀。
- SV 打包必须用流式操作符 `{>>{...}}`：声明序、每字段高位字节在前——恰是 C++
  `Writer` 的布局。`{<<{...}}` 会把整个比特流反转，永不兼容。字符串字段按
  `{>>{32'(s.len()), s}}` 流式传输，以匹配长度前缀。

解码对每个整数做边界检查（`Reader::take` 抛 `DecodeError`），带长度前缀的解码器在分配
前先把声明长度与剩余字节数核对，坏长度触发不了巨额预分配。

### 只有我们自己的包级 export 才需要作用域修正

VCS 2018.09 上实测：SV 进程调用过返回 `string` 的 import（如 `shuttle_c_last_error_`）
之后，同一进程再调用包级 export 会报 `Error-[DPI-DXFNF]`——import 调用改了当前
`svScope`，导致 export 不可见。`SvScopeGuard`（`svdpi_internal.hpp`）因此在每次调用
我们自己的 export 前切到按包名缓存的作用域（`scope_for`，单条目，单活跃进程契约下无
需加锁），退出时恢复调用方作用域。

推论：

- `dispatch`、`dispatch_nb`、`revoke` 与 `wait_sv_trigger`（bridge.cpp）在 export 调用外面套
  `SvScopeGuard`——凡是要回调进 SV 的入口都带上它，于是不管 broker 当时处在哪个作用域，
  export 都在 `shuttle_pkg` 里解析。
- 发布 import 可能间接驱动 weave（建任务、挂起），却不需要自己做作用域切换：weave 的
  DPI 后端在每个自己的 import 外面套了作用域守卫，所以无论调用方碰巧处在哪个作用域，它的 export 都能
  解析。shuttle 因此从不直接调用 weave 的 export，也从不为 `weave_pkg` 切作用域；早年
  的 `WeaveScopeGuard` / `SHUTTLE_WEAVE_SV_PACKAGE` 方案已删，正因为从 dpi.cpp import
  weave 的 export 会绕过 weave 自己的守卫，把 shuttle 重新耦合到 weave 的包布局上。
- 从不调 export 的条目不需要守卫：`shuttle_c_set_retained_`、`shuttle_c_take_corr_id_`
  与只读查询
  （`shuttle_c_pub_done_` / `_pub_stat` / `_pub_error`，以及帧拉取那两个函数——它们只运
  行在已经套好守卫的 export 函数体内）。
- 包名本身可用 `-DSHUTTLE_SV_PACKAGE=` 覆盖；只有 shuttle 自己的包需要它。

### publish_now 的同步段只能触碰 nonblocking 入口

DPI 禁止在 import **function** 调用链里运行 export **task**
（`Error-[DPI-INCDIC]`）。发布 import 是 function，所以 `publish_now` 同步段只能调用
本身是 function 的入口——nonblocking 的那些（`shuttle_sv_dispatch_nb_`）。这是结构性
强制、不是投递时的参数：`dispatch_now` 在同步循环之前按每个注册的能力把目标集分组，
blocking 入口的目标根本进不了同步段。`defer` 策略下这些目标稍后从后台 weave 任务里
到达 `shuttle_sv_dispatch_`，那时 import 调用链已不存在；`skip` 下只计数不投递；
`reject` 下 broker 在建任何状态之前就拒掉该帧。同一个约束也是 `shuttle_sv_dispatch_nb_` 必须
是 function 的原因：编译器在 SV 侧强制零延迟。

### SV 注册表把静态 export 名变成整数句柄派发

DPI export 名是静态的——不可能"每个订阅者一个 export 函数"——所以 SV 侧持有一个注
册表，C++ 侧只持有整数：

- `shuttle_registry_` 把一个整数 id（`sv_sid`，从 1 向上分配）映射到回调对象，存在两
  个关联数组之一：`sinks_`（实现 `shuttle_sink` 的对象，blocking 入口）与
  `sinks_nb_`（实现 `shuttle_sink_nb` 的对象，nonblocking 入口）。一个对象可以同时实
  现两个接口，但只有注册两次两个入口才都活——一次注册 = 一个入口，与 C++ 同规则。
  `shuttle_serve` 只注册其中一个入口，由调用哪个工厂（`::blocking`、`::with_cleanup`
  还是 `::nonblocking`）决定。它经由三个小 adapter 拿到它们：`shuttle_serve_sink_`
  （持 `shuttle_responder`，其 `task respond(..., output TResp resp)` 可以挂起）、
  `shuttle_serve_cleanup_sink_`（同上再加 `shuttle_cleanup_responder` 的 `cleanup`，
  经 `shuttle_subscribe_with_cleanup` 登记，于是 id 也进 `sinks_cleanup_`）与
  `shuttle_serve_sink_nb_`（持 `shuttle_responder_nb`，普通
  `function TResp respond_nb`），于是用户 handler 的形态决定入口，而注册表根本不需要
  认识 responder。
- `sv_sid` 的所有权在 SV 侧：注册表分配它、作为 `shuttle_c_subscribe_` 的不透明
  `handle` 传给 C++，派发时 C++ 原样带回。两侧都不维护映射。`pub_id` 正好反过来：
  C++ 在发布时分配，SV 存进 `shuttle_publication`。
- 派发是两跳：export（`shuttle_sv_dispatch_` / `_nb`）拉取载荷并组装 `shuttle_meta`，
  然后 `shuttle_registry_::dispatch_` / `dispatch_nb_` 按 id 路由到 `invoke` / `invoke_nb`。
- 在途退订：`shuttle_registry_::remove_` 删掉 sink 并置 `retired_[id]`。之后到达的派发
  在 SV 侧静默丢弃——不是错误——但会调 `shuttle_c_sub_retired_`，让 C++ 把这次投递记
  为 retired（真实终态）而非幻影 delivered。从未登记过的 id 仍然在 `shuttle.sub` 上写一行
  `error`，真正的缺陷不会因此隐身。
- 带清理钩子的登记是第三个独立数组：`shuttle_cleanup_sink extends shuttle_sink`，
  `shuttle_subscribe_with_cleanup` 把对象同时放进 `sinks_` 与 `sinks_cleanup_`。不把它并进
  `shuttle_sink` 是刻意的——清理钩子是注册的属性，不是每个订阅者的属性，往 `shuttle_sink`
  上加一个 `cleanup` 会逼所有既有 sink 实现一个它们永远用不上的空方法。这个数组标记的不是
  "可撤销"——每个目标都可撤销——而是这帧被撤销时清理跑在哪里。
  `shuttle_sv_revoke_` 按 id 路由到 `dispatch_cleanup_`：订阅者已经离开的 id 静默（没有东西在
  跑），从未按那种方式登记的 id 写 `error`（broker 与注册表不一致）。
- 撤销不能像对 C++ 协程那样推进 SV 进程：C++ broker 正停在 export 调用里，没有续体可以恢复。
  但它借框架自己掌握的等待点仍然进得去：`shuttle_c_wait_pub_` 的挂起是一次带中止腿的 weave
  `Event` 等待，取消投递单元就取消这次等待，该入口回答 `SHUTTLE_WAIT_CANCELLED`（见
  *wait_done 借一次叶子 weave 等待挂住普通 SV 进程*）。卡在 weave 看不见的地方——普通
  `#delay`、等一个 SV event——的回调中断不了，撤销只能等它返回。
  两种情况下终态都由 broker 判，不由 sink 报：钩子（`revoke`）告诉回调*为了什么*停，
  `Broker::revoke_pub` 在它跑钩子的那些槽位上记下“撤销被接受时目标正 active”，
  `deliver` 返回后据此把目标记成 `revoked`——可中断与不可中断两种回调结果一样；
  `FrameScope` 发布的标志只供 responder adapter 丢掉回调可能还是算出来的回执。SV 的 API 里
  没有任何声明终态的入口。
- SV 侧的 error 行永不传回 C++：SV 代码调通了一个 import，它就按成功返回。需要严格错误
  通道的接口必须显式返回（这就是为什么 `shuttle_c_subscribe_` 与发布 import 用返回码
  应答，也是为什么 `shuttle_publisher::publish_now` 失败时保持静默而 `publish_serial` /
  `publish_concurrent` 立即写日志——即发即弃的异步接口没有更晚的时机可以报错）。

### wait_done 借一次叶子 weave 等待挂住普通 SV 进程

`shuttle_publication::wait_done()` 要把一个普通 `initial`/`always` 进程停住直到发布完成，
机制完全是 weave 的公开 C++ API：

1. `shuttle_c_wait_pub_` 先问 `pub_state(pub_id)`；已终态的发布不挂起直接回答。
2. `pub_check_self_blocked(pub_id)` 在任何挂起之前运行：交付链上排着自己发布的帧，
   这个等待永远等不到完成，所以这里经 `weave::fatal` 结束仿真——诊断与等待图进仿真
   器日志，wait 不再返回（改成异常只会被人 catch 掉，把挂死变成静默挂死）。
3. 否则注册一个 `pub_on_complete` 钩子来 set 一个私有 `weave::Event`，并让调用进程
   在 `Event::wait()` 上挂起——weave 允许不带任务身份的叶子等待，而这正是一个普通
   SV 进程的身份。
4. 正的 `timeout_fs` 就给同一次叶子等待加上期限（`Event::wait(weave::duration)`）：
   期限到而事件未 set 时 weave 回答 `false`，事件已 set 时回答 `true`——没有要另起的
   期限任务，也没有谁输谁被取消，先前已 set、或同一 tick 内 set 的标志不会被漏掉。
5. 等待的回答映射成 `SHUTTLE_WAIT_*` 状态：`false` = 期限已到（`TIMEOUT`），否则
   `done_with_failures` = `FAILED`（订阅者失败文本来自 `shuttle_c_pub_error_`，内部错误
   来自 `shuttle_c_last_error_()`）。
6. 这次事件等待也是撤销打进 SV 的入口：调用方本身是 weave 任务时（投递里跑的 SV 回调
   就是），`Event::wait()` 会挂上中止腿，取消投递单元就取消了这次等待。该入口抓住这个
   `CancelledError`，把取消重挂到调用任务上——SV 回调抓不到 C++ 异常，重挂才是让回调
   余下部分在它下一个 C++ 侧等待点被中断的手段——并回答 `SHUTTLE_WAIT_CANCELLED`。

完成钩子存在是因为 `pub_complete` 先跑 `on_complete` 钩子再 set done 事件，所以醒来
的等待方永远看不到"已完成但 SV 进程尚未收到信号"的中间态。门面里另一条
`pub_wait`（内部供 `SHUTTLE_TRIG_PUB` 触发器使用，不作为 DPI import 暴露）改为在
weave 任务上下文内经 `done_ev` / `wait_pub_timed` 应答。

### SV 侧的等待与时间都走 weave，单位是飞秒

`shuttle_pkg` 不读仿真时钟。绝对时间是 `weave_sv_now_fs()`，时长用 `weave_ns` / `weave_us` /
`weave_ms` / `weave_s` / `weave_ps` / `weave_fs` 构造，于是边界两侧都数飞秒——正是
`Meta::stamp` 一直在用的单位，也是 `shuttle_c_wait_pub_` 的 `timeout_fs` 一直在收的单位。
`time` 实参做不到这件事：它跨作用域时只是一个裸的 tick 数，按**调用方**的 timeunit 解释，
所以 `timeunit 1ns` 的 testbench 传 `1_000_000` 给这个 `timeunit 1ps` 的包，要的是一毫秒，
截止时间那一刻起两个单位就混在一起算了。因此所有会被移来的界——`shuttle_mailbox::recv`、
`shuttle_ref_mailbox::recv`、`shuttle_call::recv` / `wait_for` / `wait_all`——都是
`longint timeout_fs`，0 表示一直等；SV 代码里的 `#delay` 仍然带自己的单位后缀。

三个唤醒载体（邮箱队列、引用邮箱队列、一次 call 的回复槽）都是 `weave_pulse`，即
`weave::Pulse` 在 SV 侧公开的那一半：投递侧 `fire()`，等待侧 `wait_pulse()` 或
`wait_pulse_for(fs, hit)`。它不闩锁——没有等待者的 fire 直接消失——而这正是这三种设计要的：
状态是队列本身，或 call 的 `cancelled_` 标志，等待循环每次被唤醒后重查一次，截止时间拿
`weave_sv_now_fs()` 比。所以 `hit` 回答的是"等待提前结束"，不是"来了一帧"：一次 push 和截止
可能落在同一个时间槽，旧的 status 标志分不出这两者。

`close()` 与 `cancel()` 直接 close 掉 pulse。`weave_pulse::close()` 从不挂起——它释放此刻挂着的
等待者，当场销毁 id，或者把 id 交给最后离开的那个等待者——所以这两个动词仍然是不阻塞的函数
（`cancel()` 还会从 `revoke()` 里被调用），event 随它唤醒的那份状态一起归还，不必拖到运行结束。
投递侧保留自己的动词：close 之后到的 push 或回复照样进队列，因为已经 close 的 pulse 上 `fire()`
是空操作，状态在队列里而不是在 event 上。

### SV 侧触发条件

`SHUTTLE_TRIG_SV` 是唯一一种“条件由用户在 SV 里写”的种类：发布路径
（`shuttle_trig_scalars_`）把对象的注册表 id 写进 `trig_arg`（`build_trigger` 把它变成调用
`wait_sv_trigger(id)` 的 lambda——一个
`SvScopeGuard` 加 export `shuttle_sv_trigger_wait_`，仅此而已），触发对象、释放闩锁、`fire()`
全都在 SV 里，过界的只有一个整数。

接口边沿就是这一种，把边沿当作条件。`*_watch_class` 宏写两个类：一个持 vif、带 `after(n)` 造
触发器的接口包装对象，和它返回的触发器——一个是 `shuttle_trigger` 子类，在构造函数里注册自己
（`kind_ = SHUTTLE_TRIG_SV`，`arg_ = id_of_`）、持有次数，用
`repeat (count_) @(posedge vif_.clk)` 重载 `wait_ready()`。次数是 `after(n)` 的参数，不是类型参数、
也不落在 `shuttle_trigger` 上：一个包装对象服务所有次数，每次调用都是一个新触发器，有自己的粘滞
标志和 `fire()`。边沿这一族没有共享基类——它能替每个宏省下的两行（注册、repeat）不值得多出一个
用户永远不会写的公开类型：生成的类直接写自己的条件。帧与帧之间什么都不跑：
边沿由需要它的那个帧在自己的投递进程里等，因此没有产生者进程，也没有逐沿 DPI。代价就是下面的
取消边界，而且是真的：被撤销的帧当刻结算、永不投递，但那次停住的等待要等边沿（或一次 `fire()`）
到来才结束。`after_edge(weave_edge)` 保留 `Edge::wait()`，因此保留可取消的等待——内置边沿种类留在
C++ 路径上，就是为了这一点。

### VCS 2018.09 约束

- `small`、`edge`、`bind` 都是保留字（Verilog-AMS 关键字），不能作标识符；
  `shuttle_trigger` 因此把字段命名为 `edge_name_`，报错位置常指向相邻 token。`release` 也是保留
  字，所以 SV 侧 `shuttle_trigger` 的生命周期动词叫 `drop()`。
- 类里的方法不能重载——第二个 `after_edge` 报
  `Error-[IPD] Identifier previously declared as Function`，所以边沿这一族用包装对象上的工厂
  方法（`w.after(n)`），而不是给静态工厂加重载。
- 类只有在它的声明被读到之后才是类型：把它写在引用它的方法下面报
  `Error-[SE] Syntax error ... Token 'X_trigger' not recognized as a type`。所以边沿宏先写
  `_<CLASS>_trigger_`、再写包装对象，并且第二个名字用 token 粘贴（`` `` ``，LRM-2001）而不是嵌套
  类——嵌套类不是每个这个年份的工具都接受。
- 包里的类引用接口类型的前提是接口先于包编译；满足这一点后 `virtual IF` 成员在包里可用
  （已验证）。`*_watch_class` 的包装对象能在包或 agent 里用、不必退回 module 作用域的
  `always`，靠的就是这条。
- 参数表里直接写 `new(...)` 解析不了——`f(new("x"))` 报
  `Error-[SE] Syntax error ... token is '('`；先分配再传句柄
  （`weave_edge e = new("clk");`）。触发示例因此都用具名局部量，不写
  `after_edge(new("clk"))`。
- 这个年份的 `svdpi.h` 没有 `svCreateArray`——正是它逼出了反向拉取载荷协议；VCS 还拒
  绝把非合并数组当函数返回类型（故有 `output byte b[]`），也不允许 package 里的
  local function（故 `shuttle_register_` 是带内部标记名字的包函数）。
- 包内 export 在 VCS 上可用（已验证）；若目标仿真器拒绝它们，两条 export 移进一个
  module——协议不变。
- docker shim 的 vcs 容器会吞掉 simv 的 stderr：调试用 `$display` 或写进仓库 `build/`
  下的日志，不要盯着 stderr 看。
- 容器 identity-mount `~/workspace`，`/tmp` 对仿真器不可见；探针与运行目录（如
  `svdpi_work_*`）放在仓库内，`tests/run-eda.sh` 已安排好。
- docker shim 经 xmake 准备好的环境解析共享库；手工拼 `LD_LIBRARY_PATH` 跑 simv，或把
  `libweave`/`libsimlog`/`libspdlog` 拷/软链到 simv 旁边，只会弄坏解析。`xmake run`
  是受支持的入口。

## systemc 后端 = 没有外部订阅者通道的 broker

`src/backend/systemc/bridge.cpp` 把同样的七个 `detail::backend` 入口实现为一组契约
桩：

- `available()` 返回 `false`：该构建没有外部订阅者通道。
- `dispatch` / `dispatch_nb` / `revoke` 抛 `std::logic_error`——正确配置下不可达，但每
  个入口都必须有定义（换后端 = 换目录不换接口）：throw 能当场失败，缺定义却要拖到链接
  期才暴露。
- `note_retired_delivery()` 是空操作、`take_retired_delivery()` 恒 `false`：没有 SV
  注册表来报告在途退订。`frame_revoked()` 同样恒 `false`——这个构建里没有投递属于被撤销
  的帧。
- `FrameScope` 的构造与析构都是空操作：这里没有需要按帧丢弃的应答，因为这里根本
  不会产生应答。
- 仿真时间从不走后端，shuttle 也不持有自己的时钟：`Meta::stamp` 与所有超时算术直
  接读 `weave::now()`（systemc 下 weave 自己的端口读 `sc_time_stamp()`），所以任何后
  端对"现在几点"都不会有不同答案。

broker 不知道自己跑在哪个后端上：纯 C++ 用法在两个后端下完全一致。剩下的不对称只
在构建中可见——svdpi 目录（和 `shuttle_pkg.sv`）在 systemc 下不参与编译，外部订阅者
代码路径在那里完全不存在。

## 跨边界的句柄身份 = 两次单向分配

穿越 DPI 边界永远不交对象引用——只交整数，每个由一侧分配、另一侧原样带回：

| 句柄 | 分配方 | 持有方 | 经谁带回 |
| --- | --- | --- | --- |
| `sv_sid`（订阅者） | `shuttle_registry_::add_`（SV） | broker `Subscriber::handle`（不透明） | `shuttle_sv_dispatch_` / `shuttle_sv_dispatch_nb_` 第一个实参 |
| `pub_id`（发布） | 发布时的 broker（`PubState::id`） | `shuttle_publication::pub_id_`（SV） | 每次 `shuttle_c_pub_*` / `shuttle_c_wait_pub_` 调用 |

边界 C++ 侧唯一的真正进程级状态——`g_frame`、retired 投递标志、last-error 字符串——
作为普通全局是安全的，理由与拉取协议相同：单活跃进程契约保证任一时刻至多一个仿真
进程在 C++ 记账代码内，所以不需要锁也不需要 `thread_local`。链所有权与自等待诊断建立在这份
状态之上，但它们属于 broker 层，记在 architecture.md，不在此处。

## 加后端 = 实现七个条目

一个新后端就是一个新目录 `src/backend/<name>/`，其 `bridge.cpp` 提供
`src/backend/backend.hpp` 声明的七个条目：

| 条目 | 契约 |
| --- | --- |
| `available()` | 该构建是否有外部（SV）订阅者通道。 |
| `dispatch(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | `serial`/`concurrent` 的 blocking 投递，在 weave 任务上下文调用；`handle` 是订阅者注册时拿到的后端侧数字，不经解释透传；meta 字段原样转发，保证 `Meta` 在两种语言里一致。 |
| `dispatch_nb(...)` | `publish_now` 的投递，在发布者进程上下文调用；完全不许阻塞。 |
| `revoke(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | 给在途投递跑清理钩子（外部订阅者的撤销）。在撤销方进程调用，永不在被取消方；不许阻塞、不许消耗时间。 |
| `note_retired_delivery()` / `take_retired_delivery()` | 在途退订的反馈通道：后端在派发命中已退订目标时置标志；broker 在调用结束后收取，把该投递记为 retired。 |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | 撤销这个事实由 broker 发布，不由后端上报：`Broker::deliver` 在 `dispatch` / `dispatch_nb` 周围对着该帧的 `revoke_requested` 构造一个 `FrameScope`，后端通过 `frame_revoked()` 露出的就是它。作用域按投递任务（`weave::current_task()`）分槽，不是进程级的一个格子：同时挂起多个阻塞入口时，它们恢复的顺序既非后进先出也非先进先出，各任务读到的必须是自己那一帧的标志。同一任务内的作用域仍然嵌套，从回调里触发的投递返回后恢复外层。一个读者：SV responder adapter（扣下回执）。它从不结算目标——结算来自 broker 自己的槽位，这才让能被打断和打不断的回调得到同一个结果。 |

加后端时 broker 和头文件都不动——除非新后端根本无法提供投递，那说明契约本身就
定错了。时间刻意不在契约里：仿真时间归 weave 所有，broker 直接读 `weave::now()`。

同样的目录切分适用于每一层：DPI-C 面、外部门面、`detail::backend` 实现与 SV 包源码
都留在后端自己的目录（或 `sv/`）里，永不进入 `backend.hpp` 或公开头文件。

### svdpi 是唯一带 FFI 的后端，而且永远不会有第二个

只有 svdpi 有要维护的外部函数接口：它是唯一有外部调用方的后端，所以 `dpi.cpp`（DPI
面）与 `facade.cpp`（外部门面与 FFI 错误通道）住在 svdpi 目录里，systemc 构建不编译
它们。代价是永久的不对称，这是有意接受的：svdpi 目录看得见 broker 内部
（`broker/broker.hpp`），因为 `facade.cpp` 必须编排 preflight、封套构造与目标集快
照；而 systemc 后端只经上面那个七入口的窄接口认识 broker。未来带外部订阅者的新后端会沿
用 svdpi 的安排——FFI 面住自己的目录——而 broker 看见的仍然只有那七入口契约。

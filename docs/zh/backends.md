# 后端与 DPI 边界

## 后端选择 = 换目录，不是宏

`xmake.lua` 用目录枚举选后端，除此之外什么都不做：

- `backend` 选项默认 `svdpi`，另一个可选值只有 `systemc`；它恰好选中一个目录：`add_files("src/*.cpp")` + `add_files("src/broker/*.cpp")` + `add_files("src/backend/<backend>/**.cpp")`。核心与后端分开枚举，任何递归规则都不会把两个后端编进同一个库。
- 没有 `SHUTTLE_BACKEND_*` 宏，后端翻译单元里也没有 `#if`。两个后端目录互不 include，也看不到对方的符号。换后端就是换目录，所以契约的每个条目都必须在编进来的那个目录里有定义（见 "Adding a backend"）。
- `weave` 依赖按 `configs = { shared = true, backend = get_config("backend") }` 引入，shuttle 与 weave 永远按同一后端构建。最低依赖 weave 0.1.0，这是第一个发布版本，由早先的 1.x 线改号而来，代码没有变化；`weave::fatal` 由它提供，自我等待诊断经它上报。svdpi 另需 `svdpi` 包，systemc 另需 `systemc` 包，二者都是 shared。
- 每次构建编译这些文件：`src/*.cpp`（publication、subscription、introspection、exception、trigger，均为后端无关翻译单元）、`src/broker/*.cpp`（路由、dispatch、model）以及一个后端目录。svdpi 目录是 `facade.cpp` + `bridge.cpp` + `dpi.cpp`；systemc 目录只有一个 `bridge.cpp`，`facade.cpp`、`dpi.cpp` 和 `sv/shuttle/shuttle_pkg.sv` 完全不参与构建。

用真实仿真器运行 svdpi 后端时，走 `tests/run-eda.sh`；这是唯一的 VCS 运行器。四个 phony xmake 目标驱动它：`shuttle_examples_svdpi_vcs`、`shuttle_tests_svdpi_vcs`，以及致命路径的 `shuttle_tests_fatal_cpp_vcs` / `shuttle_tests_fatal_sv_vcs`。前两个把 SV 文件按参数顺序传进去（编译顺序也是这个顺序），并用 `SHUTTLE_PASS_MARKER` 指定通过标记；后两个改传 `--expect-fatal --expect <文本>`。`SHUTTLE_SV_TB` 只是没传 SV 文件时的回退测试平台，`SHUTTLE_SV_PKG` 可以换包，供兼容性探针使用。脚本经 `VCS_HOME`/`PATH` 定位 vcs，按 `simlog_pkg.sv` + `weave_pkg.sv` + `sv/shuttle/shuttle_pkg.sv` + 测试平台文件的顺序编译，用 `-sv_root`/`-sv_lib` 带载荷库运行 simv，按输出标记判定通过，同时要求日志里没有 `Error-[` / `^Error` / `][error]` 三种行形。`PATH` 上没有 vcs 时，脚本打印 `[svdpi-test] skipped` 并以 0 退出。simv 一律经 `xmake run` 启动，因为 xmake 准备好的运行时搜索路径让 simv 能找到 `libshuttle.so` → `libweave.so` 以及它们的 simlog/spdlog 依赖。

### 追踪埋点：这些行输出到哪里

诊断契约——`shuttle.*` 的 logger 树、级别约定、`SIMLOG_LEVEL`——定义在 [architecture.md](architecture.md) 的诊断一章。这里只讲这些行的物理去向，以及 SV 那一半要付的代价。

svdpi 下不能用 `printf`，根本原因在宿主进程：仿真器只把自己输出流里的内容写进 `simv -l`，DPI 库自己的 `printf` 到不了那里，而 simlog 的 svdpi sink 写的正是这个流。svdpi 构建的 sink 经仿真器自己的输出例程打印（`simv -l sim.log`）；systemc 构建的打 stdout。

SV 侧比 C++ 多一层开销：SystemVerilog 没有变参函数，行的文本在调用点用 `$sformatf` 拼好，所以即使级别把这一行滤掉，格式化照样发生。因此这些埋点只放在值得看的路径上，格式也尽量短。给手写仿真器命令行带来两条约束：

- `../simlog/sv/simlog_pkg.sv` 必须排在 `sv/shuttle/shuttle_pkg.sv` 之前（包要 import `simlog_pkg::simlog_logger`），与 `weave_pkg.sv` 同理；`tests/run-eda.sh` 三个都列了。
- 命令行要带 `-timescale=1ps/1ps`。`weave_pkg.sv` 与 `simlog_pkg.sv` 都没有 `timescale`，vcs 不允许带 `timescale` 的模块排在这样一个单元之后（`ITSFM`，"has `timescale but previous module(s)/package(s) do not"）。`-timescale` 只给没有该指令的单元补默认值，测试平台自己的指令不动。

## svdpi 后端

svdpi 后端是唯一带外部订阅者通道的构建，由几块职责严格分离的代码组成：

| 文件 | 职责 |
| --- | --- |
| `src/backend/svdpi/dpi.cpp` | DPI-C 面：`shuttle_c_*` import（仿真器调用）与 SV export 原型。只做 DPI 类型翻译与错误上报；无 broker 状态。 |
| `src/backend/svdpi/facade.cpp` | 外部门面：`ext_*`（字节帧发布、外部订阅者注册）与 `pub_*`（按 `pub_id` 的查询/等待）。只做 broker 编排；不认识 DPI。 |
| `src/backend/svdpi/bridge.cpp` | `detail::backend` 实现：`available` / `dispatch` / `dispatch_nb` / `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`，以及 `FrameScope` 与帧拉取通道。 |
| `src/backend/svdpi/svdpi_internal.hpp` | 目录私有头：`SvScopeGuard`、`FrameContext`、`g_frame`、协议常量、`ext_*`/`pub_*` 声明。 |
| `sv/shuttle/shuttle_pkg.sv` | SV 侧包：DPI import/export 声明、常量、订阅注册表与用户 API（`shuttle_publisher`、`shuttle_requester`、`shuttle_request_handle`、`shuttle_subscription`、`shuttle_publication`、`shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class` 宏（各写一个持 vif 的接口包装对象，它的 `after(n)` 返回生成的 `_<CLASS>_trigger_`——一个带次数的 `shuttle_trigger` 子类）、`shuttle_mailbox #(T, C)` / `shuttle_mailbox_bytes` / `shuttle_mailbox_item #(T)`，以及反射宏与 `shuttle_codec_ref #(T)` 句柄编解码器。 |

声明与定义按“谁调用谁”切开：SV 调进 `dpi.cpp`，后者再调 `facade.cpp` 的 `shuttle::detail::*` 函数；broker 经 `src/backend/backend.hpp` 的七入口契约调用 `bridge.cpp`；`bridge.cpp` 经 `sv/shuttle/shuttle_pkg.sv` 声明的 `shuttle_sv_*` export 调回 SV。

### 载荷的两种过界方式：SV→C++ 拷贝，C++→SV 反向拉取

两个方向有意采用不对称的机制：

| 方向 | 入口 | 载荷怎么过界 |
| --- | --- | --- |
| SV → C++ | `shuttle_c_publish_now_` / `_serial` / `_ordered` / `_unordered`（import function） | `byte payload[]` open array；C++ 经 `svGetArrayPtr` 一次 `memcpy` 拷进 `std::vector<std::byte>`（dpi.cpp 的 `read_payload`），布局非规范时退回 `svGetArrElemPtr1` 逐元素。 |
| C++ → SV | `shuttle_sv_dispatch_`（export task）/ `shuttle_sv_dispatch_nb_`（export function） | 不走实参。C++ 调 export 前把帧字节流停放在进程级全局 `g_frame`（经 RAII 的 `FrameContext`）；SV 在 export 函数体内用 `shuttle_c_frame_len_()`（分配这么多字节）+ `shuttle_c_frame_payload_(b)`（填进去）反向拉取——每帧一次 DPI 调用，C++ 侧一次 `memcpy` 拷完。 |

反向拉取源于 VCS 2018.09 的限制：它的 `svdpi.h` 没有 `svCreateArray`，C++ 没法按值传 open array；把载荷直接作为实参还会让它的生命周期依赖调用方的栈帧。所以拉取用的数组归 SV 所有：`shuttle_c_frame_payload_` 接收 SV 刚分配好的 `byte payload[]`，经 `svGetArrayPtr` 写入（一次 `memcpy`）；模拟器报告布局不连续时退回 `svGetArrElemPtr1` 逐元素写。两种情况都限制在同一次跨边界调用内。这个无保护的全局变量之所以安全，理由只有一条：[AGENTS.md](https://github.com/kpskp77/shuttle/blob/main/AGENTS.md) 的单活跃进程契约（"Guarantees" 第一条）保证 export 函数体执行期间没有别的仿真进程能执行 C++ 侧代码，所以拉取途中没有任何东西能覆盖 `g_frame`。`FrameContext` 是保存/恢复栈（持有旧指针，析构时恢复），嵌套派发——一个订阅者同步发布给另一个 SV 订阅者——依靠它保证安全。

`shuttle_frame_bytes_` 经 `output byte b[]` 参数返回字节，而不是当函数返回值，因为 VCS 不接受把非合并数组当函数返回类型。`frame_len` / `frame_payload` 是 svdpi 专属入口：它们声明在 `svdpi_internal.hpp`，不在 `backend/backend.hpp`，只有 export 函数体内的代码才能访问它们。

### DPI 面

Import 由 libshuttle.so 提供（dpi.cpp），SV 侧调用（`sv/shuttle/shuttle_pkg.sv`）。全部是 `context` import。

| 符号 | 类别 | 签名 | 用途 |
| --- | --- | --- | --- |
| `shuttle_c_publish_now_` | function | `(string topic, string type_tag, byte payload[], int now_policy, int unsigned corr_id = 0) → int` | 同步发布；返回本帧的 `pub_id`（>0），失败时返回 0（见 `shuttle_c_last_error_`）。返回时 nonblocking 部分已完成。 |
| `shuttle_c_publish_serial_` | function | `(string topic, string type_tag, byte payload[], int trig_kind, longint trig_arg, string trig_name, int unsigned corr_id = 0) → int` | 后台发布，走该 topic 的串行链；返回 `pub_id` 或 0。 |
| `shuttle_c_publish_ordered_` | function | 同 `_serial` | 后台发布，每订阅者一个任务；返回 `pub_id` 或 0。 |
| `shuttle_c_publish_unordered_` | function | 同 `_serial` | 后台发布，每个目标一个独立任务，不挂链；返回 `pub_id` 或 0。 |
| `shuttle_c_declare_topic_` | function | `(string topic, string type_tag) → int` | 把具体 topic 绑定到类型标签，不发布帧；成功返回 0，失败返回 1（原因见 `shuttle_c_last_error_`）。`shuttle_publisher` 构造用它立即绑定；具体 topic 上的 SV 带类型订阅在 `shuttle_c_subscribe_` 里绑定。 |
| `shuttle_c_wait_pub_` | task | `(int pub_id, longint timeout_fs, output int status)` | 让调用它的 SV 进程停在阻塞点上，直到该发布完成、到期、被取消或失败；`status` 是 `SHUTTLE_WAIT_*` 码。`timeout_fs <= 0` 表示无限等。`SHUTTLE_WAIT_CANCELLED` 不是失败：它表示调用方正在处理的那帧被撤销了。该入口会把取消重挂到调用任务上，于是 SV 回调剩下的代码会在下一个 weave 内阻塞点被中断。 |
| `shuttle_c_pub_done_` | function | `(int pub_id) → int` | 发布到达终态时非零。 |
| `shuttle_c_pub_stat_` | function | `(int pub_id, int kind) → int` | 发布计数查询；`kind` 0–5 = target / finished / skipped-by-policy / deferred / retired / revoked；未知 `pub_id` 返回 −1。 |
| `shuttle_c_pub_revoke_` | function | `(int pub_id) → int` | 请求撤销这次发布：1 = 接受，0 = 已终态或已在撤销中，−1 = 未知 `pub_id`。不阻塞：执行清理钩子、取消正在运行的投递、结算永远不会启动的目标，然后返回；完成仍由 `shuttle_c_wait_pub_` / `done()` 负责。 |
| `shuttle_c_pub_revoking_` | function | `(int pub_id) → int` | 这次发布是否接受过撤销（锁存，与结果计数无关）。 |
| `shuttle_c_revoke_topic_` | function | `(string pattern) → int` | 撤销所有在途发布中 `topic_name` 具体名匹配该 NATS pattern 的帧；返回本次新推进到撤销中的帧数（第二次调用返回 0）。 |
| `shuttle_c_revoke_all_` | function | `() → int` | 对每一帧在途发布做同一件事。 |
| `shuttle_c_wait_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | 等待调用时在途且主题名匹配该 NATS pattern 的帧。`timeout_fs <= 0` 表示一直等，`status` 是 `SHUTTLE_WAIT_*` 码。快照在第一个阻塞点之前取好，之后发布的帧不在等待范围；被撤销的帧仍算完成。在投递中调用、且当前帧主题命中该 pattern 时，是致命错误。 |
| `shuttle_c_wait_all_` | task | `(longint timeout_fs, output int status)` | 等待同一张快照里的全部在途帧；状态码和致命规则与上一条相同。在任何投递回调里，快照都包含正在投递的帧，所以这个调用总是致命的。 |
| `shuttle_c_quiesce_topic_` | task | `(string pattern, longint timeout_fs, output int status)` | 等到在途帧里不再有主题名匹配该 NATS pattern 的帧。它不是只取一次快照：每一轮重新读取在途集合，所以下一轮也会检查任务停住期间发布的帧。`timeout_fs <= 0` 表示一直等；否则截止时仍有匹配帧在途，返回 `SHUTTLE_WAIT_TIMEOUT`。在投递中调用、且当前帧主题命中该 pattern 时，是致命错误。 |
| `shuttle_c_quiesce_all_` | task | `(longint timeout_fs, output int status)` | 等待所有在途帧；其他行为与上一条相同。在任何投递回调里，当前帧总是在途，所以这个调用总是致命的。 |
| `shuttle_c_subscribe_` | function | `(string pattern, int caps, string type_tag, int sv_sid, int has_cleanup) → int` | 注册外部订阅者；`caps` 为 1（`SHUTTLE_CAP_BLOCKING`）或 2（`SHUTTLE_CAP_NONBLOCKING`）；`has_cleanup` 非零时附带 `shuttle_sink_with_cleanup` 清理钩子，只允许与 blocking 入口搭配；`sv_sid` 是 SV 注册表 id，不透明存储，派发时原样带回。成功返回 0，失败返回 1（原因见 `shuttle_c_last_error_`）。 |
| `shuttle_c_pub_error_` | function | `(int pub_id) → string` | 首个失败订阅者的错误信息（空 = 无失败）。 |
| `shuttle_c_sub_retired_` | function | `(int sv_sid)` | SV 注册表在派发时命中已退订目标后回呼，让 C++ 把这次投递记为 retired 而非 delivered。 |
| `shuttle_c_frame_revoked_` | function | `() → int` | 正在投递给 SV 的这一帧是否已被撤销（0 = 否，不在任何投递里调用也是 0）。SV 的 `shuttle_publisher::reply` 在发布前读它，据此不发布一个已经无人等待的应答。它不是结算通道：目标的终态来自 `Broker::revoke_pub` 接受撤销时记下的槽位。 |
| `shuttle_c_unsubscribe_` | function | `(int sv_sid)` | 按句柄删除外部订阅者。 |
| `shuttle_c_sub_stat_` | function | `(int sv_sid, int kind) → int` | 订阅计数查询；`kind` 0–2 = received / dropped / revoked；未知 `sv_sid` 返回 −1。退订后仍可查询。 |
| `shuttle_c_take_corr_id_` | function | `() → int` | 从 `shuttle::Requester` 用的那个计数器里取下一个请求/应答关联 id，绝不返回 0。留在 C++ 侧，SV 请求方与 C++ 请求方才不会在同一应答 topic 上给两个请求发出同一个 id。 |
| `shuttle_c_last_error_` | function | `() → string` | 本进程最近的错误信息（所有用返回码报错的入口共用这个通道）。 |
| `shuttle_c_frame_len_` | function | `() → int` | 帧拉取协议：停放在 `g_frame` 的帧的字节长度。 |
| `shuttle_c_frame_payload_` | function | `(output byte payload[])` | 帧拉取协议：把停放中的帧拷进 SV 侧刚分配的数组（句柄连续时一次 `memcpy`，否则退回逐元素访问）。 |

Export 由 `sv/shuttle/shuttle_pkg.sv` 提供，C++ broker 回调（原型在 bridge.cpp）：

| 符号 | 类别 | 签名 | 用途 |
| --- | --- | --- | --- |
| `shuttle_sv_dispatch_` | task | `(int sub_id, string topic_name, string type_tag, longint topic_seq, longint stamp, int unsigned corr_id)` | 投递的 blocking 入口：在后台仿真进程里运行，可消耗仿真时间。先按帧拉取协议取回载荷，再交给 `shuttle_registry_` 分发到订阅者的 `shuttle_sink::shuttle_invoke`。 |
| `shuttle_sv_dispatch_nb_` | function | 同参数 | nonblocking 入口：在发布者进程上下文里运行，必须零延迟，再调用 `shuttle_sink_nb::shuttle_invoke_nb`。 |
| `shuttle_sv_revoke_` | function | 同参数 → `int` | 撤销某次投递时的清理钩子：由撤销方进程（永远不是被取消方）里的 C++ 代码调用它，再转到 `shuttle_sink_with_cleanup::shuttle_cleanup`，携带的正是回调收到的那一帧。它是 function 而不是 task：钩子不许消耗时间。成功返回 0，清理失败返回非 0。 |
| `shuttle_sv_trigger_wait_` | task | `(int trig_id, output int status)` | 等一个 SV 侧触发条件（`SHUTTLE_TRIG_SV`）：C++ 从该帧的投递 task 调用，export 在 SV 注册表里查 id，并在该进程里运行 `shuttle_trigger::wait_release()`。`status` = 1 表示帧创建之后这个 id 被释放了（该帧记一次 `<trigger>` 失败），因此这个入口做成带输出参数的 task，不走异常通道。 |

meta 字段以独立 DPI 实参跨边界，不打包成字节，所以 C++ 日志与 SV `$display` 可以直接按 `(topic_name, topic_seq)` 对齐。

### 协议常量与帧元信息

数值本身就是协议的一部分：SV 把它们拼成 `localparam`，C++ 用 `code_of(...)` 对同样的数字比较（作用在 C++ 枚举上），两侧因此不会漂移。

| 族 | 常量 |
| --- | --- |
| 订阅入口（`shuttle_c_subscribe_` 的 `caps`） | `SHUTTLE_CAP_BLOCKING = 1`、`SHUTTLE_CAP_NONBLOCKING = 2`——一次注册恰好是其一；其余值拒绝，`has_cleanup` 也只能与 blocking 入口搭配。 |
| 类型标签（`type_tag`） | 两个方向都必填。`"*"` 是通配，只在订阅侧接受，转成内部的空 filter；`""` 处处拒绝，发布侧连 `"*"` 也拒绝。SV 侧用户入口从值类型参数解析类型标签，经 `shuttle_type_tag #(T)::get()` 查表：`shuttle_publisher #(T, C)` 和 `shuttle_mailbox #(T, C)` 用 `T`，`shuttle_subscriber #(T)` 用 `T`，`shuttle_requester #(TReq, TResp, CReq, CResp)` 的请求用 `TReq`、应答订阅用 `TResp`；编解码器参数不影响标签。原始字节入口 `shuttle_subscribe_bytes*` 发送 `"*"`。 |
| `publish_now` 策略（`now_policy`） | `SHUTTLE_NOW_REJECT = 0`、`SHUTTLE_NOW_SKIP = 1`、`SHUTTLE_NOW_DEFER = 2`（默认：其余值按 defer 处理）。 |
| 触发种类（`trig_kind`） | `SHUTTLE_TRIG_NONE = 0`、`SHUTTLE_TRIG_DELAY = 1`（`trig_arg` = 飞秒）、`SHUTTLE_TRIG_EDGE = 2`（`trig_name` = `weave_edge` 名，`trig_arg` = 等待几次触发，0 表示一次——只有 `after_edge` 用它）、`SHUTTLE_TRIG_SV = 3`（`trig_arg` = SV 侧触发对象的注册表 id，在它第一次发布时分配，`trig_name` 为空——条件本身就是 SV 里的对象，等待也在 SV 里执行，见《SV 侧触发条件》）。 |
| 等待状态（`shuttle_c_wait_pub_` 的 `status`） | `SHUTTLE_WAIT_OK = 0`、`SHUTTLE_WAIT_TIMEOUT = 1`、`SHUTTLE_WAIT_FAILED = 2`（订阅者失败或内部错误）、`SHUTTLE_WAIT_CANCELLED = 3`（该帧被撤销、等待被取消，不是失败）。 |
| mailbox 溢出 | `SHUTTLE_OVERFLOW_DROP_OLDEST = 0`、`SHUTTLE_OVERFLOW_DROP_NEWEST = 1`（SV 侧没有 `reject`）。 |
| 发布生命期（`pub_state`） | 0 = running、1 = done、2 = done with failures；−1 = 未知 `pub_id`（`kUnknownPub`）。 |
| 发布计数（`shuttle_c_pub_stat_`） | 0 = target、1 = finished、2 = skipped-by-policy、3 = deferred、4 = retired、5 = revoked。 |
| 订阅计数（`shuttle_c_sub_stat_`） | 0 = received、1 = dropped、2 = revoked。 |

帧 meta（`shuttle::Meta` / `shuttle_meta`）两侧的逻辑内容同为五个字段：`topic_name`、`type_tag`、`topic_seq`、`corr_id`、`stamp`。只有 `corr_id` 由发布方写入（0 = 非关联交换）；其余由 broker 填，`stamp` 来自 `weave::now()`，不是后端。C++ 侧该字段是 `weave::time_point`，过界时转成 SV 的 `longint` 飞秒计数。

### 载荷字节布局

由 `include/shuttle/codec.hpp` 定义，`sv/shuttle/shuttle_pkg.sv` 头部注释中的 SV 消息类约定与之镜像：

- 字段按声明序编码：无字段名、无填充、无对齐；嵌套 struct 递归展开。
- 整数与浮点为大端（浮点取 IEEE-754 位模式）；枚举按其底层整数类型编码，所以 SV 基类型必须同宽。
- `std::string` 与 `std::vector<T>` 带 32 位大端长度前缀，其后按序排元素；`std::array` 无前缀。
- SV 打包必须用流式操作符 `{>>{...}}`：声明序、每字段高位字节在前，恰是 C++ `Writer` 的布局。`{<<{...}}` 会把整个比特流反转，永不兼容。字符串字段按 `{>>{32'(s.len()), s}}` 流式传输，以匹配长度前缀。

解码对每个整数做边界检查（`Reader::take` 抛 `DecodeError`）；带长度前缀的解码器在分配前先把声明长度与剩余字节数核对，坏长度触发不了巨额预分配。

### 只有我们自己的包级 export 才需要作用域修正

VCS 2018.09 上实测：SV 进程调用过返回 `string` 的 import（如 `shuttle_c_last_error_`）之后，同一进程再调用包级 export 会报 `Error-[DPI-DXFNF]`。原因是 import 调用改了当前 `svScope`，导致 export 不可见。`SvScopeGuard`（`svdpi_internal.hpp`）因此在每次调用我们自己的 export 前切到按包名缓存的作用域（`scope_for`，单条目，单活跃进程契约下无需加锁），退出时恢复调用方作用域。

推论：

- `dispatch`、`dispatch_nb`、`revoke` 与 `wait_sv_trigger`（bridge.cpp）在 export 调用外面套 `SvScopeGuard`。凡是要回调进 SV 的入口都带上它，于是不管 broker 当时处在哪个作用域，export 都在 `shuttle_pkg` 里解析。
- 发布 import 可能间接驱动 weave（建任务、进入阻塞点），却不需要自己做作用域切换：weave 的 DPI 后端在每个自己的 import 外面套了作用域守卫，所以无论调用方碰巧处在哪个作用域，它的 export 都能解析。shuttle 因此从不直接调用 weave 的 export，也从不为 `weave_pkg` 切作用域。当年删掉 `WeaveScopeGuard` / `SHUTTLE_WEAVE_SV_PACKAGE`，是因为从 dpi.cpp import weave 的 export 会绕过 weave 自己的守卫，让 shuttle 重新耦合到 weave 的包布局上。
- 从不调 export 的条目不需要守卫：`shuttle_c_take_corr_id_` 与只读查询（`shuttle_c_pub_done_` / `_pub_stat` / `_pub_error`、`shuttle_c_sub_stat_`，以及帧拉取那两个函数——它们只运行在已经套好守卫的 export 函数体内）。
- 包名本身可用 `-DSHUTTLE_SV_PACKAGE=` 覆盖；只有 shuttle 自己的包需要它。

### publish_now 的同步段只能触碰 nonblocking 入口

DPI 禁止在 import **function** 调用链里运行 export **task**（`Error-[DPI-INCDIC]`）。发布 import 是 function，所以 `publish_now` 同步段只能调用本身是 function 的入口——nonblocking 的那些（`shuttle_sv_dispatch_nb_`）。这是结构性强制，不是投递时的参数：`Broker::start_now` 在同步循环之前按每个注册的能力把目标集分组，blocking 入口的目标根本进不了同步段。`defer` 策略下这些目标稍后从后台 weave 任务里到达 `shuttle_sv_dispatch_`，那时 import 调用链已不存在；`skip` 下只计数不投递；`reject` 下 broker 在建任何状态之前就拒掉该帧。同一个约束也是 `shuttle_sv_dispatch_nb_` 必须是 function 的原因：编译器在 SV 侧强制零延迟。

### SV 注册表把静态 export 名变成整数句柄派发

DPI export 名是静态的，不可能给每个订阅者单独生成一个 export 函数。于是 SV 侧保存一张注册表，C++ 侧只拿整数：

- `shuttle_registry_` 用整数 id（`sv_sid`，从 1 向上分配）索引回调对象，对象放进两个关联数组之一：`sinks_` 存实现 `shuttle_sink` 的对象，对应 blocking 入口；`sinks_nb_` 存实现 `shuttle_sink_nb` 的对象，对应 nonblocking 入口。一个对象可以同时实现两个接口，但必须注册两次，两个入口才会都生效。一次注册只管一个入口，这条规则与 C++ 侧一致。入口由注册调用决定：`shuttle_subscriber #(T)::sub` 注册 `shuttle_sink`，`sub_nb` 注册 `shuttle_sink_nb`，`sub_with_cleanup` 注册 `shuttle_sink_with_cleanup`（同时记进 `sinks_cleanup_`）。原始字节入口 `shuttle_subscribe_bytes` / `_nb` / `_with_cleanup` 按同样的入口划分注册，没有类型过滤。应答方就是一个持有 `shuttle_publisher` 的普通 sink，在回调里调用 `reply` 应答；注册表没有针对应答方的适配器或注册分支。
- `sv_sid` 由 SV 侧分配：注册表把 id 当作不透明 `handle` 传给 `shuttle_c_subscribe_`，派发时 C++ 原样带回。注册表本身不维护反向映射；broker 另有一张 `Broker::external_subs`，按 `sv_sid` 保留外部订阅者状态，供 `shuttle_subscription` 查询计数器，退订后条目仍在。这张表和 `pubs` 一样只增不减。`pub_id` 的归属正好相反：C++ 在发布时分配，SV 把它存进 `shuttle_publication`。
- 派发分两步：export（`shuttle_sv_dispatch_` / `_nb`）先拉取载荷、组装 `shuttle_meta`，再由 `shuttle_registry_::dispatch_` / `dispatch_nb_` 按 id 路由到 `shuttle_invoke` / `shuttle_invoke_nb`。
- 在途退订：`shuttle_registry_::remove_` 删除 sink，同时置 `retired_[id]`。之后再到的派发在 SV 侧静默丢弃，不算错误，但会调用 `shuttle_c_sub_retired_`，让 C++ 把这次投递记为终态 retired，而不是并未发生的 delivered。如果 id 从未登记过，仍在 `shuttle.sub` 上写一行 `error`，避免掩盖真正的缺陷。
- 带清理钩子的登记放在第三个独立数组里：`shuttle_sink_with_cleanup extends shuttle_sink`，`shuttle_subscriber #(T)::sub_with_cleanup` 和 `shuttle_subscribe_bytes_with_cleanup` 把对象同时放进 `sinks_` 和 `sinks_cleanup_`。不把 `shuttle_cleanup` 并进 `shuttle_sink` 是有意的：清理钩子属于注册，不属于每个订阅者；在 `shuttle_sink` 上加 `shuttle_cleanup`，会迫使所有现有 sink 实现一个永远用不到的空方法。这个数组标记的不是“能否撤销”：撤销不取决于有没有清理钩子，数组只决定这帧撤销时清理代码从哪里进入。`shuttle_sv_revoke_` 按 id 路由到 `dispatch_cleanup_`：订阅者已退订的 id 静默处理，因为那里已经没有代码运行；从未按这种方式登记的 id 写 `error`，说明 broker 与注册表不一致。钩子成功或 id 已退订时，`dispatch_cleanup_` 返回 0；钩子失败或缺少清理入口时返回非 0。broker 把非 0 当作清理失败，为目标记一条 `Failure`。
- 撤销没法像对 C++ 协程那样推进 SV 进程：C++ broker 正停在 export 调用里，没有可恢复的续体。不过框架自己管理的阻塞点仍然可以打断：`shuttle_c_wait_pub_` 是同步类组合等待，借带取消通道的 `Event::wait()` 叶子等待停住；处于任务上下文时，取消投递单元会取消这次叶子等待，入口返回 `SHUTTLE_WAIT_CANCELLED`（见“wait_done 借无主等待停住普通 SV 进程”）。如果回调处于 weave 外阻塞，比如普通 `#delay` 或等一个 SV event，撤销打断不了它，只能等回调返回。两种情况下终态都由 broker 判定，不由 sink 上报：钩子（`revoke`）只告诉回调为什么停；`Broker::revoke_pub` 会在运行钩子的那些槽位上记下“撤销被接受时目标正在 active”，`deliver` 返回后据此把目标记成 `revoked`。可中断和不可中断的回调最后得到同一个结果。`FrameScope` 发布的标志只用于让 `shuttle_publisher::reply` 丢掉回调可能已经算出的应答。SV API 中没有任何声明终态的入口。
- SV 侧的 error 行不会传回 C++：SV 代码调用 import 成功，就按成功返回。需要严格错误通道的接口必须显式返回错误。`shuttle_c_subscribe_` 和发布 import 用返回码应答，原因就在这里；`shuttle_publisher::publish_now` 失败时保持静默，而 `publish_serial` / `publish_ordered` / `publish_unordered` 立即写日志，因为即发即弃的异步接口没有更晚的时机可以报错。

### wait_done 借无主等待停住普通 SV 进程

`shuttle_publication::wait_done()` 要把普通 `initial`/`always` 进程停住，直到发布完成。它只使用 weave 的公开 C++ API：

1. `shuttle_c_wait_pub_` 先查 `pub_state(pub_id)`；已经到终态的发布直接返回，不进入等待。
2. `pub_check_self_blocked(pub_id)` 在第一个阻塞点之前运行。投递链上排着自己发布的帧时，这个等待永远等不到完成，因此这里用 `weave::fatal` 结束仿真。自等待诊断和等待图会写进仿真器日志，wait 不再返回。若改成异常，只会被调用方 catch 掉，把挂死变成静默挂死。
3. 否则注册一个 `pub_on_complete` 钩子来 set 私有 `weave::Event`，再让调用进程停在 `Event::wait()` 这次叶子等待上。整个等待是同步类组合等待；普通 SV 进程没有任务上下文，weave 允许它以无主方式发起。
4. `timeout_fs` 为正时，给同一次叶子等待加上期限（`Event::wait(weave::duration)`）。期限到而事件未 set，weave 返回 `false`；事件已 set，返回 `true`。这里不需要另外起期限任务，也不存在谁输谁被取消的问题；先前已 set 或同一 tick 内 set 的标志都不会漏掉。
5. 等待结果映射成 `SHUTTLE_WAIT_*` 状态：返回 `false` 表示期限已到（`TIMEOUT`）；否则如果 `done_with_failures` 为真，就是 `FAILED`（订阅者失败文本取自 `shuttle_c_pub_error_`，内部错误取自 `shuttle_c_last_error_()`）。
6. 这次事件等待也是撤销进入 SV 的入口。调用方处在任务上下文时（投递中运行的 SV 回调就是），`Event::wait()` 会挂上取消通道，取消投递单元就取消这次等待。该入口捕获 `CancelledError`，再把取消重挂到调用任务上。SV 回调接不住 C++ 异常，只有重挂取消，回调剩下的代码才会在下一个 weave 内阻塞点被打断。入口随后返回 `SHUTTLE_WAIT_CANCELLED`。

完成钩子不能省，因为 `pub_complete` 先运行 `on_complete` 钩子，再 set done 事件。这样醒来的等待方永远看不到“已完成但 SV 进程还没收到信号”的中间状态。

### SV 侧的等待与时间都走 weave，单位是飞秒

`shuttle_pkg` 不读仿真器提供的时间。绝对时间来自 `weave_now()`，时长用 `weave_ns` / `weave_us` / `weave_ms` / `weave_s` / `weave_ps` / `weave_fs` 构造，于是边界两侧都按飞秒计数。`Meta::stamp` 一直使用这个单位，`shuttle_c_wait_pub_` 的 `timeout_fs` 也一直按它接收。用 `time` 实参做不到这一点：跨作用域时它只是一个裸 tick 数，按调用方的 timeunit 解释。`timeunit 1ns` 的 testbench 把 `1_000_000` 传给 `timeunit 1ps` 的包，本意是一毫秒；从截止时间那一刻起，两个单位就混在一起计算。所以所有跨边界传递的时限参数都改成 `longint timeout_fs`，0 表示一直等：`shuttle_mailbox #(T, C)::recv` / `shuttle_mailbox_bytes::recv`、`shuttle_request_handle::recv` / `wait_for`。SV 代码里的 `#delay` 仍然带自己的单位后缀。

两种唤醒机制（mailbox 队列、一个请求句柄的应答槽）都用 `weave_notify`，这是 weave 只在 SystemVerilog 侧提供的按对象通知，没有 C++ 绑定：投递侧调 `notify()`，等待侧调 `wait_notify()` 或 `wait_notify_for(fs, hit)`。通知不闩锁，没有等待者时 `notify()` 直接消失，状态保存在队列本身或句柄的 `closed_` 标志里；等待循环每次被唤醒都重新检查状态，并用 `weave_now()` 比较截止时间。所以 `hit` 只回答“等待提前结束”，不回答“来了一帧”：一次 push 和截止可能发生在同一个时间槽，旧的 status 标志分不出这两种情况。

`Mailbox::close()` 和 `RequestHandle::close()` 都通过 `weave_notify::close()` 关闭通知。`weave_notify::close()` 从不进入阻塞点：它释放此刻停在它上面的等待者，当场销毁 id，或者把 id 交给最后离开的等待者。因此两个 `close()` 都保持不阻塞函数的形式（`revoke()` 也会调用 `RequestHandle::close()`），event 随被唤醒的那份状态一起归还，不必拖到运行结束。投递侧保留自己的动词：close 之后到达的 push 或应答仍然进入队列，因为在已关闭的通知上调用 `notify()` 是空操作，状态保存在队列里，不在 event 上。

### SV 侧触发条件

`SHUTTLE_TRIG_SV` 是唯一一种条件由用户在 SV 里写的触发类型。发布路径（`shuttle_trig_scalars_`）把对象的注册表 id 写进 `trig_arg`；`build_trigger` 把它变成调用 `wait_sv_trigger(id)` 的 lambda，里面只有一个 `SvScopeGuard` 加 export `shuttle_sv_trigger_wait_`。触发对象、释放闩锁和 `fire()` 全在 SV 里，跨过边界的只有一个整数。

接口边沿也属于这一类，只是条件变成了边沿。`*_watch_class` 宏生成两个类：一个持有 vif、提供 `after(n)` 创建触发器的接口包装对象，以及它返回的触发器。触发器是 `shuttle_trigger` 子类，在构造函数里注册自己（`kind_ = SHUTTLE_TRIG_SV`，`arg_ = id_of_`），同时保存次数，并在 `wait_ready()` 里写 `repeat (count_) @(posedge vif_.clk)`。次数是 `after(n)` 的参数，不是类型参数，也不放在 `shuttle_trigger` 上：一个包装对象可以服务所有次数，每次调用生成一个独立触发器，各有自己的粘滞标志和 `fire()`。边沿这一族没有共享基类，因为基类只能替每个宏省下注册和 repeat 两行，代价是多出一个用户永远不会手写的公开类型。生成的类直接写自己的条件。帧与帧之间不运行任何东西：边沿由需要它的帧在自己的投递进程里等待，因此没有生产者进程，也没有逐边沿的 DPI 调用。代价就是下面这条取消边界，它确实存在：被撤销的帧立即结算、永不投递，但停在等待中的任务要等到边沿到来（或一次 `fire()`）才结束。`after_edge(weave_edge)` 保留 `Edge::wait()`，因而保留可取消的等待。内置边沿类型留在 C++ 路径上，就是为了这一点。

### VCS 2018.09 约束

- `small`、`edge`、`bind` 都是 Verilog-AMS 保留字，不能作标识符。`shuttle_trigger` 因此把字段命名为 `edge_name_`，报错位置通常指在相邻 token 上。`release` 也是保留字，所以 SV 侧 `shuttle_trigger` 的生命周期动词叫 `drop()`。
- 类里的方法不能重载。第二个 `after_edge` 会报 `Error-[IPD] Identifier previously declared as Function`，所以边沿这一族把工厂方法放在包装对象上（`w.after(n)`），不给静态工厂加重载。
- 类只有声明先被读到，之后才能当作类型使用。把它写在引用它的方法下面，会报 `Error-[SE] Syntax error ... Token 'X_trigger' not recognized as a type`。因此边沿宏先写 `_<CLASS>_trigger_`，再写包装对象，第二个名字用 token 粘贴（`` `` ``，LRM-2001）生成，而不是用嵌套类：那个年代的仿真器不一定都支持嵌套类。
- 包里的类可以引用接口类型，前提是接口先于包编译；满足这一点后，`virtual IF` 成员在包里可用（已验证）。`*_watch_class` 的包装对象能在包或 agent 里用，不必退回 module 作用域的 `always`，靠的就是这条。
- 参数表里不能直接写 `new(...)`。`f(new("x"))` 会报 `Error-[SE] Syntax error ... token is '('`，需要先分配再传句柄（`weave_edge e = new("clk");`）。触发示例因此都用具名局部量，不写 `after_edge(new("clk"))`。
- 这个年份的 `svdpi.h` 没有 `svCreateArray`，反向拉取载荷协议正是因此产生的。VCS 还拒绝把非合并数组当函数返回类型（所以有 `output byte b[]`），也不允许 package 里的 local function（所以 `shuttle_register_` 是带内部标记名字的包函数）。
- VCS 上可以使用包内 export（已验证）。如果目标仿真器不接受，就把两条 export 移进一个 module，协议不变。
- docker shim 的 vcs 容器会吞掉 simv 的 stderr。调试时用 `$display`，或者把日志写进仓库的 `build/` 下，不要依赖 stderr。
- 容器 identity-mount `~/workspace`，`/tmp` 对仿真器不可见。探针和运行目录（如 `svdpi_work_*`）要放在仓库内，`tests/run-eda.sh` 已经安排好。
- docker shim 用 xmake 准备好的环境解析共享库。手工拼 `LD_LIBRARY_PATH` 运行 simv，或者把 `libweave`/`libsimlog`/`libspdlog` 拷到、软链到 simv 旁边，只会破坏解析。`xmake run` 是受支持的入口。

## systemc 后端 = 没有外部订阅者通道的 broker

`src/backend/systemc/bridge.cpp` 把同样的七个 `detail::backend` 入口实现为一组织约桩：

- `available()` 返回 `false`，表示该构建没有外部订阅者通道。
- `dispatch` / `dispatch_nb` / `revoke` 抛 `std::logic_error`。正确配置下不会走到这里，但每个入口都必须有定义：换后端是换目录、不换接口。抛异常能当场失败，缺定义要拖到链接期才暴露。
- `note_retired_delivery()` 是空操作，`take_retired_delivery()` 恒为 `false`：这里没有 SV 注册表来报告在途退订。`frame_revoked()` 同样恒为 `false`，这个构建里没有属于被撤销帧的投递。
- `FrameScope` 的构造和析构都是空操作：没有需要按帧丢弃的应答，因为这个构建根本不会产生应答。
- 仿真时间从不经过后端，shuttle 也不另行实现仿真时间。`Meta::stamp` 和所有超时算术直接读 `weave::now()`（systemc 下 weave 的端口读 `sc_time_stamp()`），所以任何后端对“现在几点”的答案都一致。

broker 不感知自己位于哪个后端，纯 C++ 用法在两个后端下完全一致。剩下的不对称只在构建中可见：svdpi 目录（以及 `sv/shuttle/shuttle_pkg.sv`）在 systemc 下不参与编译，外部订阅者代码路径在那里完全不存在。

## 跨边界的句柄身份 = 两次单向分配

穿过 DPI 边界时不传对象引用，只传整数。每个整数由一侧分配，另一侧原样带回：

| 句柄 | 分配方 | 持有方 | 经谁带回 |
| --- | --- | --- | --- |
| `sv_sid`（订阅者） | `shuttle_registry_::add_`（SV） | broker `Subscriber::handle`（不透明） | `shuttle_sv_dispatch_` / `shuttle_sv_dispatch_nb_` 第一个实参 |
| `pub_id`（发布） | 发布时的 broker（`PubState::id`） | `shuttle_publication::pub_id_`（SV） | 每次 `shuttle_c_pub_*` / `shuttle_c_wait_pub_` 调用 |

边界 C++ 侧真正的进程级状态只有三个：`g_frame`、retired 投递标志和 last-error 字符串。这些普通全局变量是安全的，理由与拉取协议相同：单活跃进程契约保证任一时刻至多一个仿真进程在 C++ 记账代码内，因此不需要锁，也不需要 `thread_local`。链所有权和自等待诊断建立在这份状态之上，但它们属于 broker 层，记在 architecture.md，不在这里展开。

端口契约、七个入口以及新增后端的步骤，见[新增后端](contributing/backends.md)。

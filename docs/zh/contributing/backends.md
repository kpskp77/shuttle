# 新增后端

每个后端只需实现一次 `src/backend/backend.hpp` 里的七个入口。它负责的边界见[后端](../backends.md)。

新后端就是一个新目录 `src/backend/<name>/`，其中的 `bridge.cpp` 提供 `src/backend/backend.hpp` 声明的七个入口：

| 入口 | 契约 |
| --- | --- |
| `available()` | 这个构建有没有外部（SV）订阅者通道。 |
| `dispatch(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | `serial`、`ordered`、`unordered` 的 blocking 投递入口，在任务上下文调用。`handle` 是订阅者注册时拿到的后端侧数字，原样透传，不做解释；meta 字段按原样转发，保证两种语言里的 `Meta` 一致。 |
| `dispatch_nb(...)` | `publish_now` 的投递，在发布者进程上下文调用；绝对不能阻塞。 |
| `revoke(handle, topic_name, type_tag, topic_seq, stamp, corr_id, payload)` | 为在途投递执行清理钩子，用于外部订阅者的撤销。broker 在撤销方进程里调用它，不会在被取消方进程里调用；它不能阻塞，也不能消耗时间。成功返回 0，清理钩子失败时返回非 0；broker 把该状态记成一条 `Failure`，目标按 `failed` 结算。 |
| `note_retired_delivery()` / `take_retired_delivery()` | 在途退订的反馈通道。后端派发时如果命中已经退订的目标，就置上标志；broker 在调用结束后收取，把这次投递记为 retired。 |
| `FrameScope(const bool* revoked)` / `frame_revoked()` | 撤销这个事实由 broker 发布，不由后端上报。`Broker::deliver` 在 `dispatch` / `dispatch_nb` 前后，围绕该帧的 `revoke_requested` 构造一个 `FrameScope`；后端通过 `frame_revoked()` 看到的就是它。作用域按投递任务（`weave::current_task()`）分槽，不是进程级的一个格子：多个 blocking 入口同时停在 weave 内阻塞点上时，它们恢复的顺序既不是后进先出也不是先进先出，每个任务读到的必须是自己那一帧的标志。同一任务内的作用域仍可嵌套，从回调里触发新的投递，返回后恢复外层。只有一个读者：SV 的 `shuttle_publisher::reply`（用来扣下回执）。它从不结算目标——结算走 broker 自己的槽位，这样处于 weave 内阻塞和 weave 外阻塞的回调才会得到同一个结果。 |

加后端时，broker 和头文件都不动——除非新后端根本提供不了投递，那说明契约本身就定错了。时间刻意不在契约里：仿真时间归 weave 所有，broker 直接读 `weave::now()`。

每一层都按同样方式分目录：DPI-C 接口、外部门面、`detail::backend` 实现和 SV 包源码都留在后端自己的目录（或 `sv/`）里，不会进入 `backend.hpp` 或公开头文件。

### svdpi 是唯一带 FFI 的后端，而且永远不会有第二个

只有 svdpi 有要维护的外部函数接口：它是唯一有外部调用方的后端。因此 `dpi.cpp`（DPI 接口）和 `facade.cpp`（外部门面与 FFI 错误通道）都放在 svdpi 目录里，systemc 构建不编译它们。代价是永久的不对称，这是有意接受的：svdpi 目录能看见 broker 内部（`broker/broker.hpp`），因为 `facade.cpp` 必须编排 preflight、封套构造和目标集快照；systemc 后端则只通过上面那七个入口的窄接口认识 broker。以后如果出现带外部订阅者的新后端，也沿用 svdpi 的安排——FFI 面放在自己的目录里——而 broker 看到的仍然只有那七个入口。

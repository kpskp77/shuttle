# 延迟触发与 Gate

## 延迟触发 {#triggers}

**头文件：** `<shuttle/trigger.hpp>`

`Trigger` 用来推迟后台发布的开始时刻（`publish_serial` / `publish_ordered` / `publish_unordered`）。快照仍在发布调用时取得，消息副本和目标集合此时就固定下来；触发器只决定后台回调进程什么时候启动。`serial` 或 `ordered` 的触发器在等待期间不占链，条件满足后帧才加入。`unordered` 不加入任何链，触发器只控制它自己那批目标单元何时启动。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Trigger()` | 否 | — | —（立即就绪） |
| `Trigger::wait()` | 是，等待条件 | 是，在分发任务的 weave 内阻塞点 | `weave::CancelledError`；条件自身的错误向外传播 |
| `Trigger::immediate()` | 否 | — | 不抛异常 |
| `after(weave::Event&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::Pulse&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::sv::Edge&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::duration)` | 否（延时发生在分发时） | 是 | — |
| `after(const weave::Task&)` | 否（等待发生在分发时） | 是 | —（任务的终态不向外传递） |
| `after_all(vector<Trigger>)` | 否 | — | 条件失败在等待时向外传播 |
| `after_any(vector<Trigger>)` | 否 | — | 构造时就调度竞争任务；两个及以上触发器需要任务上下文 |
| `after_all({...})` / `after_any({...})` | 同 vector 重载 | — | — |

```cpp
class Trigger {
 public:
  Trigger() = default;               // empty = immediate
  void wait() const;                 // internal: called by the broker's dispatch path
  [[nodiscard]] bool immediate() const;
};

Trigger after(weave::Event& ev);
Trigger after(weave::Pulse& p);
Trigger after(weave::sv::Edge& e);
Trigger after(weave::duration d);
Trigger after(const weave::Task& t);
Trigger after_all(std::vector<Trigger> trigs);
Trigger after_all(std::initializer_list<Trigger> trigs);
Trigger after_any(std::vector<Trigger> trigs);
Trigger after_any(std::initializer_list<Trigger> trigs);
```

### 契约

- **默认触发器为空**：`publish_serial(msg)`、`publish_ordered(msg)`、`publish_unordered(msg)` 不传触发器，或者传 `Trigger{}`，都立即开始。
- **先取快照，后等触发。** 带触发器发布时，消息和目标集合在发布调用里立即锁定。触发器只决定后台回调进程何时获得放行，不会改变目标集合或 payload。等待期间，帧不在串行链上，也不阻塞同一 topic 的后续帧。链上帧的顺序是加入顺序，不是发布时间顺序。
- **`after(Event&)`** 采用粘性等待：条件已经置位就立即放行；之后每次置位都会放行所有正在等待的帧。Event 通过共享句柄传递，触发器持有它，保证它不会提前销毁。
- **`after(Pulse&)`** 采用边沿语义：只放行 `fire()` 那一刻已经在等待的帧。分发等待还没开始时发生的 fire 会丢失，帧继续等下一次 fire。
- **`after(weave::sv::Edge&)`** 经 `Edge::wait()` 等待 weave 边，取消和等待图对 weave 可见。跨语言边触发器应当用这一种；边名称由 weave 解析，两种语言共享同一个边对象。
- **`after(duration)`** 用 weave 时间等待一段仿真时长；底层是 `weave::sleep` 叶子等待，帧被撤销时可以取消。等待从帧的投递进程启动时才开始，不在发布调用时开始。
- **`after(const Task&)`** 等待目标任务进入任一终态（完成、失败或取消）；目标任务的异常在这里吞掉，只表达“任务结束了”。
- **`after_all(trigs)`** 按顺序等待所有子触发器。空集合第一次等待就满足。第一个非取消失败从 `Trigger::wait()` 向外传播。
- **`after_any(trigs)`** 在第一个子触发器落定时满足。空集合返回立即触发器；单个触发器原样返回。有两个及以上子触发器时，构造时就为每个子触发器调度一个 weave 任务，并在第一个落定时取消其余等待；竞争任务自身被取消或失败都算落定。构造时就调度这些任务，所以要在任务上下文里调用，不能放在 nonblocking 回调里。胜出状态一旦建立就保持粘性。
- **`Trigger::wait()`** 调用保存的条件。它出现在公开类里，是因为 broker 的分发路径会调用；用户通常把触发器传给 `publish_*`，不要自己调用 `wait()`。没有 `fn_` 的任务调用它时立即返回。等待类型跟随条件：`after(Event/Pulse/Edge/duration)` 是叶子等待；`after_all` 与参与竞争的 `after_any` 是同步类组合等待；`after(const Task&)` 等待目标任务落地，是任务生命周期类组合等待，没有任务上下文时致命。
- `Trigger` 是包住 `std::function<void()>` 的值句柄：复制句柄会共享捕获的条件状态。多个帧可以共用一个触发器，每个分发任务各自等待同一个条件（`after(Event&)` / `after(Pulse&)` 共享捕获的句柄；`after_any` 的竞争状态也共享，胜出后对后续调用仍然满足）。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Trigger::wait()` | 等待期间所属分发任务被取消 | `weave::CancelledError` |
| `after_all(...)` | 某个子触发器以非取消错误失败 | 该异常从等待处向外传播 |
| `after(Task)` | 目标任务失败或被取消 | 吞掉；触发器仍然就绪 |
| `after(Pulse)` / `after_edge` | 等待开始前已经 fire | fire 丢失；继续等下一次 fire |

### 示例

```cpp
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racing tasks: call in a task context

pub.publish_serial(msg, all);   // starts when both are satisfied
pub.publish_ordered(msg, any); // starts when either is satisfied
pub.publish_unordered(msg, any); // each target unit starts when either is satisfied
```

## Gate {#gate}

**头文件：** `<shuttle/gate.hpp>`

`Gate` 把触发器和手动释放口合在一起：用 `gate.trigger()` 发布的帧，要么在条件满足时开始，要么在调用 `fire()` 时开始。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Gate()` | 否 | — | —（立即释放，不锁存） |
| `Gate(Trigger)` | 否（非立即条件会调度竞争任务） | — | 非立即条件需要任务上下文 |
| `Gate::trigger()` | 否 | — | 不抛异常 |
| `Gate::fire()` | 否 | — | 重复释放或立即门返回 `false` |
| `Gate::fired()` | 否 | — | 不抛异常 |
| `Gate::immediate()` | 否 | — | 不抛异常 |

```cpp
class Gate {
 public:
  Gate() = default;
  explicit Gate(Trigger cond);

  [[nodiscard]] Trigger trigger() const;
  bool fire();
  [[nodiscard]] bool fired() const;
  [[nodiscard]] bool immediate() const;
};
```

### 契约

- **立即门。** `Gate()` 或 `Gate(Trigger{})` 的 `trigger()` 立即就绪；`fire()` 返回 `false`，`fired()` 为 `false`，`immediate()` 为 `true`。这里不锁存任何状态。
- **条件门。** `Gate(cond)` 的条件不是立即就绪时，构造时用 `after_any` 让 `cond` 和一个内部 `weave::Event` 锁存器竞争，所以同样需要任务上下文。`trigger()` 返回竞争触发器。`fire()` 置位锁存器、唤醒所有用这个门发布的帧；第一次返回 `true`，之后返回 `false`（幂等）。释放状态保持粘性：`fire()` 之后发布的帧立即开始，`fired()` 一直为 `true`。
- **广播。** 一次 `fire()` 放行所有正在等待的帧，也放行之后用同一个门发布的帧。门不保存 broker 状态，它只负责锁存器和条件的竞争。
- **条件生命周期。** 撤销用门发布的帧，不会停止这些帧参与竞争的条件（延时继续睡，边继续等）；条件由自己结束，或者由 `fire()` 赢下竞争后退休。撤销终结的是帧，不是条件。
- **副本共享状态。** 复制一份门会共享锁存器和释放状态；任一副本调用 `fire()`，两个副本都能看到 `fired()` 为真。
- `immediate()` 报告构造形态，不报告条件此刻是否已经满足：在未来延时上构造的门即使已经 fire，也仍然返回 `false`。
- `Gate` 从不阻塞；释放触发的等待发生在帧的投递进程里，与其他触发器一样。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Gate::fire()` | 门是立即门，或者已经释放过 | 返回 `false`；状态不变 |
| `Gate(Trigger)` | 条件之后失败 | 帧的触发器等待失败，该目标记为 `failed` |

### 示例

```cpp
shuttle::Gate gate(shuttle::after(10_us));   // "after 10us, or fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; returns true once
gate.fire();                                 // false (idempotent)
pub.publish_serial(msg, gate.trigger());     // starts immediately: fire is sticky
```

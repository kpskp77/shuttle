# 诊断与日志

shuttle 的所有诊断都走 [simlog](https://github.com/kpskp77/simlog)。C++ 与 SystemVerilog 写的是同一组按名字注册的 logger，所以两侧的日志按仿真顺序交错，一条级别规则同时作用于两边。这样设计的原因见[架构](../architecture.md)。

## logger 名称

logger 名称都以 `shuttle.` 开头。每个模块使用一个 logger，级别规则既可以作用于整棵名字树，也可以只针对一个模块。八个名称都存在于 C++ 侧；SystemVerilog 只写其中五个（`shuttle.pub`、`shuttle.sub`、`shuttle.trigger`、`shuttle.mailbox`、`shuttle.requester`），其余三个只由 C++ 写。

| logger | 覆盖范围 |
| --- | --- |
| `shuttle.broker` | 类型绑定、单目标投递 |
| `shuttle.sub` | 两种语言合起来的订阅生命期：注册、退订、`retired` 投递 |
| `shuttle.dispatch` | 调度：投递单元、链尾交接、完成、失败记录、定时等待 |
| `shuttle.pub` | 发布入口（C++ 与共享外部 facade）和发布等待；SV 的 publish-now 接受与拒绝 |
| `shuttle.trigger` | 触发对象竞争；SV 从失效边沿构造触发对象 |
| `shuttle.svdpi` | SV DPI 接口面及其私有桥接/注册表钩子 |
| `shuttle.mailbox` | 溢出、接收超时、关闭；两种语言都在这里 |
| `shuttle.requester` | 请求、应答分流、过期应答、已关闭句柄、应答方 |

logger 名称是稳定接口，也是 `SIMLOG_LEVEL` 匹配的对象。`shuttle::detail` 里的访问器属于内部实现；用户通过 `SIMLOG_LEVEL` 控制诊断输出。

## 日志级别

shuttle 使用三个级别：

| 级别 | 含义 |
| --- | --- |
| `error` | 调用方可能漏掉的失败：注册失败、后台发布失败、`wait_done` 超时或失败、批量等待或静止等待超时或失败、mailbox 解码或释放出错，以及对内置触发器调用 `fire()`。 |
| `debug` | 生命期和故障诊断事件：订阅注册与移除、类型绑定、发布完成、失败记录。 |
| `trace` | 热路径记账：逐帧投递、链尾交接、等待结果。 |

默认级别是 `info`，因此不配置也能看到 `error`，而 `debug` 和 `trace` 要显式开启。自等待在第一个阻塞点之前就会诊断，并经 `weave::fatal` 结束运行；它不对应任何日志级别。fatal 只留给无法继续的运行，例如损坏载荷的长度超过缓冲区。

## 控制输出

在启动仿真前设置环境变量 `SIMLOG_LEVEL`。simlog 只在第一次创建 logger 时读取它，此后整个进程沿用这次读取的结果。可用的级别名有 `trace`、`debug`、`info`、`warn`、`err`、`critical`、`off`，默认值是 `info`。

单独写一个级别名表示全局级别。也可以用逗号分隔多条 `module=level` 规则：`*` 匹配任意长度字符，匹配区分大小写，多条规则同时命中时最具体的一条生效（精确名字优先，其次是字面字符更多的规则，最后是后写入的规则）。没有命中规则的模块使用全局级别。格式错误的条目会被忽略，并在 stderr 上给出提示。

```bash
SIMLOG_LEVEL="shuttle*=debug"                              # shuttle 下的 logger 全部打开 debug
SIMLOG_LEVEL="shuttle.dispatch=trace"                      # 只打开调度模块的 trace
SIMLOG_LEVEL="shuttle*=debug,shuttle.dispatch=trace"       # 全局 debug，调度模块 trace
SIMLOG_LEVEL="shuttle*=off"                                # 关闭 shuttle 的日志
```

在 `svdpi` 后端下，simlog 通过仿真器输出，日志会进入仿真器日志（`simv -l`）。在 `systemc` 后端下，日志写到标准输出。每行带有仿真时间戳，格式固定为 `[time][logger][level] message`。

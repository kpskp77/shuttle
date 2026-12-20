# Mailbox {#mailbox}

SV 的 mailbox 是纯 SV 的订阅队列：它通过 `shuttle_subscribe_nb` 注册（推入从不阻塞），自己持有
SV 队列和一个 `weave_notify` 唤醒，不需要任何 DPI mailbox 入口。类型化与原始字节两套接口分别
对应 C++ 的 `Mailbox<T>` 和 `mailbox_bytes`。

## 速览

- `shuttle_mailbox_item #(T)` — 队列项，保存类型为 `T` 的解码值和帧的 `shuttle_meta`。
- `shuttle_mailbox #(T)` — 类型化 mailbox，使用 `T::type_tag`。
- `shuttle_mailbox_bytes` — 原始 mailbox，使用 `"*"` 过滤器；它的项值就是编码后的 payload 字节。

## 溢出策略常量 {#overflow-policy}

```systemverilog
localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;
```

`SHUTTLE_OVERFLOW_REJECT` 在 SV 侧没有对应项：SV 也没有异常可以用来拒绝。

## 类

```systemverilog
typedef byte shuttle_bytes_t[];

class shuttle_mailbox_item #(type T = shuttle_bytes_t);
  T            value;
  shuttle_meta meta;
  function new(input T d, input shuttle_meta m);
endclass

class shuttle_mailbox #(type T);
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_mailbox_item #(T) item);
  task automatic recv(output bit ok, output shuttle_mailbox_item #(T) item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass

class shuttle_mailbox_bytes;
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
  function bit valid();
  function bit try_recv(output shuttle_mailbox_item item);
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass
```

### 构造与容量

构造函数注册一个 nonblocking 订阅者：`shuttle_mailbox #(T)` 用 `T::type_tag`，
`shuttle_mailbox_bytes` 用 `"*"`，收下所有 tag。`capacity == 0` 表示无界；有界 mailbox 的
`overflow` 取 `SHUTTLE_OVERFLOW_DROP_OLDEST`（默认）或 `SHUTTLE_OVERFLOW_DROP_NEWEST`。模式
或类型失败会让 mailbox 不可用，DPI 会记录原因。构造成功并完成注册时 `valid()` 为 true；它只
检查句柄，不表示 mailbox 处于打开状态，所以 `close()` 之后仍为 true。要查打开状态，看
`closed()`。

### 接收与关闭

`try_recv(item)` 成功时返回 `1` 并弹出最早一项；为空时返回 `0`，且 `item = null`。它不阻塞，
对已关闭的 mailbox 也能用来排空剩下的项。

`recv(ok, item, timeout_fs)` 阻塞，直到有项可取、截止时间到，或者 mailbox 关闭且排空。成功时
`ok = 1`，`item` 是最早一项；超时或关闭排空时 `ok = 0`、`item = null`。`timeout_fs = 0` 一直
等。队列先于截止时间检查，已经投递的帧不会变成超时。

`close()` 幂等：它退订（不再有新帧以它为目标；进入快照但尚未开始的投递退休），并唤醒所有阻塞
的 `recv`；队列中的帧仍可读到排空。对已关闭的 mailbox 再调 `close()` 不做任何事。`close()`
之后 `closed()` 为 true。

### 计数与顺序

`size()` 是当前队列中的项数。`received()` 统计推入队列的帧数，包含之后被 `drop_oldest` 驱逐
的项；关闭后的 mailbox 忽略新推入。`overflowed()` 统计因有界队列被丢弃的项数：
`drop_oldest` 弹掉队首并计数，`drop_newest` 丢掉新来的项并计数。队列层的 `received()` /
`overflowed()` / `size()` 与底层订阅的投递层 `dropped` 计数器分开统计。mailbox 是普通订阅者，
也像其他订阅一样收到 retained 重放。

队列顺序就是回调调用顺序：`publish_serial` 使用加入顺序，`publish_ordered` 使用每个订阅者
链上的顺序（发布顺序），`publish_now` 在 nonblocking 入口之间使用注册顺序；
`publish_unordered` 不保证顺序。跨发布方式不承诺顺序。

### Mailbox 项

`shuttle_mailbox_item #(T)` 保存类型为 `T` 的 `value` 和帧的 `shuttle_meta`，对应
`shuttle::MailboxItem<T>`。有类型的 mailbox 在 nonblocking 投递回调里调用 `T::unpack(payload)`
解码，然后才入队，所以 `try_recv` / `recv` 直接交出解码后的值；反射类载荷交出的就是对象句柄。
`shuttle_mailbox_bytes` 使用默认的 `shuttle_mailbox_item`（`T = shuttle_bytes_t`），`value`
是原始编码载荷字节。

### 失败报告

SV 没有异常：模式或类型注册错误经订阅路径记日志；`drop_*` 下的队列溢出计入 `overflowed`；
关闭后的空 `recv` 由 `ok == 0` 报告，不抛异常。对 null mailbox 句柄调用 `recv` 是空对象解引用；
构造后先检查 `valid()`。`try_recv` / `recv` 把项移出队列；`close()` 不会清空它们。

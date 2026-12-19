# 编解码与对象引用

## 对象引用 {#object-references}

引用是一类字段编解码，不是第二条消息通路：引用帧携带 4 字节大端 `u32` id，和反射 `logic [31:0]` 字段一样，id 表只在持有对象的一侧内部。`shuttle_ref #(T)` 的用法与 `shuttle_u8` 相同。句柄类照常写反射三段块，块里只放一个入口 `` `shuttle_this(shuttle_ref #(T)) ``。`shuttle_this(k)` 与 `` `shuttle_base(T) `` 对称，编解码器 `k` 直接收到整个类句柄，不经过成员名：

```systemverilog
class FObj;
  int unsigned hist[$];      // 编码装不下的状态
  `shuttle_reflect_begin(FObj)
    `shuttle_this(shuttle_ref #(FObj))
  `shuttle_reflect_end
endclass

shuttle_publisher #(FObj) pub = new ("demo.obj");
shuttle_mailbox #(FObj) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// sink：FObj got = FObj::unpack(payload);
// 有类型的 mailbox 读取方：item.value 已经是解出的 FObj。
shuttle_mailbox_item #(FObj) item;
if (box.try_recv(item)) begin
  FObj got = item.value;
end

// 反射值消息里的字段：
class AskObj;
  FObj         obj;          // 编码里 4 字节
  logic [31:0] mode;
  `shuttle_reflect_begin(AskObj)
    `shuttle_field(obj, FObj)
    `shuttle_field(mode, shuttle_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // 原样使用
```

类本身具备普通的 `type_tag`、`pack`、`pack_obj`、`unpack_into` 和 `unpack` 接口；两个生命周期动词 `static function void free(T obj)` 和 `static function void clear()` 由 `shuttle_ref #(T)` 提供：

- 标签就是普通反射宏给出的类名，这里是 `"FObj"`。`T` 和普通消息类型一样配标准入口：`shuttle_publisher #(T)`、`shuttle_mailbox #(T)::new(topic, ...)`、`shuttle_subscribe*(topic, sink, T::type_tag)`、`shuttle_requester #(TReq, TResp)` / 应答发布者的 `reply`。跨语言对端必须用同一个标签拼写，或者在订阅侧按该拼写过滤；句柄写法没有单独覆盖标签的参数。
- sink 拿到原始 `byte payload[]`，调用 `T::unpack(payload)` 解码。清理钩子拿到同一份载荷，在钩子里解码。有类型的 mailbox 在 nonblocking 投递回调里内部解码，项里存的就是 `T` 值（或对象句柄），读取方不需要再解。
- 需要处理多个标签的接收方用无类型 sink，按 `meta.type_tag` 选分支；原始 `shuttle_mailbox_bytes` 用 `"*"` 订阅，把每个标签的原始字节排进队列。有类型的 mailbox 在构造上只收一个标签。不存在类型化引用 sink 家族，也没有引用专用的发布者、邮箱或订阅入口。
- 反射消息里的字段直接用 `T` 当编解码器（`` `shuttle_field(obj, T) ``），不需要 typedef。请求 / 应答继续用普通的 `shuttle_requester`、普通 sink 和 `shuttle_publisher::reply`，句柄可以和普通数据一起放在字段里。
- `shuttle_ref #(T)::free(obj)` 删除 `obj` 的绑定。等到在途帧和 retained 帧都不再需要解出该对象后再调用。被释放的 id 解码时解析为 `null` 并记一条 error，绝不静默指向别的对象；编码 `null` 会记一条 error 并写入 id `0`，id `0` 解码回 `null`。`shuttle_ref #(T)::clear()` 删除 `T` 的全部绑定。没有 `alloc`、id→对象查找、id 表访问或查询用的 DPI 入口。用 `free` 这个名字是因为 VCS 2018.09 把 `release` 当保留字。

表、编码和解析都留在 `sv/shuttle/codec.svh`；broker 完全不认识引用，所以名字 ∩ 类型过滤、retained 重放、触发器、顺序和跨语言路由都与值帧相同。codec 生成走同一套反射机制，发布者、请求者、邮箱和订阅代码里都没有引用专用分支。

## 编解码 {#codec}

SV 编解码器与 `<shuttle/codec.hpp>` 逐字节兼容：

- 字段按声明顺序编码，没有名称，也没有填充；
- 整数按宽度大端排列；有符号数用二进制补码；
- `shortreal` / `real` 使用 IEEE-754 位模式，大端；
- `bool` 是一个字节，`0`/`1`；
- `string` 是大端 `u32` 字节数，后跟字节内容；
- vector（`T x[$]`）是大端 `u32` 元素个数，后跟各元素；
- 嵌套反射类递归内联展开，不带长度前缀；
- 枚举通过 shim 编解码器按底层宽度编码；SV 底层宽度必须和 C++ 的 underlying type 匹配。

SV 打包使用 `{>>{...}}`（声明顺序），绝不用 `{<<{...}}`。

### 反射消息类

`` `shuttle_reflect_begin(T) `` / `` `shuttle_field(f, k) `` / `` `shuttle_base(Base) `` / `` `shuttle_reflect_end `` 生成 `shuttle_publisher #(T)` 和嵌套编解码接口所要求的消息类约定：

```systemverilog
class Txn;
  logic [31:0] addr;
  string       tag;
  `shuttle_reflect_begin(Txn)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(tag, shuttle_string)
  `shuttle_reflect_end
endclass

class Derived extends Base;
  `shuttle_reflect_begin(Derived)
    `shuttle_base(Base)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

宏生成：

- `localparam string type_tag = "T"`（类名的字符串形式；跨语言投递时必须等于 C++ 的结构体名）；
- `function void pack(output byte q[$])`；
- `static function T unpack(const ref byte b[])`（整帧，供 sink 使用）；
- `static function void pack_obj(ref byte q[$], T o)`；
- `static function void unpack_into(const ref byte b[], ref int pos, ref T o)`；
- 内部的 `_codec_` 双模字段函数。

句柄类当对象引用时也用这个三段块，唯一入口写成 `` `shuttle_this(shuttle_ref #(T)) ``。`shuttle_this(k)` 把整个句柄交给编解码器 `k`，不经过成员名。详见[对象引用](#object-references)。

`shuttle_field(field, codec)` 指定一个编解码类，它暴露统一接口 `pack_obj(ref byte q[$], input <type> v)` 和 `unpack_into(const ref byte b[], ref int pos, output <type> v)`。句柄类的编解码器是 `shuttle_ref #(T)`，接口与内置标量编解码器相同。内置标量编解码器：

| 编解码器 | SV 类型 |
|---|---|
| `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | 无符号 `byte` / `shortint` / `int` / `longint` |
| `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | 同宽度有符号数 |
| `shuttle_f32` / `shuttle_f64` | `shortreal` / `real` |
| `shuttle_bool` | `bit` |
| `shuttle_string` | `string` |
| `shuttle_vec_u8` … `shuttle_vec_u64`、`shuttle_vec_i8` … `shuttle_vec_i64`、`shuttle_vec_f32`、`shuttle_vec_f64`、`shuttle_vec_bool`、`shuttle_vec_string` | 对应元素的带类型队列 |

- **vector** 使用带类型队列（`int unsigned samples[$]` 配 `shuttle_vec_u32`）；字段声明必须和元素类型完全一致。自定义类的 vector 要写一个名为 `shuttle_vec_Inner` 的 shim 编解码器，提供 `pack_obj(ref byte q[$], input Inner v[$])` 和 `unpack_into(const ref byte b[], ref int pos, output Inner v[$])`，先写 `u32` 计数，再经 `Inner::pack_obj` / `Inner::unpack_into` 逐个处理元素。
- **枚举** 每个需要一个单行 shim 编解码器：`pack_obj(ref byte q[$], input int unsigned v)` 调用 `shuttle_u32::pack_obj`，`unpack_into(const ref byte b[], ref int pos, output my_e v)` 调用 `shuttle_u32::unpack_into` 再 `v = my_e'(t)`（SV 宏无法生成所需的强制转换）。
- **`shuttle_base(Base)`** 把直接基类子对象当作一个整体，经基类生成的 `pack_obj` / `unpack_into` 编解码；继承链可以组合。基类本身也必须用反射宏。
- **上限与失败。** SV 的单字段宏没有参数个数上限，但对应的 C++ `SHUTTLE_REFLECT` 最多支持 64 个字段，并要求声明顺序一致。不能假定畸形数据解码一定安全：字符串长度超出数组会触发 `$fatal(1, "shuttle_codec: string length out of bounds")`；其他越界访问没有保护（编解码器是线格式契约，不是会校验所有输入的解析器）。目标句柄为 `null` 时，`unpack_into` 会新分配一个对象。
- **VCS 2018.09 说明**（这些约束已体现在编解码器设计里）：`ref` 形参要求类型完全一致；`input`/`output` 形参按值拷贝，可以接受赋值兼容的实参；无类型形参不是泛型，会静默变成 1 位 `logic`；function 不能返回非压缩数组，所以 vector 编解码器写进 output 队列；多行宏体除最后一行外每行都要写反斜杠；类方法不能重载，所以引用回调使用不同名字 `invoke_ref` / `invoke_ref_nb` / `cleanup_ref`。

### Payload 辅助

`shuttle_frame_bytes_(output byte b[])` 是唯一的 payload 拉取辅助函数：它查询当前分发上下文的 payload 长度，分配 `b = new [n]` 并填入内容。它只能在 `shuttle_sink::invoke` / `shuttle_sink_nb::invoke_nb` 函数体内使用（依据同一时刻只有一个活动进程的约定），不能从任意 SV 进程里调用。带类型消息类改用各自的 `unpack(payload)`。

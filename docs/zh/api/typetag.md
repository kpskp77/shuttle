# 类型标签 {#typetag}

**类型标签**是消息类型的逻辑标识，形式是一个字符串。broker 用它在 topic 上绑定类型，并把同一个字符串写进每帧的元数据。每个 topic 只绑定一个类型标签；带类型订阅按它过滤；跨语言投递时，C++ 和 SystemVerilog 必须给出同一个字符串。

## C++ 类型标签 {#cpp-type-tags}

```cpp
template <typename T, typename Enable = void>
struct TypeTag {
  static std::string get();
};

template <typename T>
std::string type_tag_of();
```

`type_tag_of<T>()` 返回 `TypeTag<T>::get()`。内置特化给出固定名字：

| C++ 类型 | 类型标签 |
|---|---|
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `"i8"` / `"i16"` / `"i32"` / `"i64"` |
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `"u8"` / `"u16"` / `"u32"` / `"u64"` |
| `float` / `double` | `"f32"` / `"f64"` |
| `bool` | `"bool"` |
| `std::string` | `"string"` |

除 `bool` 外，所有整数类型都按宽度和有无符号套用上表名字，包括 `int`、`long`、`short` 及对应的无符号类型。表中的固定宽度类型只是跨语言时的稳妥写法：平台上的 `int` 是 32 位、`long` 是 64 位时，它们分别得到 `"i32"` 和 `"i64"`；`long` 只有 32 位时得到 `"i32"`。其余类型默认取 `typeid(T).name()`。

`SHUTTLE_REFLECT` 和 `SHUTTLE_REFLECT_DERIVED` 把 `TypeTag<T>` 特化成类型名的字符串形式，这个拼写可移植。没有反射的类型在纯 C++ topic 上仍可凭 `typeid` 拼写工作，但该拼写依赖编译器，不能用于跨语言边界。需要可移植名字时，特化 `TypeTag<T>`：

```cpp
template <>
struct shuttle::TypeTag<BusId> {
  static std::string get() { return "BusId"; }
};
```

C++ 入口从值类型参数解析每个类型标签：`Publisher<T, C>`、`subscribe<T, C>` 和 `mailbox<T, C>` 用 `T`；`Requester<TReq, TResp, CReq, CResp>` 和 `serve<TReq, TResp, CReq, CResp>` 的请求用 `TReq`、应答用 `TResp`。编解码器参数不影响标签。`subscribe_bytes` 和 `mailbox_bytes` 没有类型过滤，也没有类型标签。

## SystemVerilog 类型标签 {#sv-type-tags}

```systemverilog
class shuttle_type_tag #(type T = int);
  static function automatic string get();
endclass

`shuttle_register_type(T, "Tag")
```

`shuttle_type_tag #(T)::get()` 查询一张以 `$typename(T)` 为键的注册表。内置标量已经按 C++ 的固定名字登记：

| SV 类型 | 类型标签 |
|---|---|
| `byte` | `"i8"` |
| `byte unsigned` | `"u8"` |
| `shortint` | `"i16"` |
| `shortint unsigned` | `"u16"` |
| `int`、`integer` | `"i32"` |
| `int unsigned` | `"u32"` |
| `longint` | `"i64"` |
| `longint unsigned` | `"u64"` |
| `shortreal` | `"f32"` |
| `real` | `"f64"` |
| `bit` | `"bool"` |
| `string` | `"string"` |

反射消息类声明 `localparam string type_tag = "<类名>"`，用 [`shuttle_reflect_begin` / `shuttle_reflect_this` 宏](reflection.md)定义时自动登记。`shuttle_codec_begin` 生成的外部编解码器只规定字节布局，不登记类型标签；`T` 需要可移植标签时，仍要单独登记。枚举和不走反射的手写类型可以在 module 或 package 作用域用 `` `shuttle_register_type(T, "Tag") `` 登记可移植标签，`T` 必须是简单标识符。同一类型重复登记同一个标签可以通过；标签为空会终止运行，已登记的类型换一个标签也会终止运行。

未登记的类型回退到 `$typename(T)`。这个回退足够 SV 内部投递使用；要让同一个类型在 C++ 侧也对上，必须登记可移植类型标签。SV 用户入口从值类型参数解析类型标签，不从实参接收。`shuttle_publisher #(T, C)` 和 `shuttle_mailbox #(T, C)` 取 `T` 的标签，`shuttle_subscriber #(T)` 解析同一个标签，`shuttle_requester #(TReq, TResp, CReq, CResp)` 的请求用 `TReq`、应答订阅用 `TResp`。编解码器参数 `C`、`CReq`、`CResp` 不影响标签。原始字节入口 `shuttle_subscribe_bytes*` 没有类型过滤。订阅的类型参数只决定过滤条件，不改变回调收到的载荷：`shuttle_subscriber #(T)` 的 sink 仍然接收原始 payload 字节和元数据。

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
`shuttle_register_type(e8_t, "e8_t")

string tag = shuttle_type_tag #(e8_t)::get();  // "e8_t"
```

## 帧中的类型标签 {#type-tags-in-frames}

类型标签随帧元数据传送（`Meta::type_tag`），不进入 payload 字节，`shuttle_packer` 也看不到它。没有可用编解码器的类型仍可由带类型的 C++ 订阅接收，投递给 SV 或字节订阅者时则报 `PublishError`。

接收多种类型标签时，两种语言都用原始字节入口：C++ 用 `subscribe_bytes`，SV 用一个无类型 sink 并通过 `shuttle_subscribe_bytes` 或 `shuttle_subscribe_bytes_nb` 注册；收到帧后按 `meta.type_tag` 选择解码分支。帧元数据见[帧元数据](publish.md#frame-metadata)，字节布局见[编解码与二进制布局](codec.md)，反射宏见[反射宏](reflection.md)。

## 失败 {#failures}

| 条件 | C++ | SystemVerilog |
|---|---|---|
| `shuttle_register_type` 登记空标签 | — | `$fatal(1, "shuttle: type tag for %s must not be empty", ...)` |
| 同一类型用不同标签再次登记 | — | `$fatal(1, "shuttle: type tag conflict for %s: '%s' vs '%s'", ...)` |
| 经 DPI 传入空的订阅类型标签 | — | 返回 `null` 并记 error；用户侧 SV 入口不会传入空标签，原始字节入口发送 `"*"` |
| 经 DPI 发布时类型标签为空或为 `"*"` | — | 在 DPI 边界被拒绝 |

这四项检查都只存在于 SV 侧。C++ 没有标签注册表，也没有 DPI 边界；C++ 入口不校验 `TypeTag<T>::get()` 返回的字符串。

## 相关页面

- [反射宏](reflection.md)：字段列表消息定义、生成的消息接口和外部编解码器。
- [编解码与二进制布局](codec.md)：内置编解码器、二进制布局和编解码接口。
- [发布与订阅](publish.md)：topic 绑定、帧元数据和订阅。
- [概念](../concepts.md#topic-和类型标签)：topic 和类型标签的规则。

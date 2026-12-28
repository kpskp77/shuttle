# 编解码、反射与二进制布局 {#codec}

C++ 和 SystemVerilog 共用同一套二进制布局。跨语言的帧、字节订阅者读到的 payload、mailbox 里存的值，都按这套规则编码。每个类型都通过一个编解码器编码，编解码器与值类型分开：编解码器本身也是一个类型，负责把值写成字节、再从字节还原值。反射结构体或反射类按声明顺序列出字段，并给每个字段指定编解码器；手写的整对象编解码器可以包住这份字段列表，也可以完全替换它。无法修改定义的类可以借助外部编解码器宏，把字段列表写到另一个编解码器类里。同一概念在两种语言里的写法并列如下。消息类型标识见[类型标签](typetag.md)。

## 内置编解码器 {#built-in-codecs}

| C++ 类型 | C++ 默认编解码器 | SV 类型 | SV 默认编解码器 |
|---|---|---|---|
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `Codec<std::uint8_t>` / `Codec<std::uint16_t>` / `Codec<std::uint32_t>` / `Codec<std::uint64_t>` | `byte` / `shortint unsigned` / `int unsigned` / `longint unsigned` | `shuttle_codec_u8` / `shuttle_codec_u16` / `shuttle_codec_u32` / `shuttle_codec_u64` |
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `Codec<std::int8_t>` / `Codec<std::int16_t>` / `Codec<std::int32_t>` / `Codec<std::int64_t>` | `byte` / `shortint` / `int` / `longint` | `shuttle_codec_i8` / `shuttle_codec_i16` / `shuttle_codec_i32` / `shuttle_codec_i64` |
| `bool` | `Codec<bool>` | `bit` | `shuttle_codec_bool` |
| `float` | `Codec<float>` | `shortreal` | `shuttle_codec_f32` |
| `double` | `Codec<double>` | `real` | `shuttle_codec_f64` |
| `std::string` | `Codec<std::string>` | `string` | `shuttle_codec_string` |
| `std::vector<T>` | `Codec<std::vector<T>>`（`VectorCodec<T, Codec<T>>` 的预设） | 元素类型匹配的队列 `T x[$]` | `shuttle_codec_vec #(E, C)`（元素类型和元素编解码器），或预设 `shuttle_codec_vec_u32` / `shuttle_codec_vec_string` / `shuttle_codec_vec_enum #(E)` |
| `std::array<T, N>` | `Codec<std::array<T, N>>`（`ArrayCodec<T, N, Codec<T>>` 的预设） | — | 无内置对应，需自定义编解码器 |
| 枚举 | `Codec<E>` | 枚举的基类型 | `shuttle_codec_enum #(E)` |
| 反射结构体 / 类 | `Codec<T>`（转给 `FieldsCodec<T>`） | 反射类 | 反射类 |

所有二进制布局都使用大端字节序。C++ 按字段类型选编解码器，所以表中的 C++ 默认编解码器就是该类型选中的 `Codec<...>`，写代码时通常不写出来；SV 则在每个字段条目里显式写出编解码器。C++ 任意 1/2/4/8 字节整数都按宽度映射到对应的 `Codec<T>`。跨语言消息应使用表中的固定宽度类型，避免依赖平台上的 `int`、`long` 宽度。SV 编解码器的形参只是载体：字段可以声明成同宽度、赋值兼容的任意类型，例如用 `logic [31:0]` 配 `shuttle_codec_u32`，具体编码由编解码器决定。

SV 还有对象引用字段编解码器 `shuttle_codec_ref #(T)`：它把 4 字节大端 `u32` id 写进帧，再在 SV 侧解析回对象；引用队列使用 `shuttle_codec_vec_ref #(T)`。它们没有 C++ 对应物，用法见[对象引用](#object-references)。

### 对象引用（SystemVerilog） {#object-references}

引用是一类字段编解码，不是第二条消息通路：引用帧携带 4 字节大端 `u32` id，和反射 `logic [31:0]` 字段一样，id 表只存在于持有对象的一侧。`shuttle_codec_ref #(T)` 的用法与 `shuttle_codec_u8` 相同。句柄类照常写反射三段块，块里只放一个入口 `` `shuttle_this(shuttle_codec_ref #(T)) ``。`shuttle_this(k)` 与 `` `shuttle_base(T) `` 对称，编解码器 `k` 直接收到整个类句柄，不经过成员名：

```systemverilog
class FObj;
  int unsigned hist[$];      // 编码装不下的状态
  `shuttle_reflect_begin(FObj)
    `shuttle_this(shuttle_codec_ref #(FObj))
  `shuttle_reflect_end
endclass

shuttle_publisher #(FObj) pub = new ("demo.obj");
shuttle_mailbox #(FObj) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// sink：FObj got = shuttle_packer #(FObj)::unpack(payload);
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
    `shuttle_field(mode, shuttle_codec_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // 原样使用
```

引用队列使用 `shuttle_codec_vec_ref #(T)`；每个元素就是普通的 4 字节 id，`null` 元素写成 id 0。类本身具备普通的 `type_tag`、`encode` 和 `decode` 接口；两个生命周期动词 `static function void free(T obj)` 和 `static function void clear()` 由 `shuttle_codec_ref #(T)` 提供：

- 类型标签就是普通反射宏给出的类名，这里是 `"FObj"`，反射宏运行时会登记它。`T` 和普通消息类型一样配标准入口：`shuttle_publisher #(T, C)`、`shuttle_mailbox #(T, C)::new(topic, ...)`、`shuttle_subscriber #(T)::sub*(pattern, sink)` 或 `shuttle_subscribe_bytes*(pattern, sink)`、`shuttle_requester #(TReq, TResp, CReq, CResp)` / 应答发布者的 `reply`。SV 入口从值类型参数经 `shuttle_type_tag #(T)::get()` 解析类型标签，不从实参接收；请求方的请求用 `TReq`、应答订阅用 `TResp`，编解码器参数不决定标签。原始字节入口没有类型过滤。跨语言 topic 两边用同一个拼写。引用类自带 `encode` / `decode`，所以 `C` 默认取 `T`；需要换一种编码方式时，再显式给出编解码器。
- sink 拿到原始 `byte payload[]`，调用 `shuttle_packer #(T)::unpack(payload)` 解码。清理钩子拿到同一份载荷，在钩子里解码。有类型的 mailbox 在 nonblocking 投递回调里内部解码，mailbox item 里存的就是 `T` 值（或对象句柄），读取方不需要再解。
- 需要处理多个类型标签的接收方用无类型 sink，按 `meta.type_tag` 选分支；原始 `shuttle_mailbox_bytes` 用原始字节入口注册，把每个类型标签的原始字节排进队列。有类型的 mailbox 在类型上只接收一种类型标签。不存在类型化引用 sink 家族，也没有引用专用的发布者、mailbox 或订阅入口。
- 反射消息里的字段直接用 `T` 当编解码器（`` `shuttle_field(obj, T) ``），不需要 typedef。请求 / 应答继续用普通的 `shuttle_requester`、普通 sink 和 `shuttle_publisher::reply`，句柄可以和普通数据一起放在字段里。
- `shuttle_codec_ref #(T)::free(obj)` 删除 `obj` 的绑定。等到在途帧都不再需要解出该对象后再调用。解码已释放的 id 时得到 `null`，并记一条 error，绝不静默指向别的对象；编码 `null` 会记一条 error 并写入 id `0`，id `0` 解码回 `null`。`shuttle_codec_ref #(T)::clear()` 删除 `T` 的全部绑定。没有 `alloc`、id→对象查找、id 表访问或查询用的 DPI 入口。用 `free` 这个名字是因为 VCS 2018.09 把 `release` 当保留字。

表、编码和解析都留在 `sv/shuttle/codec.svh`；broker 完全不认识引用，所以名字 ∩ 类型过滤、触发器、顺序和跨语言路由都与值帧相同。codec 生成走同一套反射机制，发布者、请求方、mailbox 和订阅代码里都没有引用专用分支。

### 枚举（SystemVerilog） {#enums}

`shuttle_codec_enum #(E)` 是枚举类型 `E` 的通用字段编解码器。直接把特化写进 `shuttle_field`：

```systemverilog
typedef enum logic [7:0] { ModeIdle = 8'h01, ModeRun = 8'hfe } mode_t;

class Cmd;
  mode_t mode;
  `shuttle_reflect_begin(Cmd)
    `shuttle_field(mode, shuttle_codec_enum #(mode_t))
  `shuttle_reflect_end
endclass
```

同一个特化要用多次时，typedef 只是省写。

编解码器用 `$bits(E)` 取宽度，按大端写出枚举的原始位模式，所以 8、16、32、64 位基类型都能用，负值也保留补码字节。基类型宽度不在这四档时会触发
`$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")`。解码用 `E'(bits)` 转回枚举，不检查结果是不是已声明的枚举成员。跨语言消息里，SV 枚举的基类型宽度必须和 C++ `std::underlying_type_t<T>` 一致。

枚举队列使用 `shuttle_codec_vec_enum #(E)`（等价于 `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`）。它先写大端 `u32` 元素个数，再经 `shuttle_codec_enum #(E)` 逐个写出元素，字节布局与 C++ 的 `std::vector<Enum>` 相同：

```systemverilog
class Batch;
  mode_t modes[$];
  `shuttle_reflect_begin(Batch)
    `shuttle_field(modes, shuttle_codec_vec_enum #(mode_t))
  `shuttle_reflect_end
endclass
```

## 整类型编解码

::: code-group

```cpp [C++]
template <typename T, typename Enable = void>
struct Codec {
  static constexpr bool available = false;
};

template <typename T>
inline constexpr bool has_codec_v = Codec<T>::available;

template <typename T>
std::vector<std::byte> encode(const T& v);

template <typename T>
T decode(const std::vector<std::byte>& bytes);

```

```systemverilog [SystemVerilog 反射宏生成]
localparam string type_tag = "T";
static function void encode(ref byte q[$], input T o);
static function void decode(const ref byte b[], ref int pos, ref T o);
```

:::

C++ 的 `Codec<T>` 是整类型的定制点。特化要提供 `available = true`、`encode(Writer&, const T&)` 和 `decode(Reader&)`。`has_codec_v<T>` 是编译期检查，`encode` / `decode` 对它做 `static_assert`。内置特化覆盖 `bool`、整数、浮点、字符串、枚举、`std::vector`、`std::array` 和已注册结构体。

公开消息入口和 mailbox 把值类型 `T` 与编解码器类型 `C` 分成两个模板参数：`Publisher<T, C>`、`subscribe<T, C>`、`Requester<TReq, TResp, CReq, CResp>`、`serve<TReq, TResp, CReq, CResp>`、`mailbox<T, C>`。`C` 默认是 `Codec<T>`，请求 / 应答入口的 `CReq` / `CResp` 默认是 `Codec<TReq>` / `Codec<TResp>`。内置、反射或自定义的编解码器会直接生效，带可用编解码器的类型不用写第二个参数，帧就能到达 SV 和字节订阅者。没有可用编解码器的类型仍可投递给 C++ 带类型订阅者；投递给 SV 或字节订阅者时则报 `PublishError`。要换一种编码方式，就把另一个编解码器写进 `C`。

C++ 的 `encode<T>(v)` 返回新的 `std::vector<std::byte>`。字符串超过 `UINT32_MAX` 字节或者 vector 元素数超过 `UINT32_MAX` 时抛 `PublishError`，消息分别是 `shuttle: string length exceeds uint32 length limit` 和 `shuttle: vector element count exceeds uint32 length limit`。内存分配失败照常抛 `std::bad_alloc`。`decode<T>(bytes)` 先默认构造 `T`，再从偏移 0 的游标解码，最后要求游标停在末尾；有多余字节就抛 `DecodeError("shuttle: trailing extra bytes after decode")`。截断读取、vector 计数超过剩余字节、没有合法表示的枚举值、畸形的嵌套消息都会抛 `DecodeError`。`std::string` 的声明长度超过 `remaining()` 时抛 `DecodeError("shuttle: string length exceeds remaining bytes")`。

按值类型参数化的入口都从对应的值类型解析类型标签：C++ 经 `TypeTag<T>`，SV 经 `shuttle_type_tag #(T)::get()`。原始字节入口没有类型过滤。完整规则见[类型标签](typetag.md)。

SV 侧的反射消息类遵循宏生成的编解码约定：可选的 `type_tag`、静态 `encode` 和 `decode`，以及内部的 `_codec_` 双模字段函数。框架通过所选编解码器 `C::encode` 打包，所以句柄类为 `null` 时不会解引用 `this`；没有显式给出 `C` 时，编解码器就是类本身。用 `shuttle_codec_begin(C, T)` 生成的类 `C` 在类外提供同样的 `encode` / `decode`，但不带 `type_tag`；用到它的入口要显式写出 `C`。`encode` / `decode` 与消息类共用同一份 `_codec_` 字段列表，手写的整对象编解码器可以调用它们，再在字段外包一层自己的帧格式。内置标量编解码器（`shuttle_codec_u8` … `shuttle_codec_string`）只提供 `encode` 和 `decode`；它们用作原生类型的显式编解码器，例如 `shuttle_publisher #(int, shuttle_codec_i32)`。

SV 的反射类不再生成 `unpack`。要把 payload 字节还原成值，统一写 `shuttle_packer #(T, C)::unpack`：`T` 是值类型，`C` 是编解码器类型；反射类省略 `C` 时默认取 `T`。`int v = shuttle_packer #(int, shuttle_codec_i32)::unpack(b);` 用显式编解码器解原生值，`UartTx tx = shuttle_packer #(UartTx)::unpack(b);` 用反射类自带的编解码器。packer 看不到类型标签。

通用 SV 编解码器 `shuttle_codec_enum #(E)`、`shuttle_codec_vec #(E, C)` 和 `shuttle_codec_ref #(T)` 直接作为 `C` 传入；跨 C++ 边界的枚举或手写类型需要用 `shuttle_register_type` 登记标签（见[类型标签](typetag.md)）。枚举的写法是：

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
typedef shuttle_codec_enum #(e8_t) e8_codec;
shuttle_publisher #(e8_t, e8_codec) pub = new("demo.enum");
e8_t v = shuttle_packer #(e8_t, e8_codec)::unpack(bytes);
```

`shuttle_publisher #(T, C)`、`shuttle_requester #(TReq, TResp, CReq, CResp)`、`shuttle_mailbox #(T, C)` 和 `shuttle_packer #(T, C)` 使用同一个编解码器类型。带类型的入口怎样取得类型标签，见[类型标签](typetag.md)。

## 反射宏

::: code-group

```cpp [C++]
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, MyCodec)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_REFLECT_END

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

```systemverilog [SystemVerilog]
`shuttle_reflect_begin(T)
  `shuttle_field(f, k)
  `shuttle_base(Base)
`shuttle_reflect_end

`shuttle_codec_begin(C, T)
  `shuttle_field(f, k)
  `shuttle_codec_base(Base, K)
`shuttle_codec_end
```

:::

C++ 的三段式 `SHUTTLE_REFLECT_BEGIN(Type)` / 字段条目 / `SHUTTLE_REFLECT_END` 写在 `Type` 完整定义之后的全局作用域。它生成可复用的字段列表编解码器 `FieldsCodec<Type>`，其中包含 `available = true`、`encode`、`decode_into` 和 `decode`，并把 `TypeTag<Type>` 特化成类型名的字符串形式（见[类型标签](typetag.md)）；当 `FieldsCodec<Type>` 可用时，普通的 `Codec<Type>` 接口也随之可用，除非用户另外提供显式的 `Codec<Type>` 特化。字段条目按声明顺序求值，由生成函数传入的 writer / reader 负责编解码。最多支持 64 个字段。

- `SHUTTLE_FIELD(field)` 使用 `Codec<std::decay_t<decltype(field)>>`。
- `SHUTTLE_FIELD_AS(field, MyCodec)` 改用 `MyCodec`；它可以是一个自定义字段编解码类，也可以是模板特化，例如 `shuttle::VectorCodec<std::uint16_t, MyCodec>`。
- `SHUTTLE_BASE(BaseType)` 经 `Codec<BaseType>` 编解码直接基类子对象；基类本身必须有编解码器。

`SHUTTLE_REFLECT(Type, fields...)` 等价于 `BEGIN` + 每个字段一个 `SHUTTLE_FIELD` + `END`。`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` 等价于 `BEGIN` + `SHUTTLE_BASE(BaseType)` + 每个字段一个 `SHUTTLE_FIELD` + `END`；它要求单一的公开基类，并至少列出一个自有字段。

字段的字节布局由它的编解码器决定，与 C++ 声明拼写无关。字段编解码器必须提供 `available`、`encode(Writer&, const F&)` 和 `decode(Reader&)`；编解码器缺失或不可用时在编译期失败。

SV 的反射块写在类体内，生成上面列出的消息类约定。块内各条目如下：

- `` `shuttle_field(field, codec) `` 指定一个编解码类，它暴露统一接口 `encode(ref byte q[$], input <type> v)` 和 `decode(const ref byte b[], ref int pos, output <type> v)`。内置标量和 vector 编解码器、它们的形参类型以及对应的 C++ 类型见共享的[内置编解码器](#built-in-codecs)。
- **vector** 使用带类型队列（`int unsigned samples[$]` 配 `shuttle_codec_vec_u32`）；字段声明必须和元素类型完全一致。通用形式是 `shuttle_codec_vec #(ElementType, ElementCodec)`：自定义类只要提供标准编解码接口，就写 `shuttle_codec_vec #(Inner, Inner)`；也可以传入自定义元素编解码器。`shuttle_codec_vec_u8` … `shuttle_codec_vec_string` 这些别名是通用编解码器的 typedef 预设；引用队列使用 `shuttle_codec_vec_ref #(T)`（即 `shuttle_codec_vec #(T, shuttle_codec_ref #(T))` 的预设）。
- **枚举** 直接把 `shuttle_codec_enum #(E)` 当成编解码器名；枚举队列使用 `shuttle_codec_vec_enum #(E)`（等价于 `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`），详见[枚举](#enums)。
- **`` `shuttle_base(Base) ``** 把直接基类子对象当作一个整体，经基类生成的 `encode` / `decode` 编解码；继承链可以组合。基类本身也必须用反射宏。
- **外部编解码器。** 无法修改源码的类（例如第三方类）把字段列表放到另一个类 `C` 里，用 `` `shuttle_codec_begin(C, T) `` 和 `` `shuttle_codec_end `` 包住。`C` 提供同样的 `encode` / `decode`，可以当字段编解码器，也可以传给 `shuttle_publisher` / `shuttle_packer` / `shuttle_requester` / `shuttle_mailbox` 的 `C` 参数，或当 `shuttle_codec_vec` 的元素编解码器。`shuttle_field` 读 `T` 的字段，这些字段必须对 `C` 可见（默认的 public 即可）。宏不生成也不登记 `type_tag`：需要可移植标签时，另外用 `` `shuttle_register_type `` 登记，或者接受 `$typename(T)` 回退。`` `shuttle_codec_base(Base, K) `` 经 `Base` 的编解码器 `K` 编解码直接基类子对象，`K` 可以是反射宏生成的，也可以是外部生成的。
- **上限与失败。** SV 的单字段宏没有参数个数上限，但对应的 C++ `SHUTTLE_REFLECT` 最多支持 64 个字段，并要求声明顺序一致。不能假定畸形数据总能安全解码：字符串长度超出数组会触发 `$fatal(1, "shuttle_codec: string length out of bounds")`；其他越界访问没有保护（编解码器只规定二进制布局，不负责校验所有输入）。目标句柄为 `null` 时，`decode` 会新分配一个对象。

- **VCS 2018.09 说明**（这些约束已体现在编解码器设计里）：`ref` 形参要求类型完全一致；`input`/`output` 形参按值拷贝，可以接受赋值兼容的实参；无类型形参不是泛型，会静默变成 1 位 `logic`；function 不能返回非压缩数组，所以 vector 编解码器写进 output 队列；多行宏体除最后一行外每行都要写反斜杠；类方法不能重载，所以引用回调使用不同名字 `invoke_ref` / `invoke_ref_nb` / `cleanup_ref`。

```systemverilog
class VendorCodec;
  `shuttle_codec_begin(VendorCodec, VendorMsg)
    `shuttle_field(code, shuttle_codec_u16)
    `shuttle_field(label, shuttle_codec_string)
  `shuttle_codec_end
endclass
```

## 自定义编解码器

一般消息用 `SHUTTLE_REFLECT` 就够，大多数用户不需要直接接触 `Writer` 或 `Reader`。手写 `Codec<T>` 特化时，这两个支撑类型会出现在 `encode(Writer&, const T&)` 和 `decode(Reader&)` 的签名里，特化代码用它们读写编码后的字节。整对象编解码器可以把字段列表交给 `FieldsCodec<T>::encode(w, obj)` 和 `FieldsCodec<T>::decode_into(r, obj)`，再在外部加上自己的帧头。SV 侧只要类提供 `static function void encode(ref byte q[$], input T v)` 和 `static function void decode(const ref byte b[], ref int pos, output T v)`，就能当作字段编解码器（`shuttle_field(field, MyCodec)`）或 `shuttle_codec_vec` 的元素编解码器；反射类的整对象编解码器在函数里调用 `T::encode(q, o)` 和 `T::decode(b, pos, o)`。

::: code-group

```cpp [C++]
template <>
struct shuttle::Codec<Framed> {
  static constexpr bool available = true;
  static const char* tag() { return "Framed"; }
  static void encode(shuttle::Writer& w, const Framed& obj) {
    w.u8(0xA5);
    shuttle::FieldsCodec<Framed>::encode(w, obj);
  }
  static Framed decode(shuttle::Reader& r) {
    if (r.u8() != 0xA5) throw shuttle::DecodeError("shuttle: bad Framed prefix");
    Framed obj{};
    shuttle::FieldsCodec<Framed>::decode_into(r, obj);
    return obj;
  }
};
```

```systemverilog [SystemVerilog]
class Xor8;
  static function void encode(ref byte q[$], input byte v);
    shuttle_codec_u8::encode(q, byte'(v ^ 8'h5a));
  endfunction
  static function void decode(const ref byte b[], ref int pos, output byte v);
    byte tmp;
    shuttle_codec_u8::decode(b, pos, tmp);
    v = byte'(tmp ^ 8'h5a);
  endfunction
endclass

class FramedCodec;
  static function void encode(ref byte q[$], input Payload v);
    shuttle_codec_u8::encode(q, 8'ha5);
    Payload::encode(q, v);
  endfunction
  static function void decode(const ref byte b[], ref int pos, output Payload v);
    byte prefix;
    shuttle_codec_u8::decode(b, pos, prefix);
    if (prefix != 8'ha5) $fatal(1, "bad FramedCodec prefix");
    Payload::decode(b, pos, v);
  endfunction
endclass
```

:::

只用于单个字段或容器元素时，C++ 的编解码器可以是只提供静态字段编解码接口的小类，不必特化 `Codec<T>`。

C++ 的 `Writer` 用 `u8`、`u16`、`u32`、`u64` 和 `raw` 按大端追加，`take` 取出已经累积的缓冲，之后 writer 可以继续复用。`reserve`、`size`、`buf` 只负责缓冲管理，codec 正确编码并不依赖它们。`Reader` 可以从字节 vector 或者指针加长度构造，用对应的方法消费字节流，并用 `eof`、`remaining` 检查游标。它不拥有输入存储，调用方必须在每次读取期间保持这段内存有效。每次读取先检查剩余长度再推进游标；检查失败抛 `DecodeError("shuttle: decode out of bounds (byte stream too short)")`，游标留在原处。这两种类型都不会挂起；`encode` 碰到协议长度上限时抛 `PublishError`。

## 示例

```cpp
struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

struct ExtendedTx : UartTx {
  std::string tag;
};
SHUTTLE_REFLECT_DERIVED(ExtendedTx, UartTx, tag)

// Type tag is "ExtendedTx"; default-constructible as required by decode.
std::vector<std::byte> bytes = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(bytes);
```

```systemverilog
class ExtendedTx;
  logic [31:0] addr;
  logic [31:0] data;
  string       tag;
  `shuttle_reflect_begin(ExtendedTx)
    `shuttle_field(addr, shuttle_codec_u32)
    `shuttle_field(data, shuttle_codec_u32)
    `shuttle_field(tag, shuttle_codec_string)
  `shuttle_reflect_end
endclass
```

## 失败

| 条件 | C++ | SystemVerilog |
|---|---|---|
| 读过末尾 / 嵌套值截断 | `Reader::*`、`decode<T>` 抛 `DecodeError` | 字符串长度超出数组触发 `$fatal`；其他越界访问没有保护 |
| 解码结束后仍有字节 | `DecodeError("shuttle: trailing extra bytes after decode")` | — |
| 字符串超过 `UINT32_MAX` 字节，或 vector 超过 `UINT32_MAX` 个元素 | `PublishError` | — |
| 类型没有编解码器 | 编译期 `static_assert` | — |
| 反射字段超过 64 个、字段缺少编解码器 | 编译期 | — |
| 派生类没有自有字段、基类非公开或是多继承、基类缺少编解码器 | 编译期 | — |
| 自定义字段或元素编解码器不可用 | 编译期 | — |
| 枚举基类型宽度不在 8/16/32/64 中 | — | `$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")` |

## 相关页面

- [类型标签](typetag.md)：逻辑类型标识、`TypeTag<T>` 和 SV 类型标签注册表。
- [C++ 参考](cpp.md)：头文件与 C++ 错误模型。
- [SystemVerilog 参考](sv.md)：package 单元与 SV 约定。

# 编解码 {#codec}

C++ 和 SystemVerilog 共用同一套二进制布局。跨语言的帧、字节订阅者读到的 payload、mailbox 里存的值，都按这套规则编码。每个类型都通过一个编解码器编码，编解码器与值类型分开：编解码器本身也是一个类型，负责把值写成字节、再从字节还原值。反射结构体或反射类按声明顺序列出字段，并给每个字段指定编解码器；手写的整对象编解码器可以包住这份字段列表，也可以完全替换它。无法修改定义的类可以用外部反射宏生成独立的编解码器类，把字段列表写在宏里。同一概念在两种语言里的写法并列如下。反射宏另见[反射宏](reflection.md)，消息类型标识见[类型标签](typetag.md)。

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

### 对象引用（SystemVerilog） {#object-references}

编解码默认按值携带数据：反射消息写入声明的字段，而指向活动对象的句柄不能这样复制。对象带有运行时状态和身份，对端要么没有这份状态，要么不能复制一份。`shuttle_codec_ref #(T)` 解决这个问题：它和 `shuttle_codec_u8` 一样是普通字段编解码器，把句柄写成 4 字节大端 `u32` id，解码时再把 id 还原成同一个句柄。id 表只存在于持有对象的 SV 侧；在帧里它就是一个携带 `u32` 的普通值帧，和 `logic [31:0]` 字段完全一样。它是编解码器，不是第二条消息通路。

这个编解码器的公开接口除了普通编解码方法，还带两个生命周期动词：

```systemverilog
class shuttle_codec_ref #(type T);
  static function void encode(ref byte q[$], input T v);
  static function void decode(const ref byte b[], ref int pos, output T v);
  static function void free(input T obj);
  static function void clear();
endclass
```

- `encode` 把句柄的 4 字节大端 id 写进帧；句柄为 `null` 时记一条 error，写入 id `0`。
- `decode` 读出 id 并解析成绑定的句柄。无人持有的 id（包括绑定已释放的 id）解析为 `null` 并记一条 error，绝不静默指向别的对象；id `0` 解码回 `null`。
- `free(obj)` 删除 `obj` 的绑定，等到在途帧都不再需要解出该对象后再调用；`clear()` 删除 `T` 的全部绑定。没有 `alloc`、id→对象查找、id 表访问或查询用的 DPI 入口。

要携带句柄，把 `shuttle_codec_ref #(T)` 显式作为编解码器参数 `C` 传给入口；类本身不需要生成编解码接口，也不需要反射宏：

```systemverilog
class FObj;
  int unsigned hist[$];      // 编码不携带的运行时状态
endclass

shuttle_publisher #(FObj, shuttle_codec_ref #(FObj)) pub = new ("demo.obj");
shuttle_mailbox #(FObj, shuttle_codec_ref #(FObj)) box = new ("demo.obj");
FObj obj = new ();
pub.publish_serial(obj);

// 原始字节读取方 / sink：FObj got = shuttle_packer #(FObj, shuttle_codec_ref #(FObj))::unpack(payload);
// 有类型的 mailbox 读取方：item.value 已经是解出的 FObj 句柄。
shuttle_mailbox_item #(FObj) item;
if (box.try_recv(item)) begin
  FObj got = item.value;
end
```

引用作为另一条消息的字段时，编解码器同样写 `shuttle_codec_ref #(T)`。句柄类要具备标准消息接口时，用 `shuttle_reflect_this(T)` 反射自身，整个对象都经这个编解码器编码，见[反射宏](reflection.md#systemverilog-reflection)。类型标签按普通值类型的规则解析，见[类型标签](typetag.md)。

句柄类在其余入口里没有任何特殊之处：`shuttle_codec_ref #(T)` 就是普通入口的 `C` 参数，sink 或清理钩子用同一个 `shuttle_packer #(T, C)` 解原始字节。请求 / 应答继续用普通的 `shuttle_requester`、普通 sink 和 `shuttle_publisher::reply`，句柄可以和普通数据一起传输。

对象引用队列使用 `shuttle_codec_vec_ref #(T)`（等价于 `shuttle_codec_vec #(T, shuttle_codec_ref #(T))`）。它先写大端 `u32` 元素个数，再经 `shuttle_codec_ref #(T)` 逐个写出元素，所以 `null` 元素写成 id `0`。把队列字段的编解码器设为它，或者把它写作队列入口的编解码器类型 `C`。

### 枚举（SystemVerilog） {#enums}

`shuttle_codec_enum #(E)` 是枚举类型 `E` 的通用编解码器：

```systemverilog
class shuttle_codec_enum #(type E = int);
  static function void encode(ref byte q[$], input E v);
  static function void decode(const ref byte b[], ref int pos, output E v);
endclass
```

把特化写在入口的编解码器类型参数 `C` 上，并登记可移植的类型标签：

```systemverilog
typedef enum logic [7:0] { ModeIdle = 8'h01, ModeRun = 8'hfe } mode_t;
typedef shuttle_codec_enum #(mode_t) mode_codec;
`shuttle_register_type(mode_t, "mode_t")

class ModeSink implements shuttle_sink_nb;
  mode_t last;
  virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
    last = shuttle_packer #(mode_t, mode_codec)::unpack(payload);
  endfunction
endclass

shuttle_subscription sub = shuttle_subscriber #(mode_t)::sub_nb("demo.mode", new ModeSink());
shuttle_publisher #(mode_t, mode_codec) pub = new ("demo.mode");
pub.publish_now(ModeRun);
```

同一个特化要用多次时，通过 typedef 可以简化表达。`shuttle_register_type` 这一行提供跨语言投递需要的可移植标签；只在 SV 内部使用的 topic 可以省略，使用 `$typename(T)` 回退值即可。

编解码器用 `$bits(E)` 取宽度，按大端写出枚举的原始位模式，所以 8、16、32、64 位基类型都能用，负值也保留补码字节。基类型宽度不在这四档时会触发
`$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")`。解码用 `E'(bits)` 转回枚举，不检查结果是不是已声明的枚举成员。跨语言消息里，SV 枚举的基类型宽度必须和 C++ `std::underlying_type_t<T>` 一致。

枚举队列使用 `shuttle_codec_vec_enum #(E)`（等价于 `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`）。它先写大端 `u32` 元素个数，再经 `shuttle_codec_enum #(E)` 逐个写出元素，字节布局与 C++ 的 `std::vector<Enum>` 相同。把队列字段的编解码器设为它，或者把它写作队列入口的编解码器类型 `C`。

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

SV 侧的反射消息类遵循[反射宏](reflection.md)生成的编解码约定：可选的 `type_tag`、静态 `encode` 和 `decode`；字段列表形式另外生成内部的 `_codec_` 双模字段函数。框架通过所选编解码器 `C::encode` 打包，所以句柄类为 `null` 时不会解引用 `this`；没有显式给出 `C` 时，编解码器就是类本身。用 `shuttle_reflect_external_begin(T, C)` 生成的外部编解码器类 `C` 提供同样的 `encode` / `decode`，宏还会写出 `C::type_tag` 并登记 `T` 的标签；用到它的入口要显式写出 `C`。`encode` / `decode` 与消息类共用同一份 `_codec_` 字段列表，手写的整对象编解码器可以调用它们，再在字段外包一层自己的帧格式。内置标量编解码器（`shuttle_codec_u8` … `shuttle_codec_string`）只提供 `encode` 和 `decode`；它们用作原生类型的显式编解码器，例如 `shuttle_publisher #(int, shuttle_codec_i32)`。

SV 的反射类不再生成 `unpack`。要把 payload 字节还原成值，统一写 `shuttle_packer #(T, C)::unpack`：`T` 是值类型，`C` 是编解码器类型；反射类省略 `C` 时默认取 `T`。`int v = shuttle_packer #(int, shuttle_codec_i32)::unpack(b);` 用显式编解码器解原生值，`UartTx tx = shuttle_packer #(UartTx)::unpack(b);` 用反射类自带的编解码器。packer 看不到类型标签。

通用 SV 编解码器 `shuttle_codec_enum #(E)`、`shuttle_codec_vec #(E, C)` 和 `shuttle_codec_ref #(T)` 直接作为 `C` 传入；跨 C++ 边界的枚举或手写类型需要用 `shuttle_register_type` 登记标签（见[类型标签](typetag.md)）。枚举的写法是：

```systemverilog
typedef enum logic [7:0] { E8_A = 8'h12, E8_B = 8'hfe } e8_t;
typedef shuttle_codec_enum #(e8_t) e8_codec;
shuttle_publisher #(e8_t, e8_codec) pub = new("demo.enum");
e8_t v = shuttle_packer #(e8_t, e8_codec)::unpack(bytes);
```

`shuttle_publisher #(T, C)`、`shuttle_requester #(TReq, TResp, CReq, CResp)`、`shuttle_mailbox #(T, C)` 和 `shuttle_packer #(T, C)` 使用同一个编解码器类型。带类型的入口怎样取得类型标签，见[类型标签](typetag.md)。

## 自定义编解码器

一般消息用[反射宏](reflection.md)就够，大多数用户不需要直接接触 `Writer` 或 `Reader`。手写 `Codec<T>` 特化时，这两个支撑类型会出现在 `encode(Writer&, const T&)` 和 `decode(Reader&)` 的签名里，特化代码用它们读写编码后的字节。整对象编解码器可以把字段列表交给 `FieldsCodec<T>::encode(w, obj)` 和 `FieldsCodec<T>::decode_into(r, obj)`，再在外部加上自己的帧头。SV 侧只要类提供 `static function void encode(ref byte q[$], input T v)` 和 `static function void decode(const ref byte b[], ref int pos, output T v)`，就能当作字段编解码器（`shuttle_field(field, MyCodec)`）或 `shuttle_codec_vec` 的元素编解码器；反射类的整对象编解码器在函数里调用 `T::encode(q, o)` 和 `T::decode(b, pos, o)`。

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

## 失败

| 条件 | C++ | SystemVerilog |
|---|---|---|
| 读过末尾 / 嵌套值截断 | `Reader::*`、`decode<T>` 抛 `DecodeError` | 字符串长度超出数组触发 `$fatal`；其他越界访问没有保护 |
| 解码结束后仍有字节 | `DecodeError("shuttle: trailing extra bytes after decode")` | — |
| 字符串超过 `UINT32_MAX` 字节，或 vector 超过 `UINT32_MAX` 个元素 | `PublishError` | — |
| 类型没有编解码器 | 编译期 `static_assert` | — |
| 自定义字段或元素编解码器不可用 | 编译期 | — |
| 枚举基类型宽度不在 8/16/32/64 中 | — | `$fatal(1, "shuttle_codec: enum base width must be 8, 16, 32 or 64 bits")` |

反射宏的上限和其余反射相关的编译期失败见[反射宏](reflection.md#limits-and-failures)。

## 相关页面

- [反射宏](reflection.md)：字段列表消息定义、生成的消息接口和外部编解码器。
- [类型标签](typetag.md)：逻辑类型标识、`TypeTag<T>` 和 SV 类型标签注册表。
- [C++ 参考](cpp.md)：头文件与 C++ 错误模型。
- [SystemVerilog 参考](sv.md)：package 单元与 SV 约定。

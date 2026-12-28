# 反射宏 {#reflection}

C++ 和 SystemVerilog 都用一份字段列表来定义值消息。反射宏把这份列表变成两样东西：编解码接口，以及可移植的类型标签。C++ 生成 `FieldsCodec<Type>` 并特化 `TypeTag<Type>`；SystemVerilog 生成静态 `encode` / `decode`（字段列表形式还生成内部 `_codec_` 字段函数），再把 `type_tag` 登记进注册表。字节布局见[编解码](codec.md)，标签的含义见[类型标签](typetag.md)。普通消息用反射宏定义；手写的整对象编解码器只使用编解码接口。

::: code-group

```cpp [C++]
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, MyCodec)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_BASE_AS(BaseType, MyCodec)
#define SHUTTLE_REFLECT_END

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

```systemverilog [SystemVerilog]
`shuttle_reflect_this(T)

`shuttle_reflect_begin(T)
  `shuttle_field(f, k)
  `shuttle_base(Base, K)
`shuttle_reflect_end

`shuttle_reflect_external_begin(T, C)
  `shuttle_field(f, k)
  `shuttle_base(Base, K)
`shuttle_reflect_external_end
```

:::

## C++ 反射 {#cpp-reflection}

C++ 的三段式 `SHUTTLE_REFLECT_BEGIN(Type)` / 字段条目 / `SHUTTLE_REFLECT_END` 写在 `Type` 完整定义之后的全局作用域。它生成可复用的字段列表编解码器 `FieldsCodec<Type>`，其中包含 `available = true`、`encode`、`decode_into` 和 `decode`，并把 `TypeTag<Type>` 特化成类型名的字符串形式（见[类型标签](typetag.md)）；只要 `FieldsCodec<Type>` 可用，普通的 `Codec<Type>` 接口也随之可用，除非用户另外提供显式的 `Codec<Type>` 特化。字段条目按声明顺序求值，由生成函数传入的 writer / reader 负责编解码。

- `SHUTTLE_FIELD(field)` 使用 `Codec<std::decay_t<decltype(field)>>`。
- `SHUTTLE_FIELD_AS(field, MyCodec)` 改用 `MyCodec`；它可以是一个自定义字段编解码类，也可以是模板特化，例如 `shuttle::VectorCodec<std::uint16_t, MyCodec>`。
- `SHUTTLE_BASE(BaseType)` 经 `Codec<BaseType>` 编解码直接基类子对象；基类本身必须有编解码器。
- `SHUTTLE_BASE_AS(BaseType, MyCodec)` 改用 `MyCodec`，不经过 `Codec<BaseType>`。基类的编解码器独立成类，或者同一个基类需要另一套布局时，用它指定。

`SHUTTLE_REFLECT(Type, fields...)` 等价于 `BEGIN` + 每个字段一个 `SHUTTLE_FIELD` + `END`。`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` 等价于 `BEGIN` + `SHUTTLE_BASE(BaseType)` + 每个字段一个 `SHUTTLE_FIELD` + `END`；它要求单一的公开基类，并至少列出一个自有字段。

字段的字节布局由它的编解码器决定，与 C++ 声明拼写无关。字段或基类的编解码器必须提供 `available`、`encode(Writer&, const T&)` 和 `decode(Reader&)`；编解码器缺失或不可用时在编译期失败。

## SystemVerilog 反射 {#systemverilog-reflection}

消息类的 SV 反射宏写在类体内，生成消息类约定：可选的 `type_tag`（自动登记，见[类型标签](typetag.md)）、静态 `encode` 和 `decode`；字段列表形式还生成内部的 `_codec_` 双模字段函数。外部形式用同一套字段列表块，在 `T` 之外生成整个编解码器类。框架通过所选编解码器 `C::encode` 打包，所以句柄类为 `null` 时不会解引用 `this`；没有显式给出 `C` 时，编解码器就是类本身。字段列表块内的条目如下：

- `` `shuttle_field(field, codec) `` 指定一个编解码类，它暴露统一接口 `encode(ref byte q[$], input <type> v)` 和 `decode(const ref byte b[], ref int pos, output <type> v)`。内置标量和 vector 编解码器、它们的形参类型以及对应的 C++ 类型见共享的[内置编解码器](codec.md#built-in-codecs)。
- **vector** 使用带类型队列（`int unsigned samples[$]` 配 `shuttle_codec_vec_u32`）；字段声明必须和元素类型完全一致。通用形式是 `shuttle_codec_vec #(ElementType, ElementCodec)`：自定义类只要提供标准编解码接口，就写 `shuttle_codec_vec #(Inner, Inner)`；也可以传入自定义元素编解码器。`shuttle_codec_vec_u8` … `shuttle_codec_vec_string` 这些别名是通用编解码器的 typedef 预设；引用队列使用 `shuttle_codec_vec_ref #(T)`（即 `shuttle_codec_vec #(T, shuttle_codec_ref #(T))` 的预设）。
- **枚举** 直接把 `shuttle_codec_enum #(E)` 当成编解码器名；枚举队列使用 `shuttle_codec_vec_enum #(E)`（等价于 `shuttle_codec_vec #(E, shuttle_codec_enum #(E))`），详见[枚举](codec.md#enums)。
- **`` `shuttle_reflect_this(T) ``** 把句柄类反射成对象引用。它写在类作用域，一条语句代替整个 `begin` / `end` 块，生成 `type_tag` 和标准的 `encode` / `decode` 接口，整个对象经 `shuttle_codec_ref #(T)` 编解码。它没有字段条目，也不能和 `shuttle_field` / `shuttle_base` 混用。
- **`` `shuttle_base(Base, K) ``** 把直接基类子对象当作一个整体，经基类的编解码器 `K` 编解码；继承链可以组合。基类自身用反射宏时把 `K` 写成 `Base`，用外部或手写编解码器时写对应的编解码器类。
- **外部编解码器。** 有些类不能改源码（例如第三方类）。这时在 module 或 package 作用域用 `` `shuttle_reflect_external_begin(T, C) `` 和 `` `shuttle_reflect_external_end `` 写出字段列表，宏会直接生成完整的编解码器类 `C`。`C` 自带 `type_tag`，按反射类的规则自动登记 `T` 的标签，并提供同样的 `encode` / `decode` 接口。它可以当字段编解码器，也可以传给 `shuttle_publisher` / `shuttle_packer` / `shuttle_requester` / `shuttle_mailbox` 的 `C` 参数，或当 `shuttle_codec_vec` 的元素编解码器。`shuttle_field` 读的是 `T` 的字段，所以这些字段必须对 `C` 可见（默认的 public 即可）。

```systemverilog
`shuttle_reflect_external_begin(VendorMsg, VendorCodec)
  `shuttle_field(code, shuttle_codec_u16)
  `shuttle_field(label, shuttle_codec_string)
`shuttle_reflect_external_end
```

## 上限与失败 {#limits-and-failures}

C++ 反射按声明顺序求值。可变参数简写 `SHUTTLE_REFLECT` 和 `SHUTTLE_REFLECT_DERIVED` 最多列出 64 个字段；三段式 `SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_REFLECT_END` 逐条写出字段，没有固定的字段数量上限。SV 的单字段宏同样没有参数个数上限；跨语言消息仍统一按字段声明顺序编码。字段列表形式的 `decode` 在目标句柄为 `null` 时新分配一个对象；`shuttle_reflect_this` 没有字段列表，句柄由引用编解码器解析，结果可以是 `null`。

| 条件 | 失败方式 |
|---|---|
| `SHUTTLE_REFLECT` 或 `SHUTTLE_REFLECT_DERIVED` 列出超过 64 个字段，或者字段缺少编解码器 | C++ 编译期 |
| 派生类没有自有字段、基类非公开或是多继承、基类缺少编解码器 | C++ 编译期 |
| 解码畸形数据：字符串长度超出数组 | SV 触发 `$fatal(1, "shuttle_codec: string length out of bounds")`；其他越界访问没有保护（编解码器只规定二进制布局，不负责校验所有输入） |

## VCS 2018.09 说明

`ref` 形参要求类型完全一致；`input`/`output` 形参按值拷贝，可以接受赋值兼容的实参；无类型形参不是泛型，会静默变成 1 位 `logic`；function 不能返回非压缩数组，所以 vector 编解码器写进 output 队列；多行宏体除最后一行外每行都要写反斜杠；类方法不能重载，所以引用回调使用不同名字 `invoke_ref` / `invoke_ref_nb` / `cleanup_ref`。

## 示例 {#example}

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

## 相关页面

- [类型标签](typetag.md)：逻辑类型标识、`TypeTag<T>` 和 SV 类型标签注册表。
- [编解码](codec.md)：内置编解码器、二进制布局、自定义编解码器和对象引用。
- [C++ 参考](cpp.md)：头文件和 C++ 错误模型。
- [SystemVerilog 参考](sv.md)：package 单元和 SV 约定。

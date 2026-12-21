# 编解码 {#codec}

**头文件：** `<shuttle/codec.hpp>`

每一帧只要跨语言边界、要投递给字节订阅者，或者要存进 mailbox，就必须可编码。类型映射和二进制布局与 SV 的 `sv/shuttle/codec.svh` 共用，见[编解码与二进制布局](../codec.md)；本页说明 C++ 的接口。

## 速览

- `Codec<T>` / `encode<T>` / `decode<T>` / `type_tag_of<T>`：整类型定制点及其便捷函数。
- `FieldsCodec<T>` + `SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_FIELD_AS` /
  `SHUTTLE_BASE` / `SHUTTLE_REFLECT_END`：生成可复用的字段列表编解码器。
- `VectorCodec<T, ElementCodec>` / `ArrayCodec<T, N, ElementCodec>`：元素编解码器是显式模板参数的容器编解码器。
- `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED`：常用字段写法的简写。

## Codec、编码与解码

```cpp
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

template <typename T>
std::string type_tag_of();
```

`Codec<T>` 是整类型的定制点。特化要提供 `available = true`、`encode(Writer&, const T&)` 和 `decode(Reader&)`。`has_codec_v<T>` 是编译期检查，`encode` / `decode` 对它做 `static_assert`。内置特化覆盖 `bool`、整数、浮点、字符串、枚举、`std::vector`、`std::array` 和已注册结构体。字段编解码器 token 也可以是单独一个类，只要暴露同样的 `available` / `encode` / `decode`；`SHUTTLE_FIELD_AS` 可以只为某个字段选择它。

`VectorCodec<T, ElementCodec, Alloc>` 和 `ArrayCodec<T, N, ElementCodec>` 是通用容器编解码器。`ElementCodec` 默认是 `Codec<T>`；`std::vector<T>` 和 `std::array<T, N>` 是这两个模板的预设。传入自定义元素编解码器时，每个元素都经它编码。

`encode<T>(v)` 返回新的 `std::vector<std::byte>`。字符串超过 `UINT32_MAX` 字节或者 vector 元素数超过 `UINT32_MAX` 时，抛 `PublishError`，消息分别是 `shuttle: string length exceeds uint32 length limit` 和 `shuttle: vector element count exceeds uint32 length limit`。内存分配失败照常抛 `std::bad_alloc`。

`decode<T>(bytes)` 先默认构造 `T`，再从偏移 0 的游标解码，最后要求游标停在末尾；有多余字节就抛 `DecodeError("shuttle: trailing extra bytes after decode")`。截断读取、vector 计数超过剩余字节、没有合法表示的枚举值、畸形的嵌套消息都会抛 `DecodeError`。`std::string` 的声明长度超过 `remaining()` 时抛 `DecodeError("shuttle: string length exceeds remaining bytes")`。

`type_tag_of<T>()` 在特化定义了 `tag()` 时返回它，否则返回 `typeid(T).name()`。只有 `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` 给出的标签可以移植：它是结构体名的字符串形式，SV 的 `type_tag` 必须和它一致才能跨语言投递。没有反射的类型仍可凭 `typeid` 拼写在纯 C++ topic 上工作，但这个拼写依赖编译器，不能用于跨语言边界。

## 反射宏

```cpp
#define SHUTTLE_REFLECT_BEGIN(Type)
#define SHUTTLE_FIELD(field)
#define SHUTTLE_FIELD_AS(field, CodecToken)
#define SHUTTLE_BASE(BaseType)
#define SHUTTLE_REFLECT_END(Type)

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

三段式 `SHUTTLE_REFLECT_BEGIN(Type)` / 字段项 / `SHUTTLE_REFLECT_END(Type)` 写在 `Type` 完整定义之后的全局作用域。它生成可复用的字段列表编解码器 `FieldsCodec<Type>`，其中包含 `available = true`、`tag = #Type`、`encode`、`decode_into` 和 `decode`；当 `FieldsCodec<Type>` 可用时，普通的 `Codec<Type>` 接口也随之可用，除非用户另外提供显式的 `Codec<Type>` 特化。字段项按声明顺序求值，并通过生成函数传入的 writer / reader 编解码。最多支持 64 个字段。

- `SHUTTLE_FIELD(field)` 使用 `Codec<std::decay_t<decltype(field)>>`。
- `SHUTTLE_FIELD_AS(field, CodecToken)` 改用 `CodecToken`；它可以是一个自定义字段编解码类，也可以是模板特化，例如 `shuttle::VectorCodec<std::uint16_t, MyCodec>`。
- `SHUTTLE_BASE(BaseType)` 经 `Codec<BaseType>` 编解码直接基类子对象；基类本身必须有编解码器。

`SHUTTLE_REFLECT(Type, fields...)` 等价于 `BEGIN` + 每个字段一个 `SHUTTLE_FIELD` + `END`。`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)` 等价于 `BEGIN` + `SHUTTLE_BASE(BaseType)` + 每个字段一个 `SHUTTLE_FIELD` + `END`；它要求单一的公开基类，并至少列出一个自有字段。

字段的字节布局由它的编解码器 token 决定，与 C++ 声明拼写无关。字段 token 必须提供 `available`、`encode(Writer&, const F&)` 和 `decode(Reader&)`；token 缺失或不可用时在编译期失败。

## 自定义 codec

一般消息用 `SHUTTLE_REFLECT` 就够，大多数用户不需要直接接触 `Writer` 或 `Reader`。手写 `Codec<T>` 特化时，这两个支撑类型会出现在 `encode(Writer&, const T&)` 和 `decode(Reader&)` 的签名里，特化代码通过它们读写编码后的字节。整对象编解码器可以把字段列表交给 `FieldsCodec<T>::encode(w, obj)` 和 `FieldsCodec<T>::decode_into(r, obj)`，再在外部加上自己的帧头：

```cpp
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

只用于单个字段或容器元素时，token 可以是只提供静态字段编解码接口的小类，不必特化 `Codec<T>`。

`Writer` 用 `u8`、`u16`、`u32`、`u64` 和 `raw` 按大端追加，`take` 取出已经累积的缓冲，之后 writer 可以继续复用。`reserve`、`size`、`buf` 只负责缓冲管理，写对一个 codec 并不依赖它们。`Reader` 可以从字节 vector 或者指针加长度构造，用对应的方法消费字节流，并用 `eof`、`remaining` 检查游标。它不拥有输入存储，调用方必须在每次读取期间保持这段内存有效。每次读取先检查剩余长度再推进游标；检查失败抛 `DecodeError("shuttle: decode out of bounds (byte stream too short)")`，游标留在原处。这两种类型都不会挂起；`encode` 碰到协议长度上限时抛 `PublishError`。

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

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Reader::*`、`decode<T>` | 读过末尾 / 嵌套值截断 | `DecodeError` |
| `decode<T>` | 解码结束后仍有字节 | `DecodeError("shuttle: trailing extra bytes after decode")` |
| `encode<T>` | 字符串超过 `UINT32_MAX` 字节，或 vector 超过 `UINT32_MAX` 个元素 | `PublishError` |
| `decode<T>` | 类型没有编解码器 | 编译期 `static_assert` |
| `SHUTTLE_REFLECT` | 字段超过 64 个、字段缺少编解码器 | 编译期 |
| `SHUTTLE_REFLECT_DERIVED` | 没有自有字段、基类非公开或是多继承、基类缺少编解码器 | 编译期 |
| `SHUTTLE_FIELD_AS` / `VectorCodec` / `ArrayCodec` | 字段或元素编解码器不可用 | 编译期 |

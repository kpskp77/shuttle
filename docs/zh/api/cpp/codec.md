# 编解码 {#codec}

**头文件：** `<shuttle/codec.hpp>`

每一帧只要跨语言边界、要投递给字节订阅者，或者要存进 mailbox，就必须可编码。这套编解码是 C++ 与 SV `sv/shuttle/codec.svh` 之间的逐字节契约。

## 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Writer` | 否 | — | `encode` 触发长度上限时抛 `PublishError` |
| `Reader` | 否 | — | 越界或畸形读取时抛 `DecodeError` |
| `Codec<T>` | 否 | — | 解码时抛 `DecodeError`；编译期看 `has_codec_v` |
| `encode<T>(v)` | 否 | — | `PublishError`（长度上限） |
| `decode<T>(bytes)` | 否 | — | `DecodeError`（截断 / 尾部多余 / 畸形） |
| `type_tag_of<T>()` | 否 | — | 不抛异常 |
| `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` | 否 | — | 编译期检查字段上限和字段类型 |

## 字节布局

字段按声明顺序编码，不带名称、标签或填充：

| 类型 | 编码 |
|---|---|
| `bool` | 一个字节，`0` 或 `1` |
| `u8` / `u16` / `u32` / `u64` | 对应宽度的大端无符号整数 |
| `i8` / `i16` / `i32` / `i64` | 对应宽度的大端二进制补码整数 |
| `float` / `double` | IEEE-754 位模式，大端 |
| `std::string` | 大端 `u32` 字节数，后跟字节内容 |
| `std::vector<T>` | 大端 `u32` 元素个数，后跟各元素的编码 |
| `std::array<T, N>` | 内联 `N` 个元素，不带长度前缀 |
| 枚举 | 按 `std::underlying_type_t<T>` 编码 |
| 嵌套的反射结构体 | 递归展开字段，不带长度前缀 |

`SHUTTLE_REFLECT` 最多支持 64 个字段。`SHUTTLE_REFLECT_DERIVED` 先经 `Codec<Base>::encode` 写基类子对象，再写派生类字段；只支持单一公开继承。继承链按 `Base` → `Derived` → `Leaf` 组合。没有自有字段的透传类型或者多继承类型，请手写 `Codec` 特化。

## 签名

```cpp
class Writer {
 public:
  void u8(std::uint8_t v);
  void u16(std::uint16_t v);
  void u32(std::uint32_t v);
  void u64(std::uint64_t v);
  void raw(const std::byte* p, std::size_t n);
  void reserve(std::size_t n);
  [[nodiscard]] std::size_t size() const noexcept;
  [[nodiscard]] const std::vector<std::byte>& buf() const noexcept;
  [[nodiscard]] std::vector<std::byte> take();
};

class Reader {
 public:
  explicit Reader(const std::vector<std::byte>& bytes);
  Reader(const std::byte* p, std::size_t n);
  [[nodiscard]] std::uint8_t u8();
  [[nodiscard]] std::uint16_t u16();
  [[nodiscard]] std::uint32_t u32();
  [[nodiscard]] std::uint64_t u64();
  void raw(std::byte* dst, std::size_t n);
  [[nodiscard]] bool eof() const noexcept;
  [[nodiscard]] std::size_t remaining() const noexcept;
};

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

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

## 契约

- **`Writer`** 按大端追加。`raw(p, n)` 从 `p` 拷贝 `n` 个字节，`p` 必须指向至少 `n` 字节的有效数组。`reserve` 只是容量提示。`take()` 把已累积的缓冲移出，之后 writer 可以复用。
- **`Reader`** 持有指向调用方存储的非拥有指针；调用方必须让这段存储在每次读取期间保持有效。每次多字节读取先检查剩余长度再移动游标；长度不足时抛 `DecodeError("shuttle: decode out of bounds (byte stream too short)")`，游标不前进。`raw(dst, n)` 把字节拷贝到 `dst`。`remaining() == 0` 时 `eof()` 为真。
- **`Codec<T>`** 是定制点。特化要提供 `available = true`、`encode(Writer&, const T&)` 和 `decode(Reader&)`。`has_codec_v<T>` 是编译期检查，`encode` / `decode` 对它做 `static_assert`。内置特化覆盖 `bool`、整数、浮点、字符串、枚举、`std::vector`、`std::array` 和已注册结构体。
- **`encode<T>(v)`** 返回新的 `std::vector<std::byte>`。字符串超过 `UINT32_MAX` 字节或者 vector 元素数超过 `UINT32_MAX` 时，抛 `PublishError`，消息分别是 `shuttle: string length exceeds uint32 length limit` 和 `shuttle: vector element count exceeds uint32 length limit`。内存分配失败照常抛 `std::bad_alloc`。
- **`decode<T>(bytes)`** 先默认构造 `T`，再从偏移 0 的游标解码，最后要求游标停在末尾；有多余字节就抛 `DecodeError("shuttle: trailing extra bytes after decode")`。截断读取、vector 计数超过剩余字节、没有合法表示的枚举值、畸形的嵌套消息都会抛 `DecodeError`。`std::string` 的声明长度超过 `remaining()` 时抛 `DecodeError("shuttle: string length exceeds remaining bytes")`。
- **`type_tag_of<T>()`** 在特化定义了 `tag()` 时返回它，否则返回 `typeid(T).name()`。只有 `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` 给出的标签可以移植：它是结构体名的字符串形式，SV 的 `type_tag` 必须和它一致才能跨语言投递。没有反射的类型仍可凭 `typeid` 拼写在纯 C++ topic 上工作，但这个拼写依赖编译器，不能用于跨语言边界。
- **`SHUTTLE_REFLECT(Type, fields...)`** 写在 `Type` 完整定义之后的全局作用域。它生成 `Codec<Type>` 特化：`available = true`、`tag = #Type`、按声明顺序编码、`decode` 返回默认构造的 `Type`。最多 64 个字段，每个字段类型自身必须有编解码器（内置或反射）。
- **`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)`** 同样写在两个定义之后的全局作用域，基类必须是单一公开基类。它先编码 `Codec<BaseType>::encode`，再编码列出的字段；解码先经 `static_cast<BaseType&>(obj)` 还原基类，再读自有字段。宏列表至少包含一个自有字段，空列表不是合法调用。
- 字段的字节布局由它的编解码器决定，与 C++ 声明拼写无关。对缺少编解码器的字段使用 `SHUTTLE_REFLECT`，编译期就会失败。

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
std::vector<std::byte> wire = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(wire);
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

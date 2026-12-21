# 编解码与二进制布局 {#codec}

**两边共用：** `<shuttle/codec.hpp>` 与 `sv/shuttle/codec.svh`

C++ 和 SystemVerilog 共用同一套二进制布局。跨语言的帧、字节订阅者读到的 payload、mailbox 里存的值，都按这套规则编码。各语言的接口分别见 C++ 编解码和 SystemVerilog 编解码两页；本页说明类型怎么对应、字节怎么排列。

## 类型映射 {#type-mapping}

| C++ 类型 | SV 字段编解码器 | SV 形参类型 | 二进制布局 |
|---|---|---|---|
| `std::uint8_t` / `std::uint16_t` / `std::uint32_t` / `std::uint64_t` | `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | `byte` / `shortint unsigned` / `int unsigned` / `longint unsigned` | 1 / 2 / 4 / 8 字节，大端无符号 |
| `std::int8_t` / `std::int16_t` / `std::int32_t` / `std::int64_t` | `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | `byte` / `shortint` / `int` / `longint` | 1 / 2 / 4 / 8 字节，大端补码 |
| `bool` | `shuttle_bool` | `bit` | 1 字节，`0` 或 `1` |
| `float` | `shuttle_f32` | `shortreal` | IEEE-754 32 位位模式，大端 |
| `double` | `shuttle_f64` | `real` | IEEE-754 64 位位模式，大端 |
| `std::string` | `shuttle_string` | `string` | 大端 `u32` 字节数，后跟字节内容 |
| `std::vector<T>` | `shuttle_vec #(E, C)`（元素类型和元素编解码器），或预设 `shuttle_vec_u32` / `shuttle_vec_string` / `shuttle_vec_enum #(E)` | 元素类型匹配的队列 `T x[$]` | 大端 `u32` 元素个数，后跟各元素的编码 |
| `std::array<T, N>` | 无内置对应，需自定义编解码器 | — | 内联 `N` 个元素，不带长度前缀 |
| 枚举 | `shuttle_enum #(E)` | 枚举的基类型 | 按底层类型的宽度编码 |
| 反射结构体 / 类 | 反射类 | 反射类 | 按声明顺序把字段内联展开，不带长度前缀 |

C++ 任意 1/2/4/8 字节整数都按宽度映射到对应的编解码器。跨语言消息应使用表中的固定宽度类型，避免依赖平台上的 `int`、`long` 宽度。SV 编解码器的形参只是载体：字段可以声明成同宽度、赋值兼容的任意类型，例如用 `logic [31:0]` 配 `shuttle_u32`，具体编码由编解码器决定。

内置编解码器和手写编解码器走同一套接口。C++ 侧的字段编解码器（token）提供 `available`、`encode(Writer&, const T&)` 和 `decode(Reader&)`；SV 侧的提供 `encode(ref byte q[$], input T v)` 和 `decode(const ref byte b[], ref int pos, output T v)`。字段可以用自定义 token 覆盖默认编解码器，通用容器编解码器（C++ 的 `VectorCodec` / `ArrayCodec`，SV 的 `shuttle_vec`）可以接收自定义元素编解码器；反射类型还会暴露生成的字段列表编解码器（C++ 的 `FieldsCodec<T>`，SV 的 `encode` / `decode`），手写的整对象编解码器可以直接包在它外面。

SV 还有对象引用字段编解码器 `shuttle_ref #(T)`：它把 4 字节大端 `u32` id 写进帧，再在 SV 侧解析回对象；引用队列使用 `shuttle_vec_ref #(T)`。它们没有 C++ 对应物，用法见 [SystemVerilog 编解码](sv/codec.md#object-references)。

## 布局规则

- 字段按声明顺序编码，不带字段名、标签或填充。
- 整数按宽度使用大端字节序；有符号数用补码；`bool` 占一个字节，值为 `0` 或 `1`。
- `float` / `double` 使用 IEEE-754 位模式，大端。
- 字符串先写大端 `u32` 字节数，再写字节内容；vector 先写大端 `u32` 元素个数，再写各元素的编码。
- `std::array<T, N>` 内联写 `N` 个元素，不带长度前缀。
- 枚举按底层类型的宽度编码；嵌套的反射值递归内联展开，不带长度前缀。
- 继承先排基类子对象，再排派生类字段；继承链按 `Base` → `Derived` → `Leaf` 组合。
- 反射类型标签是结构体名或类名的字符串形式，不写进 payload 字节；两边必须使用同一种拼写。
- 两边字段的声明顺序、编解码器和宽度必须一致。C++ 的 `SHUTTLE_REFLECT` 最多支持 64 个字段；SV 宏没有参数个数上限，但跨语言消息受 C++ 侧的上限约束。
- 枚举在 SV 侧的基类型宽度必须等于 C++ 的 `std::underlying_type_t<T>` 宽度。`shuttle_enum #(E)` 支持 8、16、32、64 位基类型。
- SV 反射宏使用 `{>>{...}}` 按声明顺序打包，不使用 `{<<{...}}`。

## 相关页面

- [C++ 编解码](cpp/codec.md)
- [SystemVerilog 编解码](sv/codec.md)

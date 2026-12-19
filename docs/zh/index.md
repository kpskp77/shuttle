---
layout: home

hero:
  name: shuttle
  text: 面向 EDA 仿真的类型化 pub-sub 框架
  tagline: C++ 与 SystemVerilog 共用一个 broker，后端可选 SV-DPI 或 SystemC。
  actions:
    - theme: brand
      text: 开始使用
      link: /zh/getting-started
    - theme: alt
      text: 概念
      link: /zh/concepts
    - theme: alt
      text: API 参考
      link: /zh/api/
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/shuttle

features:
  - title: 一个 broker，两种语言
    details: C++ 与 SystemVerilog 经同一个 broker、同一套类型标签和同一套投递语义发布、订阅。跨边界的帧由 svdpi 后端搬运。
  - title: 每次投递都有结果
    details: 每个目标都会落到一个终态。subscriber_count、finished 和失败列表直接回答发生了什么，不用猜。
  - title: 入口由注册决定
    details: 注册时就定下回调能不能消耗仿真时间。publish_now、publish_serial、publish_ordered、publish_unordered 只负责调度，不会替调用者挑入口。
  - title: 并发原语由 weave 提供
    details: 任务、时间、事件和取消都来自 weave。shuttle 不自带时钟、调度器或线程，也不加锁。
---

## 从哪里开始

- [开始使用](/zh/getting-started)：安装 xmake 包、编译 SV 包，再让两个后端各跑一遍。
- [概念](/zh/concepts)：执行模型、topic 与类型标签、四种发布方式、终态、撤销，以及术语表。
- [常见任务](/zh/recipes)：第一帧、等待、请求/应答、mailbox、trigger、撤销和挂死诊断。
- [API 参考](/zh/api/)：C++ 头文件与 SystemVerilog 包，列出签名，也点出契约里最容易误读的地方。
- [架构](/zh/architecture)、[后端](/zh/backends)与[定位](/zh/positioning)：broker 为什么长成这样，后端对核心承担哪些义务，以及 shuttle 把哪些工作留给别的工具。

仓库的 [README](https://github.com/kpskp77/shuttle/blob/main/README_zh.md) 是门面：一句话定位、快速开始，以及最快的安装路径。

---
layout: home

hero:
  name: shuttle
  text: Typed publish-subscribe framework for EDA simulation
  tagline: One broker for C++ and SystemVerilog, on top of weave.
  actions:
    - theme: brand
      text: Getting started
      link: /getting-started
    - theme: alt
      text: Concepts
      link: /concepts
    - theme: alt
      text: API reference
      link: /api/
    - theme: alt
      text: GitHub
      link: https://github.com/kpskp77/shuttle

features:
  - title: One broker, two languages
    details: C++ and SystemVerilog publish and subscribe through the same broker, the same type tags, and the same delivery semantics. The SV external language interface carries frames across the boundary.
  - title: Delivery is countable
    details: Every target of every frame lands in exactly one terminal state. subscriber_count, finished, and the failure list answer what happened without guesswork.
  - title: The callback decides the shape
    details: A registration fixes whether a callback may consume simulation time. publish_now, publish_serial, publish_ordered, and publish_unordered schedule delivery, but never pick an entry for you.
  - title: Orchestration belongs to weave
    details: Tasks, time, events, and cancellation are weave's. Shuttle adds no time source, no scheduler, no thread, and no lock.
---

## Where to start

- [Getting started](/getting-started) — install the xmake package, compile the SV package, run both simulation backends.
- [Concepts](/concepts) — the execution model, topics and type tags, the four publish flavors, terminal states, and revocation.
- [Recipes](/recipes) — first frame, waiting, request/response, mailbox, triggers, revocation, and hang diagnosis.
- [API reference](/api/) — the C++ headers and the SystemVerilog package, signatures plus the part of the contract most often misread.
- [Architecture](/architecture), [external interfaces](/xlang) and [positioning](/positioning) — why the broker is shaped this way, what an external language interface owes it, and what shuttle leaves to other tools.

The repository [README](https://github.com/kpskp77/shuttle) is the storefront: the pitch, a quick start and the shortest install path.

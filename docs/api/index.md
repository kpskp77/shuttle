# API reference

Shuttle exposes the same messaging primitives in C++ and SystemVerilog. Most API semantics are
identical across the two languages; only declaration syntax differs. The reference is therefore
organized by concept, not by language: each topic page explains the shared behavior once and shows
the C++ and SystemVerilog spellings side by side.

Both halves share topic names, type tags, ordering, frame metadata and terminal-state accounting, and
the `sv` external language interface carries frames across the language boundary. The behavior rules are in
[Concepts](../concepts.md) and [Architecture](../architecture.md).

## Topic pages

- [Publishing and subscribing](publish.md) — subscriptions, frame metadata, publishers, publication
  handles, revocation, batch waits and introspection.
- [Triggers](triggers.md) — delayed starts, C++ `Trigger` / `Gate`, SV trigger kinds, custom SV
  triggers, and RTL signal trigger factories.
- [Mailbox](mailbox.md) — a queued subscription for receiving frames, capacity and overflow
  policies, and closing.
- [Request and response](requester.md) — `Requester` / `shuttle_requester`, `RequestHandle` / `shuttle_request_handle`,
  responders, correlation and cancellation.
- [Type tags](typetag.md) — logical type identity, `TypeTag<T>`, SV type tag registry and registration.
- [Reflection macros](reflection.md) — field-list reflection in C++ and SystemVerilog, generated message
  surface and external codecs.
- [Codecs and binary layout](codec.md) — built-in codecs, binary layout, custom codecs and object
  references.

Each page documents the behavior of its symbols: where they may be called from, whether they
suspend, whether cancellation or revocation can reach them, which failures they report, and how the
counters then read. Examples pin the intended use.

## Language maps

- [C++ headers](cpp.md) — header layering, every public header and the C++ exception hierarchy.
- [SystemVerilog package units](sv.md) — package units, public classes and SV conventions.

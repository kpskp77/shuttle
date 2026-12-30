# Diagnostics and logging

Shuttle sends every diagnostic through [simlog](https://github.com/kpskp77/simlog). C++ and SystemVerilog write to the same named
loggers, so their lines interleave in simulation order and one level rule covers both halves. The
design rationale is in [Architecture](../architecture.md).

## Logger names

Every logger name starts with `shuttle.`. Each module owns one logger, and a level rule can target
the whole tree or a single module. All eight names live on the C++ side; SystemVerilog writes to
five of them (`shuttle.pub`, `shuttle.sub`, `shuttle.trigger`, `shuttle.mailbox` and
`shuttle.requester`). The remaining three are C++-only.

| Logger | Covers |
| --- | --- |
| `shuttle.broker` | type binding, single-target delivery |
| `shuttle.sub` | subscription lifecycle from both languages: register, unsubscribe, retired deliveries |
| `shuttle.dispatch` | scheduling: units, chain handoffs, completion, recorded failures, timed waits |
| `shuttle.pub` | publish entries (C++ and the shared external facade) and publication wait; SV accepted and rejected publish-now |
| `shuttle.trigger` | trigger races; SV trigger built from a dead edge |
| `shuttle.svdpi` | the SV DPI surface and its private bridge/registry hooks |
| `shuttle.mailbox` | overflow, receive timeout, close — both languages |
| `shuttle.requester` | requests, reply demultiplexing, stale replies, closed handles, responders |

Logger names are stable and are what `SIMLOG_LEVEL` matches. The accessors under
`shuttle::detail` are internal; users control diagnostics through `SIMLOG_LEVEL`.

## Log levels

Shuttle writes at three levels:

| Level | Meaning |
| --- | --- |
| `error` | A failure the caller might otherwise miss: failed registration, background publish failure, `wait_done` timeout or failure, batch wait or quiesce timeout or failure, mailbox decode or free errors, and `fire()` on a built-in trigger. |
| `debug` | Lifecycle and failure-diagnosis events: subscriber registration and removal, type binding, publication completion and recorded failures. |
| `trace` | Hot bookkeeping paths: per-frame delivery, chain handoffs and wait outcomes. |

The default level is `info`, so `error` lines print without configuration while `debug` and `trace`
are off until explicitly enabled. A self-wait is diagnosed before the first blocking point and
ends the run through `weave::fatal`; no log level represents it. Fatal is reserved for runs that
cannot continue, such as a corrupt payload whose length exceeds its buffer.

## Controlling output

Set the `SIMLOG_LEVEL` environment variable before starting the simulation. Simlog reads it once,
when the first logger is created, and keeps the result for the rest of the process. The accepted
level names are `trace`, `debug`, `info`, `warn`, `err`, `critical` and `off`; the default is
`info`.

A bare level sets the global level. Comma-separated `module=level` entries set per-module rules:
`*` matches any sequence of characters, matching is case-sensitive, and the most specific matching
rule wins (an exact name, then more literal characters, then the rule written later). Modules with
no matching rule use the global level. An invalid entry is ignored with a notice on stderr.

```bash
SIMLOG_LEVEL="shuttle*=debug"                              # all shuttle loggers at debug
SIMLOG_LEVEL="shuttle.dispatch=trace"                      # scheduling detail only
SIMLOG_LEVEL="shuttle*=debug,shuttle.dispatch=trace"       # debug everywhere, trace for scheduling
SIMLOG_LEVEL="shuttle*=off"                                # silence shuttle loggers
```

Under the `svdpi` backend, simlog writes through the simulator, so the lines appear in the
simulator log (`simv -l`). Under the `systemc` backend, they go to standard output. Lines carry
the simulation timestamp and the fixed `[time][logger][level] message` layout.

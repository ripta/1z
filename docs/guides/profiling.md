# Profiling 1z Programs

1z has two profiling paths. The interpreter collects per-word wall-time samples
and can emit them directly as a pprof profile. AOT-compiled binaries carry no
built-in sampler, so they are profiled with an external native profiler whose
output is then converted to pprof. Both paths end at the same tooling: `go tool
pprof` and the flamegraph, call-graph, and source-annotation views it drives.

## Interpreter Profiling

Run any program under `--profile` to collect a per-word wall-time sample buffer
and print a flat table when the program exits:

```
./zig-out/bin/1z --profile program.1z
```

The table is sorted by total time, highest first:

```
=== Word Profile (top 20 by total time) ===
  Word                   Calls    Total time     Self time   Time/call
  parse-line                42       1.20ms         840us        28us
  tokenize                   1       1.80ms         600us       1.80ms
  ...
```

The columns are:

- **Calls** -- how many times the word was dispatched.
- **Total time** -- inclusive wall time, counting time spent inside words the
  word called. A recursive word can exceed the program's wall time here.
- **Self time** -- exclusive wall time, with time spent in directly-called words
  subtracted out.
- **Time/call** -- total time divided by calls.

`--profile-top=N` caps the table at `N` rows. The default is 20.

### Emitting a pprof Profile

`--profile-out=FILE` writes the same sample buffer as a gzipped pprof profile.
It implies `--profile`, so the flat table still prints to stdout. The two
outputs go to different sinks, so they never conflict:

```
./zig-out/bin/1z --profile-out=program.pb.gz program.1z
```

pprof output is gzipped binary protobuf. It cannot share stdout with the
program's own output. So it needs a file destination.

## Opening a pprof Profile

The `.pb.gz` file is a gzipped `profile.proto`. Every pprof-consuming tool reads
it. With Go's `pprof`:

```
go tool pprof program.pb.gz
```

From there, `top` lists the hottest words, `web` renders a call graph, and
`list <word>` annotates a word's callers. The profile carries two sample types:

- **wall** in nanoseconds -- each sample's exclusive self-time. This is the
  default axis, so tools open on the time-weighted view.
- **calls** as a count -- one per recorded interval.

Each interval is one pprof sample whose stack is the word's full ancestor chain,
leaf-first. pprof derives the cumulative and flat views from those stacks. Flat
wall time is self time. Cumulative wall time is total time. The count axis gives
direct versus on-stack call counts. This covers all three columns of the
flat table, plus the call-graph structure the table cannot show.

## Concurrent and Task Profiling

The collector attaches to every context, not just the main one. Each spawned or
detached task records into its own sample buffer. When a task is reaped, its
buffer is drained onto the owning worker, and at pool teardown every worker's
buffers are merged into the export. So a `--profile` run of a concurrent program
sees the task bodies, not just the accept loop or the main context.

The flat table sums all task work into one whole-program view. The pprof profile
keeps each task separable through per-sample labels:

- **task** -- the numeric task id. Spawned task ids start at 1; the main context
  is task 0.
- **task_name** -- the `spawn-named` name, when the task has one. The main
  context is named `main`.
- **worker** -- the owning worker id.

Filter by a label to isolate one task. For a server that runs each connection
handler in a task named `handler`:

```
go tool pprof -tagfocus=task_name=handler program.pb.gz
```

`go tool pprof -tags program.pb.gz` lists every label value and its share of
samples, so you can spot which task or worker dominates before drilling in.
Filter the main context by `task_name=main`: pprof's tag views treat a
zero-valued numeric label as unset, so the main context's `task=0` and
`worker=0` do not appear under the `task` and `worker` tags.

## Profiling JIT-Compiled Code

Under `--compile=hybrid` or `--compile=eager`, `--profile` gives a row to every
word the interpreter runs. It also gives a row to every word that compiled code
calls back into the interpreter for, and to every native that compiled code
calls through a helper. Two kinds of call have no row. One is a compiled word
calling another compiled word. The other is a primitive that codegen emits
inline, which makes no call. Inlined primitives include the stack words (`dup`,
`drop`, `swap`, `over`), arithmetic, comparisons such as `=`, `if`, and the
iterator operations such as `#each`. Their time folds into the nearest timed
ancestor.

So the call count of `=`, `if`, or `dup` under `--compile=eager` can be lower
than under `--compile=off`. The difference is the calls that compiled code
inlined.

The table ends with a note that says so, and it prints only when compiled code
ran. An interpreter-only run prints no note. The pprof file carries no note.

Each callback and each native call from compiled code pays two timestamps while
profiling. Code compiled with `--profile` off pays no timestamps. The timestamps
add overhead and distort compiled time. To sample code without that cost, use an
external sampler with `--jitdump-dir=DIR`. That flag writes a symbol map so
`samply` and `perf` name the compiled words. See
[Sampled Profiles of JIT-Compiled Code](jit-symbols.md).

## Counting Callbacks Into the Interpreter

Compiled code calls back into the interpreter for words it cannot compile, and
compiled bodies sometimes bail and rerun in the interpreter. Bail stats count
both. Turn them on with `--bail-stats`, or with `ONEZ_BAIL_STATS=1`. The flag
overrides the variable in both directions, so `--bail-stats=false` turns stats
off when the variable is set. The variable takes `1` or `0`.

```sh
1z run --compile=hybrid --bail-stats program.1z
ONEZ_BAIL_STATS=1 ./program
```

The report goes to stderr when the program ends. It has one section per kind:
interpreter fallback calls, native calls, quotation runs (compiled and
interpreted), word bails, and quotation bails. The call and run sections list the
callees or origins with their counts, the callers with their counts, and the top
20 caller-to-callee pairs. Words are named `module/word`, or by the bare name for
a word with no module. Rows sort by count, then by name. A `--profile` row uses the display name, such as
`ltrim`, so strip the module from a bail-stats name such as `strings/ltrim` to
match the two. Each section says which
tiers it covers, so a zero means none were made. A callback made by an inlined
body is charged to the word it was inlined into.

A quotation is named by its origin: `<word>/quot@<line>:<column>`, the word it
was written in and the position of its `[`. A quotation written outside any word
is named `<top-level:file>/quot@<line>:<column>`. `curry` gives its product the
origin of the quotation it was built from, so a curried rule keeps its own row.
`compose` lists the origins of both halves in order, joined by ` + `. A body no
origin names is listed as `<unknown origin>`. Origins are recorded only while bail
stats are on.

A quotation run is counted when it starts under a callback from compiled code,
by any path: a call, a combinator such as `each`, or an iterator operation. The
run is charged to the compiled word whose callback started it. The run section
for compiled code covers AOT quotation functions, and the interpreted section
covers every other body. A bail is counted as a bail by the quotation's origin,
and its rerun counts as one interpreted run.

What the sections cannot see:

- The protocol-bounded dispatch helpers are not counted.
- The iterator operations are not counted as native calls. A quotation one of them
  runs is counted as a quotation run.
- An AOT binary counts its generic natives and its interpreter fallbacks as
  callbacks. A call to a direct native wrapper is not a callback, though a
  quotation it runs is counted.
- A quotation function run through `jitCallValue` is not counted in any tier.
- A branch of `if` or a `call` in tail position continues its caller's loop and
  is not counted.
- A bare quotation, one that is not a closure, copied across a task boundary has
  a new body, so it is listed as `<unknown origin>`. A closure carries its origin
  across, and so does a quotation literal that captures a local, which becomes a
  closure when it is pushed.
- An AOT binary loads the prelude before it reads `ONEZ_BAIL_STATS`, so prelude
  quotations have no origin there.
- A bail inside a direct chain of compiled words is charged to the word the
  interpreter or the program's entry called.

Code compiled while bail stats or `--profile` were on routes its native calls,
quotation calls, and iterator operations through counting helpers. Code compiled
with both off is unchanged.

A spawned task counts into its own counters, and they are merged into the report
when the task is reaped. A program that ends with `sys-exit` reports too.
When `sys-exit` runs inside a task, the report covers the tasks that the calling
worker still tracks. Tasks running on other workers are left out, because their
counters are written without a lock. A lock on every callback would distort the
measurement. Only the commands that run a program read the variable and the
flag: `run`, `eval`, `repl`, and `test`. `check` rejects the flag, and the other
commands ignore the variable.

An AOT binary takes no flags, so `ONEZ_BAIL_STATS=1` is its only switch.
Freestanding AOT builds have no environment and no stderr, so they have no bail
stats. The C API reads no environment variable. An embedder turns stats on with
`onez_set_bail_stats`, and the report prints when `onez_deinit` runs.

`make bail-stats FILE=program.1z` AOT-compiles the file and runs it with stats
on. `make bail-stats-hybrid FILE=program.1z` runs it under `--compile=hybrid`.

## Profiling AOT Binaries

`1z build` produces a native executable with no built-in pprof emitter. Profile
it the way you would any native binary. Use an external sampling profiler, then
convert the result to pprof.

The AOT binary carries verbatim 1z word names in its native symbol table, so the
samples land on names like `parse-json?` rather than mangled C identifiers. See
[AOT Symbol Names for Profilers](aot-symbols.md) for how that naming works and
for the per-tool platform gotchas -- `perf_event_paranoid`, `CAP_PERFMON` /
`CAP_SYS_ADMIN`, the macOS debugger entitlement, and the ELF `@` symbol-collapse
-- which apply unchanged here.

### `perf` -> pprof

On Linux, record with `perf` and a call-graph, then hand the `perf.data` to
Google's `perf_data_converter`:

```
perf record -F 99 -g -- ./program
perf_to_profile -i perf.data -o program.pb
go tool pprof program.pb
```

`perf record -F 99 -g` samples at 99 Hz with call stacks. `perf_to_profile` (the
`perf_data_converter` tool) turns the `perf.data` into a pprof profile that
`go tool pprof` opens directly.

### `samply`

`samply` is a sampling profiler that records on both Linux and macOS and opens
its own Firefox Profiler view:

```
samply record -- ./program
```

`samply load` reopens a saved profile. [AOT Symbol Names for
Profilers](aot-symbols.md) documents the `--save-only` and
`--unstable-presymbolicate` flags and the sidecar it writes.

### Privilege and Target Caveats

The external path works only where a sampler can attach to the process. That is
not always the case:

- **Privilege-denied environments.** A locked-down container, a CI runner, or a
  production sandbox may deny `perf_event_open`, ptrace, or the debugger
  entitlement. No external sampler can attach there. The per-tool privilege
  requirements are in [AOT Symbol Names for Profilers](aot-symbols.md).
- **Freestanding targets.** A bare-metal, no-OS AOT binary -- the class built by
  the [Bare-Metal AOT Builds](bare-metal.md) path -- has no operating-system
  profiler to attach at all.

In both cases the AOT binary is currently not profilable, since the only AOT
profiling path is the external native one. For the interpreter path and the
overall build pipeline, see [Execution and Compilation
Modes](execution-modes.md) and [Ahead-of-Time Compilation](aot.md).

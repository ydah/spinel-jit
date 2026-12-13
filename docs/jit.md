# The JIT of Fluxpinel

This document describes the JIT of Fluxpinel: how the interpreter
finds its hot methods, and how spinel makes native code of them. The
design document (Japanese, "01 JIT", second edition) has the reasons and
the prior art. This document has the parts that are built, the status of
the parts that are not, and the numbers.

## Three layers

| Layer | What it does | Status |
|---|---|---|
| 1 | The interpreter records each def: its calls and the kinds of its arguments. `xpin promote` proposes the files for `native_root` and the RBS types of the next build. | done (M0) |
| 2, static | `xpin build` with `jit = "static"` compiles native variants of the hot methods of the profile into the kernel. The interpreter calls a variant when the kinds of the arguments match. | done (M1) |
| 2 | The variants go in a shared object that the interpreter loads at start, from a cache. A variant can take an object of a class of the kernel and call its methods in C. | done (M2, and the second half of layer 2) |
| 3 | The interpreter compiles a variant while the program runs, in a child process, and loads it. | done (M3) |

## Milestones

| Milestone | Steps of the procedure | Status | Checks |
|---|---|---|---|
| M0 | A1-A7 | done | `make test`, `make test-jit`, `make test-xpin`, `make test-host`, `make regress` |
| M1 | B2, C1, C2, B5, B6 | done | the checks of M0, and the JIT-forced run of `make test-jit` |
| M2 | B1, B3, B4, B7, B8, B9 | done | the checks of M1, the run of `make test-jit` on the shared object, and `test/jit.rb` |
| M3 | layer 3 | done | the checks of M2, and the online checks of `test/jit.rb` |
| - | the second half of layer 2 (the classes of the kernel) | done | the JIT-forced run of `make test-host` |

The JIT is on the branch `fluxpinel-jit` of ydah/spinel, and Fluxpinel
builds on the spinel of the same tree. That spinel is the branch
`jit-kernel-iface` (`a6767fcca`, on the master of matz/spinel
`08c8b1274`): the units of spinel (`units-runtime`, `units-iface`) and
two fixes of spinel: `spinel iface` and the handler of `loop`
([spinel-workarounds.md](spinel-workarounds.md)). A spinel with no units
builds Fluxpinel as before, with layer 2 static only: the Makefile reads
off `lib/libspinel_rt_mt_unithost.a` (`FX_UNITS`) and
`bin/spinel-iface` (`FX_IFACE`), and `kit.conf` tells `xpin` (`units=`,
`iface=`).

## Layer 1: the profile

`FLUXPINEL_PROFILE=PATH` makes the interpreter record each method of a
def (`src/jit.c`). A `%p` in `PATH` is the id of the process. At the exit
of the process, `PATH` gets one JSON object:

```json
{"version":1,"methods":[
{"file":"/app/lib/score.rb","line":2,"name":"score","owner":"Score","module":true,
 "singleton":true,"calls":600,"varied":false,
 "rows":[{"args":["Integer","Float"],"ret":"Float","count":600}]}
]}
```

- A row is a combination of the kinds of the arguments, with its count
  and the kind of its return value. A method keeps the 8 most common
  rows. A ninth combination, or more than 8 arguments, makes it
  `varied`.
- A kind is one of `nil`, `bool`, `Integer`, `Float`, `String`,
  `Symbol`, the kinds of Array and Hash (`Array[Integer]`, ...,
  `Array[untyped]`, `Hash[untyped, untyped]`, ...), `(bignum)`,
  `(range)`, `(proc)`, `(class)`, `(kernel object)` (an object of a
  class of the kernel), `(object)` (an object of a class of the
  program) and `(other)`. A name with no parenthesis is also its RBS
  type. The interpreter makes each Array a `Array[untyped]` and each Hash
  a `Hash[untyped, untyped]`; a typed one comes from the kernel.
- Each def counts its calls in any case. The count costs no time that a
  run can measure (see "Numbers").

`xpin profile [NAME] [-- ARG...]` runs the program as `xpin run` does,
with the profile on, and adds the profile of the run to
`.fluxpinel/profile.json`. The run starts no build.

`xpin promote [--min N] [--write]` reads the profile and proposes:

1. the files of the methods with N calls or more (1000 by default), as
   candidates for `native_root`. A file that spinel refuses is left out, with
   the places that spinel refuses (as `xpin check FILE` shows them).
2. an RBS file in `sig/` for each candidate. A parameter or a return
   whose kind was always one gets that type; any other gets `untyped`.
3. the lines `require_relative` that the file of `native_root` lacks, as a diff.

It writes nothing without `--write`. spinel trusts an RBS type and does
not check it: a value of another kind is read as the declared type
(`docs/rbs-extract.md` of spinel). A profile shows what the runs saw, not
what the program can do. Read the types before the build.

`rbs = "sig"` in `[fluxpinel]` of `spin.toml` makes `xpin build` pass
`--rbs sig` to spinel.

## Layer 2, static: native variants in the kernel

```toml
[fluxpinel]
jit = "static"
```

With this setting and a profile, `xpin build` makes a unit of native
variants (`lib/fluxpinel/xpin/jit.rb`) and compiles it with the kernel.

1. It takes each method with 1000 calls or more (1 with
   `FLUXPINEL_JIT=force`).
2. It leaves out a method that a variant cannot run as the def does
   (the list is below), and writes the reason to
   `build/xpin/work/jit_left_out.txt`.
3. For each of the 4 most common rows of a method, the unit has one
   singleton method of the module `FxJit`: the body of the def, with an
   inline RBS type of the row (`#: (Integer) -> Integer`).
4. spinel and the C compiler check the unit. A method at a line that
   they refuse is left out, and the check runs again.
5. `FxJit.jit_table` tells the interpreter the file, the line and the
   name of the def of each variant.

At start, the interpreter reads the table (`fx_jit_init`). A def of the
program at that file and line gets its variants (`fx_jit_attach`). A
call of the def whose arguments have the kinds of a variant runs the
variant with no walker lock (`fx_jit_try`), as a call of a method of the
kernel does. Any other call walks the def.

A variant takes self first (`__self`), then the arguments of the def. A
method goes in only when:

- its parameters are required ones, and it is not a method of a
  refinement or of an anonymous class;
- its body does not read a cvar, a global, a constant of the program,
  `__FILE__` or `__method__`, has no lambda, and does not call `eval`,
  `send`, `binding`, `define_method`, `rand` or their kin;
- each argument of the row is an `Integer`, a `Float`, a `String`, a
  `Symbol`, `true` or `false`, an `Array` or a `Hash` (the variant gets
  the same object: the interpreter makes each Array an `Array[untyped]`
  and each Hash a `Hash[untyped, untyped]`), or an object of a class of
  the kernel (see "The classes of the kernel").

The body is rewritten where it needs the interpreter:

- `self` is `__self`; an ivar is `Fluxpinel.jit_ivar(__self, "@a")`, and
  its write `Fluxpinel.jit_ivar_set`.
- A call with no receiver is a method of the unit with one variant (see
  below), `loop`, `catch` or `throw`, or else a call of the interpreter
  on `__self`: `Fluxpinel.jit_self(__self, "name", [args], OFFSET, VCALL)`.
  `puts` and `raise` go this way too, so the interpreter makes their
  output and their backtrace.
- A call on a value stays in C only when the value is surely a builtin
  one (`Jit#klass`): an argument of a builtin kind, a literal, a local
  that only such values reach, or what a builtin method answers for one.
  The name must be a method of the builtin classes, and not a name that
  the program defines on them. Any other call goes to the interpreter:
  `Fluxpinel.jit_send(recv, "name", [args], OFFSET)`. spinel knows no
  method of the program, so this is how an object of the program gets
  its own `==`, `to_s` or `each`.
- `yield` and `block_given?` stay. A call with a block runs the variant
  with the block (`fx_extm_invoke_block` with the entry of the unit).
- A variant that calls the interpreter, or yields, runs in a frame of
  its method (`fx_jit_framed`): the backtrace, `super`, `method_missing`,
  `caller_locations` and the mark of a NameError are those of the def.
  `OFFSET` is the byte offset of the call in the file, which names the
  line of the frame (`fx_trace_node`).

Left out: a call of the interpreter inside a block of the body (the
frame of a block of C has no trace), and a call with a block on a value
of the program. A yield inside a block stays (`loop { yield }`).

### Calls between variants, and a new def

A call of another method of the unit reads the row of its variant first:

```ruby
(Fluxpinel.jit_ok(3) != 0 ? FxJit.j3_step(__self, i) : Fluxpinel.jit_call(3, __self, [i], 1, __self, 120))
```

`Fluxpinel.jit_ok` and `Fluxpinel.jit_call` are functions of the
interpreter (`kernel/fluxpinel.rb`). `jit_call` walks the def, in a frame
of the caller (row 1, offset 120). Only a def of the top level or of a
module calls a variant so, and only a callee that runs in no frame of
its own. A def of a name takes back the variants of the other defs of
that name, and the variants whose bodies call them, by the index of the
calls (`fx_jit_redefined`). The next call walks the new def, and a loop
in a variant that is running calls the new def from its next round. A
def in a builtin class (`Integer#+`) or in a class of the kernel takes
back every variant: spinel compiled those calls as C.

### FLUXPINEL_JIT

| Value | Effect |
|---|---|
| `off` | The interpreter loads no unit and does not read the table: it runs as with no JIT. |
| `force` | `xpin build` and `xpin jit compile` take each method with one call. At exit, the interpreter tells on stderr how many calls ran a variant, and the count of units. |
| `online` | Layer 3 in a binary that was not built with `jit = "online"`. |
| unset | The default: the variants of the table and of the cache run. |

### The JIT-forced run

`make test-jit` runs `test/m2` and `test/m3` once with a profile, makes a
unit of each method that ran (`tools/jit_gen.rb`), makes a host build with
the unit, and runs the tests again on it with `FLUXPINEL_JIT=force`. The
output must be that of CRuby 4.0. This is the analog of
`SPINEL_GC_STRESS`: the rare path runs at each call. Each method of the
unit is also a small program that spinel compiles with types that the
profile gives, so the run is a test of spinel too. With units, the same
methods go to a shared object in the cache of the host build of
`test/kernel/app.rb`, and the tests run again on it.

On `fluxpinel-jit`, the unit has 358 variants of 344 methods of the tests (61
of 56 before the variants took self). `build/jit/jit.txt` lists each
method that is left out, with the reason.

`make test-host` runs the same on the host build: its unit uses the
interface of the kernel, and `test/host/jit_kernel.rb` has defs that
take objects of the kernel.

### Found in spinel

The forced run found places where spinel does not do what this needs.
[spinel-workarounds.md](spinel-workarounds.md) lists each one, with a
reproducer and what the JIT does instead. One example: `case v
in ... in "" then ...` with `v` a `Float` wrote C that did not compile
(W1), until spinel fixed it.

## Layer 2: a cache of shared objects (M2)

```toml
[fluxpinel]
jit = "offline"
```

The kernel of the binary is the root of the units of spinel
(`--unit-root`): the functions of Fluxpinel, then the file of `native_root`.
The binary links the threaded runtime of a unit host whole and exports
it, so a unit that `dlopen` loads calls the runtime of the binary.

- The cache: `$FLUXPINEL_JIT_CACHE`, `$XDG_CACHE_HOME/fluxpinel/jit` or
  `~/.cache/fluxpinel/jit`, then the id of the kernel of the binary (a
  hash of its C). A new build has a new directory, so a unit of another
  kernel never loads. The directory has mode 0700.
- At start, the binary loads each `fxjitBASE.so` of its directory whose
  owner is the user and that no other user can write (B4). `BASE` is the
  class id base of the unit, above the classes of the kernel. A unit
  that does not load is skipped.
- `xpin build` compiles the profile to a unit when the project has one.
  `xpin jit compile [--min N]` does it again, and `xpin jit clear`
  removes the units. `xpin jitd` takes the profiles of the runs
  (`FLUXPINEL_PROFILE=.fluxpinel/runs/%p.json`) and compiles each time
  one comes; `--once` runs one round (B7).
- A package can ship a `profile.json` of its methods: `xpin add` and
  `xpin build` add it to the profile of the project (B3).
- A row of the table names the FNV-1a hash of the text of its def, so an
  edited def gets no variant from an old unit.
- A unit has each hot method; a new compile writes a new unit and removes
  the old ones (B8, compaction). `FLUXPINEL_JIT_UNITS` bounds the units
  that load (16 at most).

### The classes of the kernel

With `spinel iface` (`iface=1` in `kit.conf`), `xpin build` writes the
interface of the classes of the kernel (`KernelIface`,
`lib/fluxpinel/xpin/kernel_iface.rb`) to the directory of the binary in
the cache, as `kernel.iface`. Each compile of a unit reads it:

- spinel compiles the unit with `--use kernel.iface`: the classes of
  the kernel get the ids that the kernel gives them, and a call of one
  of their methods goes to the thunk of the table of the kernel
  (`fxkernel_ext_methods`, which the binary exports).
- The profile names the class of an object of the kernel as its kind
  (`FxKernel::Counter`), and a row of that kind is a row of a variant.
- A call of a method of the interface on such an object, or on its
  class (`Acc.new`), stays in C. Any other goes to the interpreter.

The kernel is the root, which spinel does not compile against an
interface, so the interface comes from the C of the kernel and
`spinel --emit-rbs` (W3, W4 and W5 of spinel-workarounds.md).

## Layer 3: compile while the program runs (M3)

```toml
[fluxpinel]
jit = "online"
```

The binary keeps a profile. Each 1024 calls of a def, the walker looks
at the hot defs: a def with `FLUXPINEL_JIT_HOT` calls (1000 by default)
and no variant starts a compile in a child process. The child is the
binary itself on `lib/fluxpinel/xpin/jit_online.rb`, with
`FLUXPINEL_JIT=off`. It compiles each hot method of the profile to a new
unit in the cache and removes the old units. When the child is done, a
thread of the binary opens the unit (the first `dlopen` of a file takes
up to a second on macOS), and the walker then attaches it to the defs
that the program has. The next call of such a def runs the variant. A
run that has no C compiler tells it once, and goes on with the units of
the cache.

## What the JIT does not do

- A method with optional, rest, keyword or block parameters.
- A call of the interpreter inside a block of the body: the method
  walks.
- A variant does not push a frame when it calls no method of the
  interpreter, so an exception that the runtime raises in it (a
  `ZeroDivisionError`) has no line of the def in its backtrace.
- A unit of the cache is checked by its owner, its mode and the id of
  the kernel; `Spinel::Unit.load` of spinel (a check of the manifest)
  is not used yet.

## The oracle

`make oracle` on `fluxpinel-jit` (spinel `a6767fcca`): of 14322 tests,
11771 agree, 3 aot_differs, 1 shared_differs, 1082 fx_differs, 1
all_differ (`raise_frame_builtin`), 30 fx_crash. The Fluxpinel of
`a6767fcca` before the JIT, on the same spinel and with `TZ=UTC`, gives
a wrong answer on each of the 1082 fx_differs, on the all_differ and on
23 of the fx_crash. The 7 fx_crash left (timeouts of `tools_*`,
`gc_start_keywords` and two `trap_*` tests) and the shared_differs
(`trap_runs_outside_signal_handler`) ran under a load of more than 100
on 12 cores; run again, they agree on the JIT build, and the shared_differs
fails on the build before the JIT too. The 3 aot_differs are the AOT
side (spinel tools that timed out), where Fluxpinel agrees. So no
difference comes from the JIT.

On the pin before (`320c1c4eb`), of 14067 tests 11618 agreed and each of
the 1041 fx_differs differed on the Fluxpinel of `c37cf0644` too.

## Differences from the procedure

- `FX_M_JIT` is a def with a table (`FxMethod.jit`), not a kind of its
  own. The ten places that read the def of a method (`arity`,
  `parameters`, `source_location`, ...) thus need no change, and a new
  def is a new `FxMethod` with no table.
- The unit is made in Ruby (`lib/fluxpinel/xpin/jit.rb`, with prism),
  not in `src/jit.c`. `xpin build` runs in the interpreter, which has
  prism, and the rewrite of the calls is a rewrite of source text.
- The compile of layer 3 runs in a child process that is the binary
  itself on a Ruby file (`jit_online.rb`), not in a thread of the
  process: the generator is Ruby, and a failure of spinel or of the C
  compiler stays out of the program.
- The key of the cache is a hash of the C of the kernel (`FX_JIT_ID`),
  which changes with the kernel, the spinel and the flags.
- The interface of the kernel is written from the C of the kernel and
  `--emit-rbs`, as spinel compiles no root against an interface (W5 of
  spinel-workarounds.md).

## Numbers

Apple M-series, macOS 26, Apple clang 21, spinel `c37cf0644`. The median
of 3 to 5 runs.

| Program | Fluxpinel, no JIT | Fluxpinel, `jit = "static"` | CRuby 4.0.10 | CRuby 4.0.10 `--yjit` |
|---|---|---|---|---|
| `fib(32)` (`bench/fib`) | 0.78 s | 0.03 s | 0.24 s | 0.13 s |
| logq `errors.rb`, 1M lines | 0.75 s | 0.75 s (no method goes in) | 2.16 s | - |
| logq `per_row_block.rb`, 1M lines | 1.5 s | 1.5 s (no method goes in) | 2.16 s | - |

- The count of calls of layer 1: `fib(32)` takes 0.79 s before and
  0.78 s after (median of 5), so the count costs less than the noise.
- `fib(32)` with the JIT: the walker calls the variant once, and the
  variant calls itself in C. The integers of a binary of `xpin build`
  are boxed (`--int-overflow promote`), so a raise-mode build would be
  faster still.
- logq: the queries and the DSL use `method_missing`, `define_method`
  and `instance_eval`, so no method of them goes in. The design
  document expects this: a block for each row is a later step.
- The build of the fib project takes 10 s; the unit adds about a second.

### On `fluxpinel-jit`

spinel `a6767fcca`, the same machine, with other builds running (a load
of 14 to 20 on 12 cores). The median of 5 runs (7 for logq).

| Program | `FLUXPINEL_JIT=off` | with the unit of the cache | CRuby 4.0.10 |
|---|---|---|---|
| `fib(32)` (`bench/fib.rb`, `jit = "offline"`) | 0.84 s | 0.10 s | 0.48 s |
| logq `errors.rb`, 1M lines (`examples/logq`, `jit = "offline"`) | 0.89 s | 0.91 s | 1.76 s |
| logq `per_row_block.rb`, 1M lines | 1.72 s | 1.67 s | 1.90 s |

- logq is an `xpin` project now (`native_root = "lib/logq.rb"`): its
  loops over the rows are native code with or without the JIT. 2
  methods of `dsl.rb` go in the unit; the other 8 are left out for the
  reasons below. The two columns are the same within the noise.

### Layers 2 and 3

spinel `320c1c4eb` (the pin), the same machine, with other builds
running (a load of 10 to 30 on 12 cores), so these are coarse. The
median of 3 to 9 runs.

| Program | `FLUXPINEL_JIT=off` | with the unit of the cache | CRuby 4.0.10 |
|---|---|---|---|
| `fib(32)` (`bench/fib.rb`, `jit = "offline"`) | 1.04 s | 0.07 s (the first run after the compile: 0.06 s) | 0.35 s |
| `bench/render.rb 1 400` | 0.52 s | 0.05 s | 0.11 s (`--yjit` 0.08 s) |
| `bench/render.rb 4 400` | 0.47 s | 0.05 s | 0.11 s (`--yjit` 0.08 s) |
| logq `errors.rb`, 1M lines | 1.03 s | 0.92 s | 2.16 s |
| logq `per_row_block.rb`, 1M lines | 2.03 s | 1.92 s | 2.33 s |

- Start: `fluxpinel -e ''` takes 0.02 to 0.05 s with and without a unit
  in the cache. The binary is 4.7 MB (4.66 MB with no units).
- macOS checks a new shared object at its first `dlopen`: 9 s for the
  unit of logq on this machine under load, and 0.01 s at each later
  start. `xpin build`, `xpin jit compile` and `xpin jitd` thus start the
  binary once after they write a unit, and pay the check there. Layer 3
  opens the unit in a thread, so the program does not wait for it.
- `bench/render.rb`: four threads that walk `page` take turns on the
  walker lock, so four threads are no faster than one. With the unit,
  `page`, `row` and `cell` are variants that call each other in C, and
  the run is shorter than the start of a thread, so the count of threads
  does not show.
- logq: 2 methods of `dsl.rb` go in, and run once each; the others take
  optional parameters, a block on a value of the program, or a method of
  the kernel that its interface does not have (`jit.txt`). The block of
  `per_row_block.rb` is not a def, so it walks. Thus logq is the same
  with and without the unit, within the noise of the machine.
- Layer 3 (`bench/fib_loop.rb`, `jit = "online"`): a round of `fib(25)`
  takes 50 to 250 ms while it walks. After 20 to 36 rounds the child has
  compiled the unit, and a round takes 1.3 to 2.5 ms.

# The JIT of Fluxpinel

This document describes the JIT of this repository: how the interpreter
finds its hot methods, and how spinel makes native code of them. The
design document (Japanese, "01 JIT", second edition) has the reasons and
the prior art. This document has the parts that are built, the status of
the parts that are not, and the numbers.

## Three layers

| Layer | What it does | Status |
|---|---|---|
| 1 | The interpreter records each def: its calls and the kinds of its arguments. `xpin promote` proposes the files for `aot` and the RBS types of the next build. | done (M0) |
| 2, static | `xpin build` with `jit = "static"` compiles native variants of the hot methods of the profile into the kernel. The interpreter calls a variant when the kinds of the arguments match. | done (M1) |
| 2 | The variants go in a shared object that the interpreter loads at start, from a cache. | waits for a threaded unit host runtime in spinel (M2) |
| 3 | The interpreter compiles a variant while the program runs, in a child process, and loads it. | waits for layer 2 |

## Milestones

| Milestone | Steps of the procedure | Status | Checks |
|---|---|---|---|
| M0 | A1-A7 | done | `make test`, `make test-jit`, `make test-xpin`, `make test-host`, `make regress` |
| M1 | B2, C1, C2, B5, B6 | done | the checks of M0, and the JIT-forced run of `make test-jit` |
| M2 | B1, B3, B4, B7, B8, B9 | blocked: needs a threaded unit host runtime in spinel (see below) | - |
| M3 | layer 3 | blocked: needs M2 | - |

### What M2 waits for

The unit mode of spinel is on the branch `units-runtime` of
ydah/spinel (`f417f74a8`, on the pin `c37cf0644`). A unit loaded with
`dlopen` calls the runtime of the host, which links
`lib/libspinel_rt_unithost.a` whole. That archive is built without
`SP_THREADS`, and units with threads are not tested yet. Fluxpinel links
the threaded runtime (`libspinel_rt_mt.a`, `-DSP_THREADS`): its walker
lock and its threads need it. M2 thus needs, in spinel, a threaded
variant of the unit host runtime and a test of a unit in a threaded
host. Then the pin moves to that branch, and B1, B3 and B4 load the unit
of layer 2 static as a shared object.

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
   candidates for `aot`. A file that spinel refuses is left out, with
   the places that spinel refuses (as `xpin check FILE` shows them).
2. an RBS file in `sig/` for each candidate. A parameter or a return
   whose kind was always one gets that type; any other gets `untyped`.
3. the lines `require_relative` that the file of `aot` lacks, as a diff.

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

A method goes in only when:

- it is a method of the top level or of self (`def self.m`), with
  required parameters only;
- its body does not read self, an ivar, a cvar, a global, a constant of
  the program, the block of the call, `__FILE__` or `__method__`, and
  does not call `eval`, `send`, `binding`, `define_method`, `rand` or
  their kin;
- each call with no receiver is a function of Kernel (`puts`, `raise`,
  `format`, ...) or a method of the unit with one variant;
- the arguments and the return value of the row are `Integer`,
  `Float`, `String`, `Symbol` or `bool` (the return can be `nil` too).
  A variant thus never gets a copy of an Array or a Hash.

### Calls between variants, and a new def

A call of another method of the unit reads the row of its variant first:

```ruby
(Fluxpinel.jit_ok(3) != 0 ? FxJit.j3_step(i) : Fluxpinel.jit_call(3, [i]))
```

`Fluxpinel.jit_ok` and `Fluxpinel.jit_call` are functions of the
interpreter (`kernel/fluxpinel.rb`). A def of a name takes back the
variants of the other defs of that name, and the variants whose bodies
call them, by the index of the calls (`fx_jit_redefined`). The next call
walks the new def, and a loop in a variant that is running calls the new
def from its next round. A def in a builtin class (`Integer#+`) takes
back every variant: spinel compiled the operators of a variant as C.

### FLUXPINEL_JIT

| Value | Effect |
|---|---|
| `off` | The interpreter does not read the table: it runs as with no JIT. |
| `force` | `xpin build` takes each method with one call. At exit, the interpreter tells on stderr how many calls ran a variant. |
| unset | The default: the variants of the table run. |

### The JIT-forced run

`make test-jit` runs `test/m2` and `test/m3` once with a profile, makes a
unit of each method that ran (`tools/jit_gen.rb`), makes a host build with
the unit, and runs the tests again on it with `FLUXPINEL_JIT=force`. The
output must be that of CRuby 4.0. This is the analog of
`SPINEL_GC_STRESS`: the rare path runs at each call. Each method of the
unit is also a small program that spinel compiles with types that the
profile gives, so the run is a test of spinel too.

On the pin of this repository, the unit has 61 variants of 56 methods of
the tests. The other methods are left out: most of the methods of the
tests are instance methods (`build/jit/jit.txt` lists each one with the
reason).

### Found in spinel

The forced run found one place where spinel writes C that does not
compile. `case v in ... in "" then ...` with `v` a `Float` (or a
`Symbol`) compares a `double` with a `char *`:

```ruby
#: (Float) -> String
def self.kind(v)
  case v
  in Integer | Float => n if n > 100 then "big"
  in "" then "empty"
  else "other"
  end
end
```

The C compiler rejects `_t1 == ((char *)...)`. The check of the unit
leaves the method out, so the build goes on. This is a candidate for an
issue of spinel, with this program as the reproducer.

## What M1 does not do yet

- Instance methods, and methods that read self or an ivar.
- Arguments of Array and Hash: the interpreter makes them
  `Array[untyped]` and `Hash[untyped, untyped]`, and a variant must get
  the same object, not a copy.
- A call of a method of the program that is not in the unit
  (`Fluxpinel.call`): the method is left out instead.
- Blocks: a method that yields, or that a call gives a block, walks.
- A new variant at run time: a method that the profile did not see is
  compiled at the next `xpin build`.

## Differences from the procedure

- `FX_M_JIT` is a def with a table (`FxMethod.jit`), not a kind of its
  own. The ten places that read the def of a method (`arity`,
  `parameters`, `source_location`, ...) thus need no change, and a new
  def is a new `FxMethod` with no table.
- The unit is made in Ruby (`lib/fluxpinel/xpin/jit.rb`, with prism),
  not in `src/jit.c`. `xpin build` runs in the interpreter, which has
  prism, and the rewrite of the calls is a rewrite of source text.
- The repository is a copy of `fluxpinel/` of spinel, made with
  `git filter-repo --subdirectory-filter fluxpinel` and the history of
  the repository before the merge (README).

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

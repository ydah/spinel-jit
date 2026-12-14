# Workarounds of spinel

This file lists each place where this repository goes around a problem
that spinel should fix, instead of fixing it in spinel. Add an entry
each time a new workaround goes in, and remove the workaround when the
fix reaches the branch.

The JIT is on the branch `fluxpinel-jit` of ydah/spinel. Its spinel is
that of `a6767fcca` (the branch `jit-kernel-iface`: a merge of
`units-iface` `2dc324f684`, which has the master of matz/spinel
`08c8b1274`). Each reproducer below was run on it, and on a build of
`08c8b1274` alone. `S` is the spinel checkout, the directory above
`fluxpinel/`.

| ID | Title | Status |
|---|---|---|
| W1 | `case/in` with a String pattern on a Float or Symbol emits C that does not compile | fixed upstream in `0102de4496` (PR #14623); workaround removed in `0e5366a150` |
| W2 | The init of a unit sets the runtime hooks of the process | fixed on the fork branch `units-runtime` in `f96f977a0`; the workaround is gone |
| W3 | An interface cannot start at class id 0 | open |
| W4 | `--ext-class all` with `--use` reopens an imported class | open |
| W5 | The root of the units cannot own an interface | open |
| W6 | A break out of a block that the value of `loop` yields to ends the process | open upstream (it still fails at `ad36eaca95`); fix proposed in ydah/spinel#18 and matz/spinel#15286; fixed on the fork branch `jit-kernel-iface` in `fc3c57347`, so the workaround is gone |

## W1: `case/in` with a String pattern on a Float or Symbol emits C that does not compile

- Seen at: `c37cf0644` (matz/spinel), up to `fc3c57347`.
- Symptom: spinel writes `_t1 == ((char *)...)` with `_t1` a `double`, and
  the C compiler stops.
- Reproducer (`w1.rb`):

  ```ruby
  #: (Float) -> String
  def kind(v)
    case v
    in Integer | Float => n if n > 100 then "big"
    in "" then "empty"
    else "other"
    end
  end
  puts kind(1.5)
  ```

  `$S/spinel w1.rb -o w1` gives
  `w1.rb:4: error: invalid operands to binary expression ('sp_float' (aka 'double') and 'char *')`.
- What this repository did: the check of a unit of the JIT
  (`Jit#check` in `lib/fluxpinel/xpin/jit.rb`) compiled the unit with
  `-fsyntax-only` and left out each method at a line that the C
  compiler refused.
- What spinel should do: the codegen of a value pattern of `case/in`
  should test the class of the subject before it compares, or leave out
  an arm whose pattern cannot match the static type of the subject (the
  pattern codegen of `src/codegen*.c`).
- Status: fixed upstream in `0102de4496` (PR #14623, "A literal pattern
  never matches a scalar subject of another kind"). The reproducer passes
  on `fluxpinel-jit`, and `0e5366a150` removed the check of the C of a unit (the
  check that spinel accepts each method stays: it is not a workaround).

## W2: The init of a unit sets the runtime hooks of the process

- Seen at: `9c5bbbc5e` (`units-runtime`).
- Symptom: after a unit loads, `Module#class` answers `Class` for a module
  of the root: the unit's init wrote hooks that no class id selects
  (`sp_class_is_module_fn` and others) with its own versions.
- Reproducer: `make test-jit` at `9c5bbbc5e` with the save and restore
  below taken out: six tests of `test/m3` fail in the run on the shared
  object (`Module` against `Class`).
- What this repository did: `fx_jit_load_so` in `src/jit.c` saved the
  hooks of `FX_JIT_HOOKS` before the init of a unit and restored them
  after it.
- What spinel should do: pass each hook on by class id (done in
  `f96f977a0`, "Pass every hook of a unit on by class id").
- Status: fixed on the fork branch, and the save and restore are gone:
  `make test-jit` and `make test-host` pass without them on `320c1c4eb`.

## W3: An interface cannot start at class id 0

- Seen at: `290f7d754` (`units-iface`), and still on `fluxpinel-jit` (`a6767fcca`).
- Symptom: a unit that uses an interface with `--base 0` stops:
  `the class ids of unit k (from 0) meet those of the unit before it`.
  The pad check (`unit_pad_check`) expects the first pad module at id 0,
  and with base 0 no pad comes before the stubs.
- Reproducer:

  ```ruby
  # k.rb
  class Counter
    def initialize(n) = @n = n
    def bump(k) = @n += k
  end
  ```

  ```rbs
  # k.rbs
  class Counter
    def initialize: (Integer) -> void
    def bump: (Integer) -> Integer
  end
  ```

  ```sh
  printf 'def go(c) = c.bump(1)\n' > u.rb
  $S/spinel iface k.rbs --unit k --base 0 --src k.rb -o k.iface
  $S/spinel u.rb -c --unit u --unit-base 64 --use k.iface -o u.c
  ```
- What this repository does: the interface of the kernel starts at id 1
  (`lib/fluxpinel/xpin/kernel_iface.rb`). The root of a host build has
  the module `Fluxpinel` at id 0, which each unit has of its own, so the
  interface leaves it out. A kernel whose id 0 is another class gets no
  interface.
- What spinel should do: `unit_pad_check` and `unit_prelude_build`
  (`src/unit_iface.c`) should take the id of the first pad from where the
  prelude puts it, or the prelude should not need a pad at id 0.

## W4: `--ext-class all` with `--use` reopens an imported class

- Seen at: `290f7d754`, and still on `fluxpinel-jit` (`a6767fcca`).
- Symptom: `class A belongs to unit ab: it cannot be reopened to define
  'spinel_ext_fwd__0__new'`. The table of `--ext-class all` adds a
  forwarder `new` to each class, the imported ones too.
- Reproducer:

  ```sh
  printf 'module Pad; end\nclass A\n  def f(x) = x\nend\n' > ab.rb
  printf 'class A\n  def f: (Integer) -> Integer\nend\n' > ab.rbs
  printf 'def go(a) = a.f(1)\n' > v.rb
  $S/spinel iface ab.rbs --unit ab --base 1 --src ab.rb -o ab.iface
  $S/spinel v.rb -c --unit v --unit-base 64 --use ab.iface --ext-class all -o v.c
  ```
- What this repository does: a unit of the JIT with the interface of the
  kernel is compiled with `--ext-class FxJit` (`Jit#uses`), the one class
  whose table the interpreter reads.
- What spinel should do: `--ext-class all` should skip the classes that
  an interface imports (the forwarders that `src/analyze_desugar.c` adds).

## W5: The root of the units cannot own an interface

- Seen at: `290f7d754`, and still on `fluxpinel-jit` (`a6767fcca`).
- Symptom: `spinel k.rb -c --ext-init k_init --unit-root --iface k.iface`
  stops: `--unit-base, --use and --iface need --unit`, and `--unit-root`
  takes no `--unit`. The kernel of a host build is the root, so its
  classes have no interface that spinel checks.
- Reproducer: the command above, with `k.rb` and `k.iface` of W3.
- What this repository does: `KernelIface.write`
  (`lib/fluxpinel/xpin/kernel_iface.rb`) writes the interface from what
  the root has: the class ids of `sp_class_to_s` in the C of the kernel,
  the types of `spinel --emit-rbs` (a module comes out as `class`), and
  only the methods of the table of `--ext-class` with the count of the
  RBS and no block. Nothing checks the root against it.
- What spinel should do: let `--unit-root` take `--iface`, with the root
  name (`sp`) as the unit of the interface, and check the root against it
  as an owner (`src/main.c`, the checks of the unit options).

## W6: A break out of a block that the value of `loop` yields to ends the process

- Seen at: `9c5bbbc5e`, up to `320c1c4eb`, and at the master of
  matz/spinel `08c8b1274` (the reproducer below ends with SIGSEGV there).
- Symptom: `loop` as the value of an expression (the tail of a def, for
  one) has a handler of `StopIteration`. A `break` to a scope outside the
  loop that passes the handler (`sp_brk_throw` with `sp_unwind_resume`)
  lands there as an exception with no class, and the handler raises it:
  SIGSEGV. The statement form of `loop` passes the unwind on since
  `e2b4dc8771`; the expression form (`src/codegen_call_kernel.c`) did
  not. The handler is there only when the body can raise, so a body of
  `yield` alone in spinel has none, but a variant of the JIT calls the
  interpreter in the body.
- Reproducer in spinel alone (`w6.rb`; CRuby prints `30`):

  ```ruby
  def ups(e)
    loop { yield(e.next) }
  end
  p ups([1, 2, 3, 4].each) { |x| break x * 10 if x > 2 }
  ```

  `$S/spinel w6.rb -o w6 && ./w6` ends with SIGSEGV at `320c1c4eb`. The
  master of matz/spinel (`ec913a5ee3`) emits the same handler, with no
  check of the unwind (`src/codegen_call_kernel.c`).
- What this repository did: `Jit#scan` left out a method with a yield
  inside a block of its body ("a yield in a block").
- What spinel should do: resume the unwind in that handler too
  (`if (sp_unwind_kind != SP_UNWIND_NONE) sp_unwind_resume();`), as the
  statement form does.
- Status: fixed on the fork branch (`fc3c57347`, with
  `test/loop_value_break_unwind.rb`). The check is gone from `Jit#scan`,
  and `test/m3/jit_loop_break.rb` runs such breaks in the JIT-forced run.
  Fix proposed upstream in ydah/spinel#18 and matz/spinel#15286 (the
  same change on `ad36eaca95`, where the reproducer still fails).

## Fixed on fork branches

- `320c1c4eb` on `jit-kernel-iface` of ydah/spinel: `spinel iface` took a
  namespaced class as a parameter type (`(A::B) -> C`) for a keyword
  parameter, as its check looked for any colon. The check now looks for
  `name:` and `?name:` (`tools/iface.rb`).
- `f96f977a0` on `units-runtime` of ydah/spinel (in `fluxpinel-jit`): the init of a
  unit passes each runtime hook on by class id (W2).
- `fc3c57347` on `jit-kernel-iface` of ydah/spinel: the expression form of
  `loop` passes a break unwind through its handler of `StopIteration`
  (W6).

## Known exceptions

These are not workarounds: nothing goes around them, and they are not
caused by the JIT.

- `test/m3/autoload.rb` under GC stress (`SPINEL_GC_STRESS=2`) ends with
  SIGBUS now and then: 1 run of `make test` in 6 to 12 on `a6767fcca`.
  The backtrace is `sp_gc_mark_root_entry_flat` from `fx_require`,
  `fx_const_load` and `fx_catch`. Fluxpinel without the JIT (the
  Fluxpinel of `c37cf0644`, on the same spinel) fails the same way, 1 run
  in 12. In 12 runs of the test alone, neither the branch nor the
  `fluxpinel/` of `a6767fcca` failed. The cause is not found.

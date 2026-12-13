# Quality log

The hypotheses of the quality loop on the JIT (the branch
`fluxpinel-jit` of ydah/spinel), how each was checked, and the result.

| # | Hypothesis | How it was checked | Result |
|---|---|---|---|
| 1 | `tools/reject.rb` judges `class_new_site_local_methods_order` different though both sides print `[:w, :x]` | CRuby 4.0.10 on ubuntu-latest (x86_64), the program with and without `--enable-frozen-string-literal`, as reject.rb runs it | rejected: with the flag, CRuby prints `[:x, :w]` there (`[:w, :x]` without it, and on macOS with it). The difference is real; the earlier manual run had no flag. The program stays off the list. |
| 2 | A type kind of the guard runs a variant with another answer than the walker | variants of methods on Integer (also past 2**62), Float, String (frozen and not), Symbol, bool, nil, Array and Hash arguments, with `FLUXPINEL_JIT=force`, against `FLUXPINEL_JIT=off` and CRuby | rejected: the same answers |
| 3 | The child of `fork` writes the profile of the parent again | a run with `FLUXPINEL_PROFILE=dir/%p.json`: the parent calls `hot` 1000 times, then forks a child that calls `kid` 10 times | fixed in ydah/spinel#4: the child's file had `hot=1000` too, so a merge of the runs counted each call before the fork twice |
| 4 | `xpin profile` loses the profile of a child of `fork` | `xpin profile` of a project whose program forks (parent `hot` 1000 calls, child `kid` 10) | fixed in ydah/spinel#7 (stacked on #4): `.fluxpinel/profile.json` had no `kid`; the parent wrote over the child's file |
| 5 | A change of a builtin class other than a def leaves the variants on | the forced run with `Integer.prepend` of a module that defines `*`, a def in the singleton class of a String, and `define_method`, `alias_method`, `remove_method`, `undef_method`, `prepend` into Object | fixed in ydah/spinel#11: the prepend gave 6 for CRuby's 99, and the singleton def `"B"` for `:singleton`; the others gave the CRuby answers |
| 6 | `extend` of a module into an Array changes its methods | `a.extend(Big)` with `Big#size`, CRuby against `FLUXPINEL_JIT=off` | open, not the JIT: the walker answers `2` for CRuby's `99` with the JIT off. A problem of Fluxpinel, out of the scope of this loop |
| 7 | The check "the units that load stay at the bound" of `test/jit.rb` is flaky | 6 runs of `bin/redefine.rb 4` with the bound 2, and 3 runs of `test/jit.rb` | open: it failed once in 4 runs of `test/jit.rb` under a load of about 40, and not again |
| 8 | The profile run of `make test-jit` fails now and then (CI run 49073526093, ubuntu) | 10 local runs of the profile run of `test/m2` and `test/m3`, and 3 on ubuntu-latest | open: 220/220 in each; the failed run did not keep its output (`profile_run.txt`) |
| 9 | spinel refuses a method with `return` in an expression (`def k(x) = (return x * 2)`), so the JIT leaves it out | spinel alone on the method | rejected as a bug: spinel refuses it on purpose (`unsupported expression`, the same family as `test/reject/*return*`); the JIT leaves the method out and walks it |

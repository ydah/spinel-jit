# Quality log

The hypotheses of the quality loop on the JIT (the branch
`fluxpinel-jit` of ydah/spinel), how each was checked, and the result.

| # | Hypothesis | How it was checked | Result |
|---|---|---|---|
| 1 | `tools/reject.rb` judges `class_new_site_local_methods_order` different though both sides print `[:w, :x]` | CRuby 4.0.10 on ubuntu-latest (x86_64), the program with and without `--enable-frozen-string-literal`, as reject.rb runs it | rejected: with the flag, CRuby prints `[:x, :w]` there (`[:w, :x]` without it, and on macOS with it). The difference is real; the earlier manual run had no flag. The program stays off the list. |
| 2 | A type kind of the guard runs a variant with another answer than the walker | variants of methods on Integer (also past 2**62), Float, String (frozen and not), Symbol, bool, nil, Array and Hash arguments, with `FLUXPINEL_JIT=force`, against `FLUXPINEL_JIT=off` and CRuby | rejected: the same answers |
| 3 | The child of `fork` writes the profile of the parent again | a run with `FLUXPINEL_PROFILE=dir/%p.json`: the parent calls `hot` 1000 times, then forks a child that calls `kid` 10 times | fixed: the child's file had `hot=1000` too, so a merge of the runs counted each call before the fork twice |

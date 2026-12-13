# spinel-jit: a JIT for Fluxpinel

Fluxpinel is the Ruby interpreter in the directory `fluxpinel/` of
[spinel](https://github.com/matz/spinel). Its JIT finds the hot methods
of a program, and spinel compiles native variants of them. The
interpreter calls a variant when the kinds of the arguments match.

The code is on the branch `fluxpinel-jit` of the fork ydah/spinel:
<https://github.com/ydah/spinel/tree/fluxpinel-jit>. On that branch,
Fluxpinel builds on the spinel of the same tree. This repository has
no code. It has the documents of the JIT and a CI that checks the
branch.

- [docs/jit.md](docs/jit.md) describes the JIT: the layers, the
  settings, the checks, the oracle and the numbers. The branch has the
  same file at `fluxpinel/docs/jit.md`.
- [docs/spinel-workarounds.md](docs/spinel-workarounds.md) lists each
  place where the JIT goes around a problem of spinel, with a
  reproducer.

## Milestones

| Milestone | What | Status |
|---|---|---|
| M0 | layer 1: the profile (`FLUXPINEL_PROFILE`), `xpin profile`, `xpin promote`, `rbs` in `spin.toml` | done |
| M1 | layer 2, static: native variants in the kernel (`jit = "static"`), a new def takes them back, the JIT-forced run of the tests | done |
| M2 | layer 2: the variants in a shared object, loaded from a cache (`jit = "offline"`, `xpin jit`, `xpin jitd`) | done |
| M3 | layer 3: compile while the program runs (`jit = "online"`) | done |
| - | layer 2, second half: a variant calls the classes of the kernel through the interface of the kernel | done |

`fib(32)` takes 0.84 s with `FLUXPINEL_JIT=off` and 0.10 s with the
unit of the cache (CRuby 4.0: 0.48 s). See "Numbers" in docs/jit.md.

## Build and run

A build needs git, a C compiler, libffi, and CRuby 4.0 for the build
tools and the tests. On macOS, install libffi and OpenSSL with Homebrew
(`brew install libffi openssl`).

```sh
git clone -b fluxpinel-jit https://github.com/ydah/spinel.git
cd spinel/fluxpinel
make deps        # build the spinel of the tree, with the runtime of a unit host
make gems
make
make test        # the tests of Fluxpinel
make test-jit    # the checks of the JIT, and the JIT-forced run
make test-host   # the host build, and the JIT-forced run on it
make regress     # the tests of spinel that Fluxpinel answers right
```

A project turns the JIT on in `[fluxpinel]` of its `spin.toml`:

```toml
[fluxpinel]
jit = "offline"   # or "static", "online"; "off" by default
```

```sh
xpin profile -- ARGS   # a run that records the hot methods
xpin build             # the binary, and a unit of native variants in the cache
build/xpin/fluxpinel bin/main.rb ARGS
```

`FLUXPINEL_JIT=off` gives the behavior of Fluxpinel with no JIT.

## CI

`.github/workflows/ci.yml` checks out the branch `fluxpinel-jit` and
runs `make test`, `make test-jit`, `make test-host` and `make regress`
in `fluxpinel/` on `ubuntu-latest` and `macos-latest`: on a push, each
week, and by hand.

## History

The JIT was first written in this repository: a copy of `fluxpinel/` of
spinel at `c37cf0644`, with a pinned spinel. Its commits after the first
one are now on `fluxpinel-jit`, in `fluxpinel/`. The history of this
repository keeps them.

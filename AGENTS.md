# Project Agents.md Guide

This is a [MoonBit](https://docs.moonbitlang.com) project.

You can browse and install extra skills here:
<https://github.com/moonbitlang/skills>

## Project Structure

- MoonBit packages are organized per directory; each directory contains a
  `moon.pkg` file listing its dependencies. Each package has its files and
  blackbox test files (ending in `_test.mbt`) and whitebox test files (ending in
  `_wbtest.mbt`).

- In the toplevel directory, there is a `moon.mod` file listing module
  metadata.

## Coding convention

- MoonBit code is organized in block style, each block is separated by `///|`,
  the order of each block is irrelevant. In some refactorings, you can process
  block by block independently.

- Try to keep deprecated blocks in file called `deprecated.mbt` in each
  directory.

- The `native` target uses direct C FFI (`pty.c`, `internal/handle`,
  `pty_unix.mbt`, `pty_win32.mbt`) gated by `#cfg(target="native")` in
  `moon.pkg` and `#cfg(platform=...)` per OS. Inactive-platform code is NOT
  type-checked, so when touching shared helpers, check the sibling
  `pty_unix.mbt` / `pty_win32.mbt` files by hand.
- The `wasm` target uses the sidecar process (`sidecar/sidecar.c`, driven by
  `internal/sidecar` and `pty_wasm.mbt`), gated by `#cfg(target="wasm")` in
  `moon.pkg`. Platform differences on `wasm` are decided at run time with
  `@async.platform`, and tests do the same (`guard @async.platform is ...`).
  `sidecar.c` has a Unix and a Windows half: regenerate the embedded table
  with `moon run --target native scripts/ci_sidecars.mbtx` (using the Zig
  version in `.zig-version`) whenever `sidecar/` changes, which compiles all
  five targets and keeps `internal/sidecar/sidecars.generated.mbt` in sync.

## Tooling

- `moon fmt` is used to format your code properly.

- `moon ide` provides project navigation helpers like `peek-def`, `outline`, and
  `find-references`. See $moonbit-agent-guide for details.

- `moon info` is used to update the generated interface of the package, each
  package has a generated interface file `.mbti`, it is a brief formal
  description of the package. If nothing in `.mbti` changes, this means your
  change does not bring the visible changes to the external package users, it is
  typically a safe refactoring.

- In the last step, run `moon info && moon fmt` to update the interface and
  format the code. Check the diffs of `.mbti` file to see if the changes are
  expected.

- Run `moon test --target native` and `moon test --target wasm` to test both
  backends (wasm uses the embedded sidecar automatically; set `PTY_SIDECAR`
  to test a custom build). MoonBit supports snapshot testing; when changes
  affect outputs, run `moon test --update` to refresh snapshots.

- Prefer `assert_eq` or `assert_true(pattern is Pattern(...))` for results that
  are stable or very unlikely to change. Use snapshot tests to record current
  behavior. For solid, well-defined results (e.g. scientific computations),
  prefer assertion tests. You can use `moon coverage analyze > uncovered.log` to
  see which parts of your code are not covered by tests.

## Sidecar regeneration

- `internal/sidecar/sidecars.generated.mbt` holds deflate-compressed sidecar
  executables cross-compiled with the Zig version pinned in `.zig-version`.
  Whenever `sidecar/sidecar.c`, `scripts/ci_sidecars.mbtx`, `.zig-version`,
  or `.moonbit-version` changes, regenerate and commit it in the same PR:
  `moon run --target native scripts/ci_sidecars.mbtx`.
- The `sidecars` CI workflow rebuilds the table on every PR touching those
  inputs and checks byte-for-byte equality; nothing pushes back to `main`.

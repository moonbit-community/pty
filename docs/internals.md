# Platform internals

How `@pty.spawn` works on each platform: the sidecar process, executable
resolution, environment merging, and process startup.

## Architecture: native FFI and wasm sidecar

The library has two backends selected at compile time via `#cfg(target=...)`
in `moon.pkg` and file-level `targets`:

- **`native`** (`pty.c`, `internal/handle`, `pty_unix.mbt`, `pty_win32.mbt`):
  drives the OS pseudo-terminal directly in-process via C FFI and
  `moonbitlang/core/async/raw_fd`. Native builds never import `internal/sidecar`
  or embed any sidecar binaries.
- **`wasm`** (`pty_wasm.mbt`, `internal/sidecar`, `sidecar/sidecar.c`):
  each pty is held by a small C program, the sidecar (`sidecar/sidecar.c`),
  which `spawn` starts with `@async/process.spawn_orphan` and talks to over
  its three stdio pipes:
  - stdin: framed commands (SPAWN, WRITE, RESIZE, HANGUP, KILL);
  - stdout: the terminal's output, raw;
  - stderr: framed events (SPAWNED, WROTE, RESIZED, EXIT, ...).

The protocol is in `sidecar/README.md`. Because only `@async/process` and
`@async/io` are involved, the wasm backend runs under `moonrun` on every OS,
with platform differences decided at run time (`@async.platform`).

The sidecar executable is the one named by `PTY_SIDECAR` when set (tests,
development), else the deflate-compressed binary embedded for the running
`<os>-<arch>` in `internal/sidecar/sidecars.generated.mbt`, decompressed and
written once per content hash to the user's cache directory
(`~/Library/Caches`, `$XDG_CACHE_HOME` or `~/.cache`, `%LOCALAPPDATA%`) and
reused. The table is cross-compiled reproducibly with `zig cc` (see
`.zig-version`) via `scripts/ci_sidecars.mbtx`, and checked byte-for-byte on
pull requests by `.github/workflows/sidecars.yml`.

The sidecar lives as long as its command pipe: when the parent closes it
(the task group exited) or dies, a still-running child is hung up, given the
5 s grace period, then killed, and the sidecar exits.

## Executable resolution

Both platforms resolve `file` with the same rule, following libuv and Go
rather than each platform's ambient default:

- **Absolute path** — used as-is.
- **Relative path containing a separator** — resolved against `cwd` (or the
  parent's current directory when `cwd` is omitted). Never searched in PATH.
- **Bare name** — searched through the `PATH` of the *child's* merged
  environment (`inherit_env` + `extra_env`); first match wins. Empty entries
  (a leading or trailing separator, a doubled one, or an empty `PATH`) are
  skipped, so an empty `PATH` means a bare name is simply not found. A
  *missing* `PATH` is also not found on Windows; unix falls back to
  `/usr/bin:/bin`, as `execvp` does.

A `file` that cannot be resolved raises before any process or ConPTY is
created. Failures throughout the library are `@os_error.OsError` values
created from the platform error code (`errno` on unix, `GetLastError()` on
Windows), with a cross-platform `@os_error.Kind` and a context string.

### Windows drive-letter forms

Windows additionally handles the drive-letter forms, with the same semantics
as Go's `joinExeDirAndFName` and libuv's `search_path`:

| form | resolves to |
|------|-------------|
| `\\server\share\x`, `\\?\...`, `//server/share/x` | as-is (UNC/device paths are absolute by construction) |
| `C:\x`, `C:/x` | as-is |
| `\x`, `/x` (root-relative) | the root of `cwd`'s drive |
| `C:x` when `cwd` is on `C:` | joined to `cwd` |
| `C:x` when `cwd` is on another drive or a UNC path | expanded by `GetFullPathNameW` against the parent's state — a per-drive current directory is parent state by construction, so no child-side answer exists |

`.exe` is appended when the last path component has no extension
(`foo` → `foo.exe`; `foo.bat`, `foo.`, and `python3.12` stay verbatim) — the
same rule `CreateProcessW`'s own search applies. Candidates are probed with
`GetFileAttributesW`; the first existing non-directory is passed to
`CreateProcessW` as `lpApplicationName`, so `CreateProcessW` performs no
search of its own. (Its native search never consults `lpCurrentDirectory`
and does consult the parent's current directory — which is why this library
resolves in userland at all.)

### Deliberate divergences

Documented so they stay deliberate:

- **No PATHEXT.** A bare `foo` only ever tries `foo.exe`. PATHEXT is a
  cmd.exe convention; most of its entries (`.vbs`, `.js`, `.msc`, …) cannot
  be executed by `CreateProcessW` anyway, and implicitly resolving bare names
  to `.bat`/`.cmd` is the BatBadBut (CVE-2024-24576) argument-injection
  shape. Spawn batch files by explicit name, and do not pass untrusted
  arguments to them: cmd.exe parses them under different quoting rules than
  `CommandLineToArgvW`, and this library escapes for the latter.
- **An empty `PATH` entry is not the current directory.** `execvp` reads
  `PATH=:/bin`, `/bin:`, or an empty `PATH` as "also search the current
  directory", which silently lets a bare name run whatever sits in `cwd`.
  This library skips empty entries on both platforms; to search `cwd`, name
  it explicitly (`.` in `PATH`, or `./prog` as `file`). Go's `LookPath`
  refuses the implicit form for the same reason.
- **Unix keeps searching past an `EACCES` candidate (execvp semantics);
  Windows stops at the first existing match** and lets `CreateProcessW`
  report `ERROR_ACCESS_DENIED` or `ERROR_BAD_EXE_FORMAT`. Windows has no
  execute bit — a faithful check would be an `AccessCheck` per candidate for
  a situation PATH directories rarely exhibit. Go and libuv choose the same.
- **Scripts need a shebang on unix.** The child calls `execve` directly and
  does not reproduce `execvp`'s historical `ENOEXEC` → `/bin/sh` fallback
  (which would also require allocating in the forked child — see below). A
  shebang-less script fails with `ENOEXEC` instead of silently running
  under `sh`.

## Environment

`inherit_env=true` (the default) starts from the parent's environment and
merges `extra_env` on top. On Windows the merge is case-insensitive:
`extra_env={"PATH": ...}` overrides an inherited `Path`, the inherited key's
casing is preserved, and the serialized block contains each variable exactly
once. (Windows compares environment keys ordinal-ignore-case; the merge
uses Unicode `to_upper` — a divergence only conceivable for exotic
non-ASCII keys.)

## Unix: fork + execve

Inside the sidecar, the parent opens the pty pair (`open("/dev/ptmx")`/`grantpt`/`unlockpt`) and
prepares everything the child will need — encoded argv, envp, and the PATH
candidate list — *before* forking, because the forked child does only
async-signal-safe work and never allocates. The child then: `setsid`, adopts
the replica as controlling terminal (`TIOCSCTTY`), `dup2`s it onto stdio,
`chdir(cwd)` (this is why relative paths resolve against `cwd`), and tries
`execve` over the prepared candidates, skipping `EACCES`/`ENOENT`/`ENOTDIR`.
Any pre-exec failure writes its errno to an error pipe and `_exit`s; a
successful exec closes the pipe via `FD_CLOEXEC`, so the parent reads either
4 bytes (failure, with errno) or EOF (success), and reports SPAWNED or
SPAWN_FAILED. The library builds argv, envp and the PATH candidates
(`unix_spawn_request` in `pty_unix.mbt`) and sends them with SPAWN.

## Windows: ConPTY process startup

Windows uses the ConPTY API instead of unix-style PTYs. The library builds
the command line, the merged environment and the candidate list
(`windows_spawn_request` in `pty_win32.mbt`); the sidecar expands each
candidate with `GetFullPathNameW`, probes it with `GetFileAttributesW`, and
then:

1. Create two synchronous pipes:
   - input pipe: parent writes keyboard input to `inputWriteSide`; ConPTY reads
     from `inputReadSide`
   - output pipe: ConPTY writes screen output to `outputWriteSide`; parent
     reads from `outputReadSide`
2. Call `CreatePseudoConsole(size, inputReadSide, outputWriteSide, ...)`.
3. Prepare `STARTUPINFOEX` with `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`.
4. Call `CreateProcessW(app, cmd, ..., EXTENDED_STARTUPINFO_PRESENT, ...)`,
   where `app` is the resolved executable (`lpApplicationName`) and `cmd` is
   the command line whose argv[0] is the caller's `file` verbatim.
5. After `CreateProcessW` succeeds, close `inputReadSide` and
   `outputWriteSide` in the parent. The sidecar keeps only `inputWriteSide`
   (fed by a writer thread) and `outputReadSide` (relayed to its stdout by
   an output thread); a third thread waits for the child and reports EXIT.

The child is launched with `bInheritHandles=FALSE`; the ConPTY handle is
passed through the process-thread attribute list rather than inherited as a
raw handle. The child is placed in a kill-on-close job object so cancellation
can terminate the whole process tree.

### Why `STARTF_USESTDHANDLES` is set

When the parent process has redirected stdio, for example inside GitHub
Actions or a daemon/logging setup, Windows may otherwise copy those
redirected stdio handles into the child process. In that state, child output
can bypass ConPTY and go directly to the parent's stdout/stderr instead of
the PTY output pipe.

To avoid that, the Windows startup path explicitly sets
`STARTF_USESTDHANDLES` with zero-initialized stdio handles. This follows the
same practical pattern used by established ConPTY implementations:

- `microsoft/node-pty` sets `STARTF_USESTDHANDLES`, passes null stdio
  handles, and creates the child with `bInheritHandles=false`.
- `wezterm/portable-pty` sets `STARTF_USESTDHANDLES` and uses invalid stdio
  handles to prevent the child from inheriting redirected parent output
  handles.

This is separate from the core ConPTY attachment. The actual PTY association
is still made by `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`;
`STARTF_USESTDHANDLES` only prevents inherited stdio redirection from
competing with that attachment.

### Windows argv encoding

Windows receives one command-line string rather than an argv array. The
command line is built by quoting each argument so that `CommandLineToArgvW`
(and the C runtime's argv parser) recovers it verbatim, then passed to
`CreateProcessW` as UTF-16 alongside the resolved `lpApplicationName`.
Non-ASCII executable paths, arguments, and working directories therefore do
not depend on the process ANSI code page.

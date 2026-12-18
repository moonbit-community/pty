///|
/// A pseudo-terminal attached to a spawned child process.
///
/// `Pty` implements `@async/io.Reader` and `@async/io.Writer`: writes send
/// input to the child's terminal, reads carry the terminal's output (stdout
/// and stderr merged). On Windows the output is a ConPTY screen rendering,
/// so it is wrapped in VT escape sequences (including an initial
/// clear-screen) rather than being the child's raw bytes.
///
/// On the wasm target the terminal is held by a small sidecar process
/// (`sidecar/`) that the library starts for each pty and talks to over pipes.
///
/// The pty's resources are released when the task group passed to `spawn`
/// exits. If the group is cancelled, the child gets a 5 s grace period,
/// then a hard kill.
struct Pty {
  sidecar : @sidecar.Sidecar
  result : @async.Task[Int32]
}

///|
/// Spawns a child process attached to a new pseudo-terminal and returns the
/// `Pty` handle.
///
/// The child runs `file` with `args` as its arguments; its `argv[0]` is
/// `file` verbatim, so programs that dispatch on `argv[0]` (busybox-style
/// multi-call binaries, shells checking for a leading `-`) see what the
/// caller wrote. `file` is looked up through `PATH` when it does not contain
/// a path separator, and used directly otherwise.
///
/// * `rows` and `cols` set the initial terminal size in characters.
/// * `extra_env` adds or overrides environment variables; by default
///   (`inherit_env=true`) the child also inherits the current process's
///   environment.
/// * `cwd` sets the child's working directory; by default the child starts
///   in the current directory.
/// * `no_wait` has the same semantics as `@async/process.spawn`: by default
///   the task group waits for the child to terminate; with `no_wait=true`
///   the group exits as soon as its own tasks are done, terminating the
///   child.
///
/// The returned `Pty` implements `@async/io.Reader` and `@async/io.Writer`,
/// and its resources are released when `group` exits. Raises
/// `@os_error.OSError` if the pty cannot be opened or the child cannot be
/// spawned.
pub async fn[X] spawn(
  group : @async.TaskGroup[X],
  rows~ : Int32 = 24,
  cols~ : Int32 = 80,
  file : StringView,
  args : ArrayView[StringView],
  extra_env~ : Map[String, String] = Map([]),
  inherit_env~ : Bool = true,
  cwd? : StringView,
  no_wait? : Bool,
) -> Pty {
  let request = match @async.platform {
    Windows =>
      windows_spawn_request(
        rows~,
        cols~,
        file~,
        args~,
        extra_env~,
        inherit_env~,
        cwd~,
      )
    Linux | MacOS =>
      unix_spawn_request(
        rows~,
        cols~,
        file~,
        args~,
        extra_env~,
        inherit_env~,
        cwd~,
      )
  }
  let sidecar = @sidecar.Sidecar::spawn(request)
  group.add_defer(() => sidecar.close())
  let result = group.spawn(no_wait?) <| () => {
    if @async.handle_cancellation(() => sidecar.wait()) is Some(status) {
      status
    } else {
      // Cancelled: end the child anyway (close its terminal, give it the
      // grace period, then kill it) and complete with its exit status, like
      // `@async/process.spawn` does. `try ... catch` no longer observes
      // cancellation (async 0.22), so this match is the only thing that
      // makes the cleanup run at all.
      @async.protect_from_cancel() <| () => {
        wait_with(() => sidecar.wait()) <| () => {
          // Stop reading the output first: the sidecar then drains it into
          // the void, so neither the child nor ConPTY's teardown can block
          // on a full pipe nobody reads (docs/invariants.md).
          sidecar.close_output()
          sidecar.hangup() catch {
            _ => ()
          }
          @async.sleep(GRACE_PERIOD_MS)
          sidecar.kill() catch {
            _ => ()
          }
        }
      }
    }
  }
  { sidecar, result, }
}

///|
/// Waits for the child process to terminate and returns its exit code.
/// If the process was killed by a signal, the result is `-signal_number`
/// (the same convention as `@async/process.wait_pid`).
///
/// Read concurrently while waiting rather than waiting first: the output
/// travels through a bounded pipe, and a child whose output nobody reads
/// eventually blocks writing it.
pub async fn Pty::wait(self : Pty) -> Int32 {
  self.result.wait()
}

///|
/// The process ID of the spawned child process.
pub fn Pty::pid(self : Pty) -> Int32 {
  self.sidecar.child_pid()
}

///|
/// Resizes the child's terminal, in characters.
/// Raises `@os_error.OSError` if the resize fails, including when the pty
/// has already been closed (for example after the owning task group has
/// exited).
pub async fn Pty::resize(self : Pty, rows~ : Int32, cols~ : Int32) -> Unit {
  self.sidecar.resize(rows~, cols~)
}

///|
#warnings("-alert_internal")
pub impl @async/io.Reader for Pty with fn _get_internal_buffer(self : Pty) -> @async/io.ReaderBuffer {
  @async/io.Reader::_get_internal_buffer(self.sidecar.output())
}

///|
pub impl @async/io.Reader for Pty with fn _direct_read(
  self : Pty,
  buf : FixedArray[Byte],
  offset~ : Int32,
  max_len~ : Int32,
) -> Int32 {
  @async/io.Reader::_direct_read(self.sidecar.output(), buf, offset~, max_len~)
}

///|
pub impl @async/io.Writer for Pty with fn write_once(
  self : Pty,
  buf : Bytes,
  offset~ : Int32,
  len~ : Int32,
) -> Int32 {
  self.sidecar.write_once(buf, offset~, len~)
}

///|
/// The SPAWN request for a Unix sidecar: the child's argv, environment and
/// `execve` candidates, computed the way `execvp` would.
fn unix_spawn_request(
  rows~ : Int32,
  cols~ : Int32,
  file~ : StringView,
  args~ : ArrayView[StringView],
  extra_env~ : Map[String, String],
  inherit_env~ : Bool,
  cwd~ : StringView?,
) -> @sidecar.SpawnRequest {
  let env = if inherit_env { @env.get_env_vars() } else { Map([]) }
  for k, v in extra_env {
    env[k] = v
  }
  let candidates = unix_path_candidates(
    file~,
    path=env.get_or_default("PATH", "/usr/bin:/bin"),
  )
  // `argv[0]` is `file` verbatim, not the candidate `execve` picked. This is
  // what `execvp` (hence moonbitlang/async's `posix_spawnp`) does, and programs
  // that dispatch on `argv[0]` — busybox-style multi-call binaries, shells
  // checking for a leading `-` — need to see what the caller wrote.
  let argv = [file.to_owned(), ..args.map(arg => arg.to_owned())]
  {
    rows,
    cols,
    candidates,
    argv,
    env: [
      for k, v in env => "\{k}=\{v}"
    ],
    cwd: cwd.map(cwd => cwd.to_owned()),
  }
}

///|
/// The SPAWN request for a Windows sidecar: the command line
/// `CommandLineToArgvW` parses back into `[file, ..args]`, the merged
/// environment, and the `lpApplicationName` candidates.
fn windows_spawn_request(
  rows~ : Int32,
  cols~ : Int32,
  file~ : StringView,
  args~ : ArrayView[StringView],
  extra_env~ : Map[String, String],
  inherit_env~ : Bool,
  cwd~ : StringView?,
) -> @sidecar.SpawnRequest {
  // Windows environment keys are case-insensitive: an `extra_env` key
  // overrides an inherited one spelled differently, and keeps the inherited
  // spelling.
  let env_map : Map[String, (String, String)] = Map([])
  if inherit_env {
    for k, v in @env.get_env_vars() {
      env_map[k.to_upper()] = (k, v)
    }
  }
  for k, v in extra_env {
    let uk = k.to_upper()
    env_map[uk] = if env_map.get(uk) is Some((ok, _)) {
      (ok, v)
    } else {
      (k, v)
    }
  }
  let cmd = {
    let sb = StringBuilder()
    sb.write_arg_with_windows_escape(file)
    for arg in args {
      sb..write_char(' ').write_arg_with_windows_escape(arg)
    }
    sb.to_string()
  }
  // Candidates are joined to an absolute cwd, like `GetFullPathNameW` would
  // have made it: a relative `cwd` is relative to the parent's directory.
  let base = @env.current_dir().unwrap_or(".")
  let resolve_cwd = match cwd {
    None => base
    Some(['\\' | '/', ..] | ['A'..<='Z' | 'a'..<='z', ':', ..]) =>
      cwd.unwrap_or(base).to_owned()
    Some(cwd) => join_path(base, cwd)
  }
  let path = if env_map.get("PATH") is Some((_, path)) { path } else { "" }
  {
    rows,
    cols,
    candidates: [..windows_path_candidates(file~, path~, cwd=resolve_cwd)],
    argv: [cmd],
    env: [
      for _, (k, v) in env_map => "\{k}=\{v}"
    ],
    cwd: Some(resolve_cwd),
  }
}

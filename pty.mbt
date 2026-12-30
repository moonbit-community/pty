///|
/// Sends input to the child's terminal.
/// These are the standard `@async/io.BinaryWriter` methods with their usual
/// semantics: `write` writes the whole buffer before returning, and
/// `write_reader` forwards everything read from another reader.
pub extend Pty with @async/io.BinaryWriter::{write, write_reader}

///|
/// Reads the child's terminal output (stdout and stderr merged).
/// These are the standard `@async/io.BinaryReader` methods with their usual
/// semantics: `read_into` reads into a caller buffer, `read` returns as soon
/// as some data arrives, `read_all` collects until EOF, and
/// `read_until` / `read_exactly` / `drop_exactly` / `peek*` behave as
/// documented on `@async/io.BinaryReader`.
///
/// For text I/O use the `text` field (`@async/io.Utf8TextView`), whose
/// `read_all` / `write` methods encode and decode UTF-8 over this stream.
///
/// Read concurrently with `Pty::wait` — do not wait for the child and only
/// then read: the pty master is a bounded kernel queue, and on macOS the
/// kernel discards whatever is still queued a few hundred milliseconds after
/// the child exits. Reading late yields a clean but empty EOF.
///
/// On Windows the output is a ConPTY screen rendering rather than a raw
/// byte stream: expect VT escape sequences (including an initial
/// clear-screen) surrounding the child's output.
pub extend Pty with @async/io.BinaryReader::{
  read_into,
  read,
  read_at_least,
  peek,
  peek_at_least,
  read_exactly,
  drop_exactly,
  peek_exactly,
  read_all,
  drop_all,
  read_until,
  peek_until,
}

///|
/// Grace period between hanging up a cancelled child's terminal and killing
/// it; matches the ~5 s Windows itself grants on CTRL_CLOSE_EVENT. The wasm
/// sidecar applies the same period when its parent goes away
/// (`GRACE_MS` in sidecar/sidecar.c).
const GRACE_PERIOD_MS : Int32 = 5000

///|
// Run `waiter` (which waits for the child's exit) while `background` runs
// alongside (close the terminal, grace period, hard kill, ...). The waiter is
// a spawned task on purpose, never the main task of the group: if the runtime
// cancels the waiter directly (`EventLoop::cleanup` after a fatal error in the
// host event loop), the group fails with `@async.WaitedTaskAlreadyCancelled`
// instead of cancelling the whole group. See docs/invariants.md; pty_wbtest.mbt
// guards it. The waiter is spawned first so that it is already waiting
// before `background` starts tearing the terminal down.
//
// `on_waiter` is a test hook (pty_wbtest.mbt): it hands out the waiter task
// so a test can cancel it the way the runtime would. Only that whitebox test
// supplies it, so silence unused_optional_argument.
#warnings("-unused_optional_argument")
async fn wait_with(
  waiter : async () -> Int32,
  background : async () -> Unit,
  on_waiter? : (@async.Task[Int32]) -> Unit,
) -> Int32 {
  let mut result = 0
  @async.with_task_group() <| g => {
    let waiter = g.spawn(waiter)
    if on_waiter is Some(hook) {
      hook(waiter)
    }
    g.spawn_bg(no_wait=true, background)
    result = waiter.wait()
  }
  result
}

///|
/// Spawns a child process attached to a new pseudo-terminal, runs `f` with
/// its `Pty`, and releases the pty when `f` is done.
///
/// The pty lives exactly as long as `f`. When `f` returns, raises, or is
/// cancelled, the terminal is closed; a child that is still running is hung
/// up, given the 5 s grace period, then killed, and `with_pty` only returns
/// once it has been reaped. Call `Pty::wait` inside `f` to let the child
/// finish on its own and to get its exit code.
///
/// Prefer this over `spawn` when the pty's lifetime is a lexical scope and
/// no task group with that lifetime exists yet: `spawn` keeps the pty open
/// until its task group exits, so a long-lived group that spawns many ptys
/// accumulates their file descriptors.
///
/// `rows`, `cols`, `file`, `args`, `extra_env`, `inherit_env` and `cwd` are
/// those of `spawn`, with the same defaults.
///
/// Do not let the `Pty` escape `f`: it is closed afterwards, and a task
/// still blocked reading it is not woken up. When tasks need to read or
/// write the pty concurrently, open a task group for them and `spawn` the
/// pty into that group directly, rather than nesting one inside `with_pty`.
pub async fn[T] with_pty(
  rows? : Int32,
  cols? : Int32,
  file : StringView,
  args : ArrayView[StringView],
  extra_env? : Map[String, String],
  inherit_env? : Bool,
  cwd? : StringView,
  f : async (Pty) -> T,
) -> T {
  // `no_wait=true`: once `f` is done nobody reads the terminal any more, so
  // waiting for the child could block forever on a full pty queue. The group
  // cancels the wait task instead, which runs the usual cancellation cleanup.
  let result : Ref[T?] = Ref(None)
  @async.with_task_group() <| group => {
    result.val = Some(
      f(
        spawn(
          group,
          rows?,
          cols?,
          file,
          args,
          extra_env?,
          inherit_env?,
          cwd?,
          no_wait=true,
        ),
      ),
    )
  }
  result.val.unwrap()
}

///|
fn unix_path_candidates(
  file~ : StringView,
  path~ : StringView,
) -> Array[String] {
  if file.contains_char('/') {
    return [file.to_owned()]
  }
  let view = path[:]
  let candidates = []
  for p = view, dirp = view {
    match p {
      ([] as rest) | [':', .. rest] => {
        // Empty entries are skipped, not read as the current directory (the
        // traditional execvp reading): a bare name never resolves against
        // `cwd` unless PATH names it explicitly. See docs/internals.md.
        let dir = path[dirp.start_offset():p.start_offset()]
        if !dir.is_empty() {
          candidates.push("\{dir}/\{file}")
        }
        if rest is [] {
          break candidates
        } else {
          continue rest, rest
        }
      }
      [_, .. rest] => continue rest, dirp
    }
  } where {
    proof_invariant: dirp.start_offset() <= p.start_offset(),
    proof_invariant: p.length() <= view.length(),
    proof_reasoning: (
      #| p advances one code unit per iteration, or is reset to
      #| rest after emitting a segment; dirp stays put or moves forward to rest,
      #| so both stay inside view and p strictly shrinks on every path
    ),
  }
}

///|
test "unix_path_candidates" {
  // Plain string manipulation: checked on every host.
  assert_eq(unix_path_candidates(file="sh", path="/usr/bin:/bin"), [
    "/usr/bin/sh", "/bin/sh",
  ])
  assert_eq(unix_path_candidates(file="/usr/bin/sh", path="/bin:/usr/bin"), [
    "/usr/bin/sh",
  ])
  assert_eq(unix_path_candidates(file="./relative", path="/bin"), ["./relative"])
  assert_eq(unix_path_candidates(file="nosuchprog", path="/usr/bin:/bin"), [
    "/usr/bin/nosuchprog", "/bin/nosuchprog",
  ])
  // Empty entries — leading, trailing, doubled, or the whole PATH — yield no
  // candidate; "." is an ordinary entry and is kept.
  assert_eq(unix_path_candidates(file="sh", path=""), [])
  assert_eq(unix_path_candidates(file="sh", path=":"), [])
  assert_eq(unix_path_candidates(file="sh", path=":/bin"), ["/bin/sh"])
  assert_eq(unix_path_candidates(file="sh", path="/bin:"), ["/bin/sh"])
  assert_eq(unix_path_candidates(file="sh", path="/usr/bin::/bin"), [
    "/usr/bin/sh", "/bin/sh",
  ])
  assert_eq(unix_path_candidates(file="sh", path=".:/bin"), ["./sh", "/bin/sh"])
}

///|
// Guards the cancellation-cleanup shape recorded in docs/invariants.md.
// When the runtime cancels the waiter directly (what `EventLoop::cleanup`
// does to every fd/pid waiter after a fatal error in the host event loop),
// `wait_with` must fail with `@async.WaitedTaskAlreadyCancelled` instead of
// reaching `with_task_group`'s `result.unwrap()` on a `Done` group with no
// result, which aborts the whole process. `Task::cancel` is the same
// `Coroutine::cancel` the runtime uses, so the hook reproduces that condition
// exactly; the old shape (waiting in the group's main task) has no task to
// hand out and would abort here. The sleep stands in for the sidecar's event
// read the real waiter is blocked in.
async test "wait_with: waiter cancelled by the runtime raises WaitedTaskAlreadyCancelled" {
  let waiter : Ref[@async.Task[Int32]?] = Ref(None)
  try
    wait_with(
      () => {
        @async.sleep(10000)
        0
      },
      () => {
        @async.sleep(50)
        waiter.val.unwrap().cancel()
      },
      on_waiter=t => waiter.val = Some(t),
    )
  catch {
    @async.WaitedTaskAlreadyCancelled => ()
    error => fail("expected @async.WaitedTaskAlreadyCancelled, got \{error}")
  } noraise {
    status =>
      fail(
        "expected @async.WaitedTaskAlreadyCancelled, got exit status \{status}",
      )
  }
  // The cancellation came from the waiter, not from this task.
  assert_false(@async.is_being_cancelled())
}

///|
async test "wait_with: returns the waiter's result" {
  assert_eq(
    wait_with(
      () => {
        @async.sleep(10)
        7
      },
      () => (),
    ),
    7,
  )
}

///|
// Whitebox tests that measure the process-global lowest free descriptor must
// not overlap with each other: two concurrent pty sessions hold up to 12+ pipe
// descriptors on wasm, which would trip the `< 8` leak bound even with no leak.
let fd_probe_lock : @async.Mutex = @async.Mutex()

///|
// Guards what `with_pty` exists for: a session must give its descriptors
// back when it ends, not when some enclosing task group does. The kernel
// hands out the lowest free descriptor number, so sessions that release
// their pty keep getting (nearly) the same number back, while a leak climbs
// by at least one per session — 50 sessions against a bound of 8 leaves no
// room to confuse the two.
async test "with_pty: sessions do not accumulate file descriptors" {
  guard !(@async.platform is Windows) else { return }
  fd_probe_lock.acquire()
  defer fd_probe_lock.release()
  // The lowest free descriptor once a session is over, probed by opening a
  // fresh file.
  async fn session_fd() -> Int64 {
    with_pty("true", [], pty => ignore(pty.read_all()))
    lowest_fd()
  }
  let first = session_fd()
  let mut highest = first
  for _ in 0..<50 {
    let fd = session_fd()
    if fd > highest {
      highest = fd
    }
  }
  assert_true(highest - first < 8)
}

///|
// Guards against leaking descriptors when `spawn` is cancelled mid-startup
// (in particular while `Handle::to_raw_fd_stream` is probing the descriptor's
// kind on a worker thread on native, or `Sidecar::spawn` is launching the
// sidecar on wasm; see docs/invariants.md). Twenty cancelled spawns against a
// bound of 8 catches a 1-fd-per-cancellation leak reliably.
async test "spawn: cancellation mid-startup does not leak file descriptors" {
  guard !(@async.platform is Windows) else { return }
  fd_probe_lock.acquire()
  defer fd_probe_lock.release()
  // Warm up any one-time initialization (such as the cached wasm sidecar path)
  // so cancellations land inside the per-spawn pipe/handle setup.
  with_pty("true", [], pty => ignore(pty.read_all()))
  let before = lowest_fd()
  let mut highest = before
  for _ in 0..<20 {
    @async.with_task_group() <| g => {
      g.spawn_bg(no_wait=true, () => spawn(g, "sleep", ["10"]) |> ignore())
      g.return_immediately()
    }
    let fd = lowest_fd()
    if fd > highest {
      highest = fd
    }
  }
  assert_true(highest - before < 8)
}

///|

///|
// The lowest free descriptor, probed by opening a fresh file.
async fn lowest_fd() -> Int64 {
  let file = @async/fs.open("/dev/null", mode=ReadOnly)
  let fd = descriptor_number(file.fd())
  file.close()
  fd
}

///|
// The descriptor number behind `fd`, for the leak test above. On native Unix
// `@async/types.Fd` wraps the `Int32` descriptor. On wasm it wraps moonrun's
// `UInt64` handle: a generation in the high 32 bits and a reused slot in the
// low 32, and the slot behaves like the lowest free descriptor.
//
// The `#cfg`s here are for representation, not behavior: on native Windows
// `Fd` is an opaque HANDLE with no number to read, and the leak tests return
// before calling this.
#cfg(all(target="native", not(platform="windows")))
fn fd_raw(fd : @async/types.Fd) -> Int32 = "%identity"

///|
#cfg(target="wasm")
fn fd_raw(fd : @async/types.Fd) -> UInt64 = "%identity"

///|
#cfg(all(target="native", not(platform="windows")))
fn descriptor_number(fd : @async/types.Fd) -> Int64 {
  fd_raw(fd).to_int64() & 0xFFFF_FFFFL
}

///|
#cfg(target="wasm")
fn descriptor_number(fd : @async/types.Fd) -> Int64 {
  (fd_raw(fd) & 0xFFFF_FFFFUL).reinterpret_as_int64()
}

///|
#cfg(all(target="native", platform="windows"))
fn descriptor_number(_fd : @async/types.Fd) -> Int64 {
  abort("@pty test: descriptor numbers are not observable on Windows")
}

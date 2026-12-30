///|
const ERROR_FILE_NOT_FOUND : Int32 = 2

///|
// `CreateProcessW` returns ERROR_DIRECTORY (267) when `lpCurrentDirectory`
// does not exist.
const ERROR_DIRECTORY : Int32 = 267

///|
// The win32 analog of the unix "generate fixtures at test time" policy:
// instead of committing a compiled binary, copy the system cmd.exe
// (%ComSpec%) to `target`. Spawned with ["/c", "echo", text] it produces
// observable output regardless of the name it runs under. No cleanup of its
// own — `target` is expected to live in a `with_tmpdir` directory.
async fn with_comspec_copied(target : StringView, f : async () -> Unit) -> Unit {
  // `get_env_var` is `GetEnvironmentVariableW` on win32, which looks keys up
  // ordinal-ignore-case itself.
  let comspec = @env.get_env_var("ComSpec").unwrap_or(
    "C:\\Windows\\System32\\cmd.exe",
  )
  @async/fs.write_binary(
    target,
    @async/fs.read_binary(comspec),
    create_mode=CreateNew,
  )
  f()
}

///|
async test "@pty.spawn (win32)" {
  guard @async.platform is Windows else { return }
  @async.with_task_group() <| g => {
    let pty = @pty.spawn(g, "moon", ["version"], rows=24, cols=80)
    assert_true(pty.text.read_all().contains("moon"))
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn can spawn file.exe using file" {
  guard @async.platform is Windows else { return }
  with_tmpdir(prefix="moonbit-pty-fixture") <| tmpdir => {
    with_comspec_copied("\{tmpdir}\\echo.exe") <| () => {
      async fn assert_pty_spawn(file : StringView) {
        @async.with_task_group() <| group => {
          let text = "Hello, world!"
          let pty = @pty.spawn(group, rows=24, cols=80, file) <| [
            "/c", "echo", text,
          ]
          assert_true(pty.text.read_all().contains(text))
          assert_eq(pty.wait(), 0)
        }
      }
      assert_pty_spawn("\{tmpdir}\\echo")
      assert_pty_spawn("\{tmpdir}\\echo.exe")
    }
  }
}

///|
async test "@pty.spawn can spawn file.exe using cwd" {
  guard @async.platform is Windows else { return }
  with_tmpdir(prefix="moonbit-pty-fixture") <| tmpdir => {
    with_comspec_copied("\{tmpdir}\\echo.exe") <| () => {
      async fn assert_pty_spawn(file : StringView) {
        @async.with_task_group() <| group => {
          let text = "Hello, world!"
          let pty = @pty.spawn(group, rows=24, cols=80, file, cwd=tmpdir) <| [
            "/c", "echo", text,
          ]
          assert_true(pty.text.read_all().contains(text))
          assert_eq(pty.wait(), 0)
        }
      }
      assert_pty_spawn(".\\echo")
      assert_pty_spawn(".\\echo.exe")
    }
  }
}

///|
async test "@pty.Pty::wait returns the child's exit code (win32)" {
  guard @async.platform is Windows else { return }
  @async.with_task_group() <| group => {
    let pty = @pty.spawn(group, "cmd", ["/c", "exit", "7"])
    assert_eq(pty.wait(), 7)
  }
}

///|
// Unicode in `cwd` and in the resolved executable path exercises the
// UTF-16 conversions behind GetFullPathNameW / the file-exists probe /
// CreateProcessW's lpApplicationName. The echoed text stays ASCII so the
// assertion is independent of cmd.exe's output codepage.
async test "@pty.spawn handles unicode paths (win32)" {
  guard @async.platform is Windows else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-unicode") <| tmpdir => {
      let cwd = "\{tmpdir}\\路径"
      @async/fs.mkdir(cwd)
      with_comspec_copied("\{cwd}\\回声.exe") <| () => {
        let text = "UNICODE_CWD_OK"
        let pty = @pty.spawn(group, ".\\回声", ["/c", "echo", text], cwd~)
        assert_true(pty.text.read_all().contains(text))
        assert_eq(pty.wait(), 0)
      }
    }
  }
}

///|
// The userland resolver raises before any handle exists, so this exercises
// the no-cleanup failure path.
async test "@pty.spawn raises ERROR_FILE_NOT_FOUND for a non-existent program" {
  guard @async.platform is Windows else { return }
  @async.with_task_group() <| group => {
    try @pty.spawn(group, ".\\non-existent", []) catch {
      @os_error.OsError(_, raw_code=ERROR_FILE_NOT_FOUND, ..) => ()
      error => raise error
    } noraise {
      _ =>
        fail(
          "expected spawn of a non-existent program to raise ERROR_FILE_NOT_FOUND",
        )
    }
  }
}

///|
// A valid executable with a non-existent `cwd` resolves (GetFullPathNameW only
// normalizes the path) and reaches `CreateProcessW`, which fails with
// ERROR_DIRECTORY after pipes + HPCON already exist — exercising the `pid < 0`
// / `EV_SPAWN_FAILED` cleanup branch without triggering Windows's modal "This
// app can't run on your PC" dialog for a corrupt `.exe`. The follow-up spawn
// in the same group is the double-close detector: on unix the equivalent bug
// surfaced as EBADF in whatever ran next, because the recycled fd number got
// closed a second time.
async test "@pty.spawn raises ERROR_DIRECTORY for a non-existent cwd" {
  guard @async.platform is Windows else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-badcwd") <| tmpdir => {
      try @pty.spawn(group, "cmd", [], cwd="\{tmpdir}\\missing") catch {
        @os_error.OsError(_, raw_code=ERROR_DIRECTORY, ..) => ()
        error => raise error
      } noraise {
        _ =>
          fail(
            "expected spawn with a non-existent cwd to raise ERROR_DIRECTORY",
          )
      }
      let pty = @pty.spawn(group, "cmd", ["/c", "echo", "still works"])
      assert_true(pty.text.read_all().contains("still works"))
      assert_eq(pty.wait(), 0)
    }
  }
}

///|
async test "@pty.Pty::resize raises EBADF after the group closed the pty (win32)" {
  guard @async.platform is Windows else { return }
  let mut pty : @pty.Pty? = None
  @async.with_task_group() <| group => {
    pty = Some(@pty.spawn(group, "cmd", ["/c", "echo", "bye"]))
  }
  guard pty is Some(pty) else { fail("pty was not spawned") }
  try pty.resize(rows=10, cols=10) catch {
    @os_error.OsError(_, raw_code=EBADF, ..) => ()
    error => raise error
  } noraise {
    _ => fail("expected resize on a closed pty to raise EBADF")
  }
}

///|
// Guards the ConPTY teardown order recorded in docs/invariants.md: the child
// floods the pseudoconsole and nobody reads the output pipe, so by the time
// the group body returns the pipe is full and the pseudoconsole is blocked
// writing to it. Before Windows 11 24H2 a `ClosePseudoConsole` issued in
// that state never returns, and it runs on the event-loop thread, so no
// timeout can fire either: the failure mode of this test is the CI job's
// `timeout-minutes`, not an assertion. The bound covers the 5000ms grace
// period plus the hard kill.
async test "@pty.spawn cancellation ends a child that floods an unread pty" {
  guard @async.platform is Windows else { return }
  let completed = @async.with_timeout_opt(15000) <| () => {
    @async.with_task_group() <| group => {
      @pty.spawn(
        group,
        "cmd",
        ["/c", "for /L %i in (0,0,1) do @echo flooding the pseudoconsole"],
        no_wait=true,
      )
      |> ignore()
      @async.sleep(1000)
    }
  }
  assert_true(completed is Some(_))
}

///|
async test "@pty.with_pty runs f with the pty and returns its result (win32)" {
  guard @async.platform is Windows else { return }
  let text = @pty.with_pty("cmd", ["/c", "echo", "hello"]) <| pty => {
    pty.text.read_all()
  }
  assert_true(text.contains("hello"))
  assert_eq(@pty.with_pty("cmd", ["/c", "exit", "7"], pty => pty.wait()), 7)
}

///|
async test "@pty.with_pty closes the pty when f returns (win32)" {
  guard @async.platform is Windows else { return }
  // Letting the `Pty` escape is exactly what callers must not do; it is the
  // only way to observe from outside that the terminal was closed. Reading
  // to EOF first lets the child exit on its own before `f` returns.
  let pty = @pty.with_pty("cmd", ["/c", "echo", "bye"]) <| pty => {
    pty.read_all() |> ignore()
    pty
  }
  try pty.resize(rows=10, cols=10) catch {
    @os_error.OsError(_, raw_code=EBADF, ..) => ()
    error => raise error
  } noraise {
    _ => fail("expected resize after with_pty returned to raise EBADF")
  }
}

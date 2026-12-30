///|
// Unix-only behavior tests. Executable fixtures are generated at test time
// under a tmpdir (or taken from PATH), so no platform-specific binaries need
// to be committed.
//
// Tests pick their platform at run time with `@async.platform`, not with
// `#cfg(platform=...)`: a wasm build has no compile-time platform, so it
// would run these on a Windows host too. (`#cfg` stays only where a type
// differs per platform, see `descriptor_number` in pty_wbtest.mbt.)

///|
// Shared with the win32 tests (same blackbox test package).
async fn[T] with_tmpdir(prefix~ : StringView, f : async (String) -> T) -> T {
  let tmpdir = @async/fs.tmpdir(prefix~)
  defer @async.protect_from_cancel() <| () => {
    @async/fs.remove(tmpdir, recursive=true) catch {
      _ => ()
    }
  }
  f(tmpdir)
}

///|
const ENOENT : Int32 = 2

///|
const EACCES : Int32 = 13

///|
const EBADF : Int32 = 9

///|
async test "@pty.spawn" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| g => {
    // `file` is looked up in PATH and becomes `argv[0]`; `args` is `argv[1..]`.
    let pty = @pty.spawn(g, "echo", ["hello"])
    assert_eq(pty.text.read_all(), "hello\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.Pty::wait returns the child's exit code" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    let pty = @pty.spawn(group, "sh", ["-c", "exit 7"])
    assert_eq(pty.wait(), 7)
  }
}

///|
async test "@pty.spawn passes file as argv[0]" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| g => {
    // `$0` in `sh -c` is the shell's own `argv[0]`, so this observes what the
    // child was actually handed rather than what we asked for.
    let pty = @pty.spawn(g, "sh", ["-c", "echo $0"])
    assert_eq(pty.text.read_all(), "sh\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn resolves an absolute file without searching PATH" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| g => {
    let pty = @pty.spawn(g, "/bin/sh", ["-c", "echo $0"])
    assert_eq(pty.text.read_all(), "/bin/sh\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn(cwd~)" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-spawn-cwd") <| tmpdir => {
      let pty = @pty.spawn(
        group,
        "/bin/sh",
        ["-c", "pwd"],
        rows=24,
        cols=80,
        cwd=tmpdir,
      )
      assert_true(pty.text.read_all().contains(tmpdir))
    }
  }
}

///|
async test "@pty.spawn resolves a relative file against cwd" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-relative") <| tmpdir => {
      @async/fs.write_binary(
        "\{tmpdir}/echo.sh",
        b"#!/bin/sh\necho \"$@\"\n",
        create_mode=CreateNew,
        permission=0o755,
      )
      let pty = @pty.spawn(group, "./echo.sh", ["hello"], cwd=tmpdir)
      assert_eq(pty.text.read_all(), "hello\r\n")
      assert_eq(pty.wait(), 0)
    }
  }
}

///|
async test "@pty.spawn handles unicode paths and argv" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-unicode") <| tmpdir => {
      // Unicode exercises the UTF-8 encoding of all three spawn inputs at
      // once: `cwd` (chdir), the resolved file (execve), and argv (echoed
      // back through the pty and decoded by `pty.text.read_all()`). CJK on purpose —
      // unaffected by macOS's NFD filename normalization, so the bytes
      // written are the bytes execve sees on every platform.
      let cwd = "\{tmpdir}/路径"
      @async/fs.mkdir(cwd)
      @async/fs.write_binary(
        "\{cwd}/回声.sh",
        b"#!/bin/sh\necho \"$@\"\n",
        create_mode=CreateNew,
        permission=0o755,
      )
      let pty = @pty.spawn(group, "./回声.sh", ["你好"], cwd~)
      assert_eq(pty.text.read_all(), "你好\r\n")
      assert_eq(pty.wait(), 0)
    }
  }
}

///|
async test "@pty.spawn raises ENOENT for a non-existent program" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    try @pty.spawn(group, "./non-existent", []) catch {
      @os_error.OsError(_, raw_code=ENOENT, ..) => ()
      error => raise error
    } noraise {
      _ => fail("expected spawn(\"./non-existent\") to raise ENOENT")
    }
  }
}

///|
async test "@pty.spawn does not resolve a bare name against cwd through empty PATH entries" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-empty-path") <| tmpdir => {
      // An executable sitting in `cwd` under the bare name being spawned:
      // reading an empty PATH entry as the current directory would run it.
      @async/fs.write_binary(
        "\{tmpdir}/prog",
        b"#!/bin/sh\necho RAN_FROM_CWD\n",
        create_mode=CreateNew,
        permission=0o755,
      )
      for path in ["", ":", ":/nonexistent", "/nonexistent:"] {
        try
          @pty.spawn(
            group,
            "prog",
            [],
            cwd=tmpdir,
            extra_env=Map([("PATH", path)]),
          )
        catch {
          @os_error.OsError(_, raw_code=ENOENT, ..) => ()
          error => raise error
        } noraise {
          _ => fail("expected spawn with PATH=\"\{path}\" to raise ENOENT")
        }
      }
    }
  }
}

///|
async test "@pty.spawn raises EACCES for a file without execute permission" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    with_tmpdir(prefix="moonbit-pty-noexec") <| tmpdir => {
      @async/fs.write_binary(
        "\{tmpdir}/prog",
        b"#!/bin/sh\n",
        create_mode=CreateNew,
        permission=0o644,
      )
      try @pty.spawn(group, "./prog", [], cwd=tmpdir) catch {
        @os_error.OsError(_, raw_code=EACCES, ..) => ()
        error => raise error
      } noraise {
        _ => fail("expected spawn without execute permission to raise EACCES")
      }
    }
  }
}

///|
async test "@pty.spawn applies rows/cols and resize updates the winsize" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    // `stty size` reports the tty winsize as "rows cols"; `read` holds the
    // child until the resize below has happened, so the two reports are
    // strictly ordered. `-echo` keeps the newline we write out of the
    // output stream. The sizes are chosen to make the first report exactly
    // 8 bytes ("31 113\r\n") for read_exactly.
    let pty = @pty.spawn(
      group,
      "sh",
      ["-c", "stty -echo; stty size; read _; stty size"],
      rows=31,
      cols=113,
    )
    assert_eq(pty.read_exactly(8), b"31 113\r\n")
    pty.resize(rows=20, cols=100)
    pty.text.write("\n")
    assert_eq(pty.text.read_all(), "20 100\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.Pty::resize raises EBADF after the group closed the pty" {
  guard !(@async.platform is Windows) else { return }
  let mut pty : @pty.Pty? = None
  @async.with_task_group() <| group => {
    pty = Some(@pty.spawn(group, "true", []))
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
async test "idle pty read waits instead of reporting EOF" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    // `cat` is alive but silent: a read must suspend until data arrives,
    // never surface a spurious EOF — the `EIO => 0` mapping in
    // `_direct_read` sits right next to this behavior, and every consumer's
    // core loop is `while read() > 0`.
    let pty = @pty.spawn(group, "cat", [])
    assert_eq(@async.with_timeout_opt(100, () => pty.read()), None)
    // ^D at line start: canonical mode delivers EOF, cat exits on its own.
    pty.write(b"\x04")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn cancellation kills a running program" {
  guard !(@async.platform is Windows) else { return }
  // `spawn` returns within a few milliseconds, so the 200ms timer reliably
  // fires while the child is still running and the group is blocked on its
  // wait task. The test finishing at all is the real assertion: cancellation
  // must kill the child, or the group would wait on it for 3600 seconds.
  assert_eq(
    @async.with_timeout_opt(200) <| () => {
      @async.with_task_group() <| group => {
        @pty.spawn(group, "sleep", ["3600"]) |> ignore()
      }
    },
    None,
  )
}

///|
async test "@pty.spawn(no_wait=true) lets the group exit without waiting" {
  guard !(@async.platform is Windows) else { return }
  // Same `no_wait` semantics as `@async/process.spawn`: the group exits as
  // soon as its own body is done, cancelling the wait task, which kills the
  // child. Completing inside the timeout (instead of blocking on `sleep` for
  // 3600 seconds until the timeout cancels everything) is the assertion.
  let completed = @async.with_timeout_opt(2000) <| () => {
    @async.with_task_group() <| group => {
      @pty.spawn(group, "sleep", ["3600"], no_wait=true) |> ignore()
    }
  }
  assert_true(completed is Some(_))
}

///|
async test "@pty.Pty::pid is the pid of the spawned child" {
  guard !(@async.platform is Windows) else { return }
  @async.with_task_group() <| group => {
    // `$$` is the shell's own pid, which is the pid fork returned by spawn;
    // the string comparison also proves pid() is a real positive value.
    let pty = @pty.spawn(group, "sh", ["-c", "echo $$"])
    assert_true(pty.pid() > 0)
    assert_eq(pty.text.read_all().trim().to_owned(), pty.pid().to_string())
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn(extra_env~) merges over the inherited environment" {
  guard !(@async.platform is Windows) else { return }
  // Variables only this test process exports, so the child's view is fully
  // determined here: one is inherited untouched, one is overridden by
  // extra_env, one exists only in extra_env.
  @env.set_env_var("MOONBIT_PTY_TEST_INHERITED", "parent")
  @env.set_env_var("MOONBIT_PTY_TEST_OVERRIDDEN", "parent")
  defer {
    @env.unset_env_var("MOONBIT_PTY_TEST_INHERITED")
    @env.unset_env_var("MOONBIT_PTY_TEST_OVERRIDDEN")
  }
  @async.with_task_group() <| group => {
    let pty = @pty.spawn(
      group,
      "sh",
      [
        "-c", "echo \"$MOONBIT_PTY_TEST_INHERITED $MOONBIT_PTY_TEST_OVERRIDDEN $MOONBIT_PTY_TEST_NEW\"",
      ],
      extra_env=Map([
        ("MOONBIT_PTY_TEST_OVERRIDDEN", "child"),
        ("MOONBIT_PTY_TEST_NEW", "new"),
      ]),
    )
    assert_eq(pty.text.read_all(), "parent child new\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
async test "@pty.spawn(inherit_env=false) starts the child with an empty environment" {
  guard !(@async.platform is Windows) else { return }
  // The child not seeing a variable this process exports proves nothing was
  // inherited, without depending on which variables sh leaves alone when
  // they are missing (zsh, for one, synthesizes HOME from passwd). `sh` is
  // deliberately relative: with no PATH in the environment, spawn falls back
  // to "/usr/bin:/bin" to resolve it.
  @env.set_env_var("MOONBIT_PTY_TEST_DROPPED", "parent")
  defer @env.unset_env_var("MOONBIT_PTY_TEST_DROPPED")
  @async.with_task_group() <| group => {
    let pty = @pty.spawn(
      group,
      "sh",
      ["-c", "echo \"${MOONBIT_PTY_TEST_DROPPED-unset} $ONLY_EXTRA\""],
      inherit_env=false,
      extra_env=Map([("ONLY_EXTRA", "kept")]),
    )
    assert_eq(pty.text.read_all(), "unset kept\r\n")
    assert_eq(pty.wait(), 0)
  }
}

///|
/// The cancellation cleanup must finish the child even when closing its
/// terminal cannot: this child ignores SIGHUP (the disposition survives
/// `exec`), so only the cleanup's SIGKILL after the grace period ends it.
/// Without that kill the child leaks — the group no longer waits for it,
/// because the child's `wait_pid` task was itself cancelled.
///
/// The group does not return until the cleanup has reaped the child, so the
/// pid is gone by the time `with_task_group` returns; the poll only makes the
/// probe tolerant of a slow parent-side teardown.
async test "@pty.spawn cancellation kills a child that ignores SIGHUP" {
  guard !(@async.platform is Windows) else { return }
  let mut pid = 0
  @async.with_task_group() <| group => {
    let pty = @pty.spawn(
      group,
      "sh",
      ["-c", "trap '' HUP; printf 'READY\\n'; exec sleep 3600"],
      no_wait=true,
    )
    pid = pty.pid()
    // Returning from the group body cancels the no_wait task. Wait for the
    // marker first so SIGHUP is already ignored when cancellation closes
    // the terminal, regardless of how long the child takes to start.
    assert_eq(pty.read_exactly(7), b"READY\r\n")
  }
  // `kill -0` succeeds only while the pid exists, and a reaped child leaves
  // none behind; SIGKILL itself is asynchronous, hence the bounded poll. The
  // grace period is 5000ms (docs/invariants.md), hence the ~5s bound.
  let mut alive = true
  for _ in 0..<24 {
    if @async/process.run("sh", ["-c", "kill -0 \{pid} 2>/dev/null"]).exit_code !=
      0 {
      alive = false
      break
    }
    @async.sleep(250)
  }
  assert_false(alive)
}

///|
async test "@pty.with_pty runs f with the pty and returns its result" {
  guard !(@async.platform is Windows) else { return }
  assert_eq(
    @pty.with_pty("echo", ["hello"], pty => pty.text.read_all()),
    "hello\r\n",
  )
  assert_eq(@pty.with_pty("sh", ["-c", "exit 7"], pty => pty.wait()), 7)
}

///|
async test "@pty.with_pty hangs up a child that is still running when f returns" {
  guard !(@async.platform is Windows) else { return }
  // Completing inside the timeout is the first assertion: `f` returns at
  // once while `sleep` would run for an hour, so `with_pty` must end the
  // child rather than wait for it.
  let mut pid = 0
  let completed = @async.with_timeout_opt(2000) <| () => {
    @pty.with_pty("sleep", ["3600"], pty => pid = pty.pid())
  }
  assert_true(completed is Some(_))
  // `with_pty` returns only after the child has been reaped, so the pid is
  // already gone: `kill -0` succeeds only while it exists.
  assert_true(
    @async/process.run("sh", ["-c", "kill -0 \{pid} 2>/dev/null"]).exit_code !=
    0,
  )
}

///|
async test "@pty.with_pty closes the pty when f returns" {
  guard !(@async.platform is Windows) else { return }
  // Letting the `Pty` escape is exactly what callers must not do; it is the
  // only way to observe from outside that the terminal was closed.
  let pty = @pty.with_pty("true", [], pty => pty)
  try pty.resize(rows=10, cols=10) catch {
    @os_error.OsError(_, raw_code=EBADF, ..) => ()
    error => raise error
  } noraise {
    _ => fail("expected resize after with_pty returned to raise EBADF")
  }
}

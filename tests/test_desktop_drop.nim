import std/unittest
include memory_profiler/desktop_app

suite "desktop file drops":
  test "directories are watched and files still open":
    let root = getTempDir() / "memory-profiler-desktop-drop-tests"
    removeDir(root)
    let first = root / "first"
    let second = root / "second"
    createDir(first)
    createDir(second)
    let firstFile = first / "first.memprof"
    let secondFile = second / "second.memprof"
    writeFile(firstFile, eventFileMagic & "\t1\n")
    writeFile(secondFile, eventFileMagic & "\t1\n")

    var state = AppState(sessionsDirs: @[], discovered: @[], loaded: @[])
    check state.sessionsDirs.addSessionDirectory(first)
    discard state.rescan()
    state.rescanElapsed = 0.5
    state.openDroppedFiles([second])
    check state.sessionsDirs.len == 2
    check state.discovered.len == 2
    check state.loaded.len == 0
    check state.rescanElapsed == 0
    check state.dropMessage.len == 0

    state.openDroppedFiles([second / ".", firstFile, root / "missing"])
    check state.sessionsDirs.len == 2
    check state.loaded.len == 1
    check state.loaded[0].path == firstFile
    check state.dropMessage.contains("missing")

    let laterFile = second / "later.memprof"
    writeFile(laterFile, eventFileMagic & "\t1\n")
    check state.rescan()
    check state.discovered.len == 3
    check state.loaded.len == 1
    state.unloadSession(0)

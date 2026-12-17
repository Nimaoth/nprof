import std/[os, osproc, strutils, times, unittest]
import memory_profiler/[event_file_format, event_source, file_event_source,
  session_discovery]

let testDir = getTempDir() / "memory-profiler-tests"

proc freshPath(name: string): string =
  createDir(testDir)
  result = testDir / name & eventFileExtension
  removeFile(result)

proc pollAll(source: FileEventSource): ProfileEventBatch =
  ## Polls until the source has caught up with the file.
  while true:
    let batch = source.poll()
    result.addBatch(batch)
    result.state = batch.state
    result.detail = batch.detail
    if batch.state != pssLoading:
      return

suite "event file format":
  test "records round-trip through the line parser":
    var text: string
    text.addAllocateLine(12, 3, 0xdeadbeef'u64, 64, [2'u64], 9)
    text.addReallocateLine(13, 3, 0xdeadbeef'u64, 0x10'u64, 128,
      [4'u64, 7, 12], 9)
    text.addFreeLine(14, 4, 0x10)
    text.addStackLine(9, "main\tfoo.nim(1)\nbar \\ baz")
    let lines = text.splitLines()
    check lines[1].split('\t')[6] == "4,7,12"
    var event: ProfileEvent
    var value: uint64
    var tags: seq[uint64]
    template parse(line: string): ParsedLineKind =
      parseEventLine(line, 0, line.len, event, value, tags)

    check parse(lines[0]) == plkEvent
    check event.kind == pekAllocate
    check event.timestampUs == 12
    check event.threadId == 3
    check event.pointer == 0xdeadbeef'u64
    check event.size == 64
    check event.tagCount == 1
    check tags[event.tagStart] == 2
    check event.stackId == 9

    check parse(lines[1]) == plkEvent
    check event.kind == pekReallocate
    check event.pointer == 0xdeadbeef'u64
    check event.newPointer == 0x10
    check event.size == 128
    check tags[event.tagStart ..< event.tagStart + event.tagCount] ==
      @[4'u64, 7, 12]
    check event.stackId == 9

    check parse(lines[2]) == plkEvent
    check event.kind == pekFree
    check event.pointer == 0x10

    check parse(lines[3]) == plkEvent
    check event.kind == pekDefineStack
    check event.text == "main\tfoo.nim(1)\nbar \\ baz"

  test "untagged allocations write and read an empty tag list":
    var text: string
    text.addAllocateLine(1, 1, 0x10, 8, [], 0)
    check text == "a\t1\t1\t10\t8\t0\t0\n"
    var event: ProfileEvent
    var value: uint64
    var tags: seq[uint64]
    for line in ["a\t1\t1\t10\t8\t0\t0", "a\t1\t1\t10\t8\t0,0\t0"]:
      check parseEventLine(line, 0, line.len, event, value, tags) == plkEvent
      check event.tagCount == 0
    check tags.len == 0

  test "malformed lines are rejected":
    var event: ProfileEvent
    var value: uint64
    var tags: seq[uint64]
    for line in ["a\t1\t2", "x\t1", "a\t1\t2\tzz\t4\t0\t0", "end\t", "",
        "a\t1\t1\t10\t8\t1,\t0", "a\t1\t1\t10\t8\t,1\t0",
        "a\t1\t1\t10\t8\t1,,2\t0", "a\t1\t1\t10\t8\t3,4\t"]:
      check parseEventLine(line, 0, line.len, event, value, tags) == plkInvalid
    check tags.len == 0

suite "file event source":
  test "finished recordings load completely":
    let path = freshPath("finished")
    var writer: EventFileWriter
    writer.open(path)
    writer.defineTag(1, "UI")
    writer.allocate(10, 1, 0x100, 32, [1'u64, 2])
    writer.free(20, 1, 0x100)
    writer.finish(30)
    check hasEndMarker(path)

    let source = newFileEventSource(path)
    let batch = source.pollAll()
    check batch.state == pssComplete
    check batch.events.len == 3
    check batch.events[0].kind == pekDefineTag
    check @(batch.eventTags(batch.events[1])) == @[1'u64, 2]
    check batch.events[2].kind == pekFree
    check source.poll().state == pssComplete
    source.close()

  test "large files load across several polls":
    let path = freshPath("chunked")
    var writer: EventFileWriter
    writer.open(path)
    for index in 0 ..< 1000:
      writer.allocate(uint64(index), 1, uint64(index + 1), 8)
    writer.finish(1000)
    let source = newFileEventSource(path, maxBytesPerPoll = 1024)
    check source.poll().state == pssLoading
    let rest = source.pollAll()
    check rest.state == pssComplete
    source.close()

  test "appended events are read while the file is still being written":
    let path = freshPath("live")
    var writer: EventFileWriter
    writer.open(path)
    let source = newFileEventSource(path)
    check source.poll().state == pssRecording
    check not hasEndMarker(path)

    writer.allocate(1, 1, 0x10, 16)
    writer.flush()
    var batch = source.poll()
    check batch.state == pssRecording
    check batch.events.len == 1

    # A partial line stays buffered until its newline arrives.
    var partial: string
    partial.addFreeLine(2, 1, 0x10)
    let split = partial.len div 2
    var raw = open(path, fmAppend)
    raw.write(partial[0 ..< split])
    raw.flushFile()
    check source.poll().events.len == 0
    raw.write(partial[split .. ^1])
    raw.flushFile()
    batch = source.poll()
    check batch.events.len == 1
    check batch.events[0].kind == pekFree

    var endLine: string
    endLine.addEndLine(3)
    raw.write(endLine)
    raw.close()
    writer.close()
    check source.poll().state == pssComplete
    source.close()

  test "a separate writer process can append while the reader polls":
    let path = freshPath("cross-process")
    let script = testDir / "writer.ps1"
    writeFile(script, """
$w = [System.IO.File]::Open('$1', 'Create', 'Write', 'ReadWrite')
$s = New-Object System.IO.StreamWriter($w)
$s.Write("memprof`t1`n"); $s.Flush()
for ($i = 1; $i -le 50; $i++) {
  $s.Write("a`t$i`t1`t$('{0:x}' -f $i)`t8`t0`t0`n"); $s.Flush()
  Start-Sleep -Milliseconds 5
}
$s.Write("end`t99`n"); $s.Close()
""".replace("$1", path))
    let process = startProcess("powershell.exe",
      args = ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script],
      options = {poUsePath})
    let source = newFileEventSource(path)
    var events = 0
    var state = pssUnconfigured
    for attempt in 0 ..< 2000:
      if fileExists(path):
        let batch = source.poll()
        events += batch.events.len
        state = batch.state
        if state in {pssComplete, pssError}:
          break
      sleep(5)
    discard process.waitForExit()
    process.close()
    check state == pssComplete
    check events == 50
    source.close()

  test "truncated files report an error":
    let path = freshPath("truncated")
    var writer: EventFileWriter
    writer.open(path)
    writer.allocate(1, 1, 0x10, 16)
    writer.close()
    let source = newFileEventSource(path)
    discard source.poll()
    writeFile(path, "")
    check source.poll().state == pssError
    source.close()

  test "files without a header are rejected":
    let path = freshPath("headerless")
    writeFile(path, "a\t1\t1\t10\t8\t0\t0\n")
    let source = newFileEventSource(path)
    check source.poll().state == pssError
    source.close()

suite "session discovery":
  test "lists recordings with their completion status":
    let dir = testDir / "discovery"
    removeDir(dir)
    createDir(dir)
    var done, live: EventFileWriter
    done.open(dir / "done" & eventFileExtension)
    done.finish(1)
    live.open(dir / "live" & eventFileExtension)
    writeFile(dir / "ignored.txt", "")
    let found = discoverSessions(dir)
    check found.len == 2
    for entry in found:
      if entry.name == "done":
        check entry.complete
      else:
        check entry.name == "live"
        check not entry.complete
    live.close()
    check discoverSessions(dir / "missing").len == 0

  test "watches multiple directories without duplicates and rescans them":
    let root = testDir / "multiple-directories"
    removeDir(root)
    let first = root / "first"
    let second = root / "second"
    createDir(first)
    createDir(second)
    var directories: seq[string] = @[]
    check directories.addSessionDirectory(first)
    check directories.addSessionDirectory(second)
    check not directories.addSessionDirectory(first / ".")
    check not directories.addSessionDirectory(root / "missing")
    check directories.len == 2
    check discoverSessions(directories).len == 0

    var writer: EventFileWriter
    writer.open(first / "one" & eventFileExtension)
    writer.finish(1)
    writer.open(second / "two" & eventFileExtension)
    writer.finish(2)
    setLastModificationTime(first / "one" & eventFileExtension,
      fromUnix(1_600_000_000))
    setLastModificationTime(second / "two" & eventFileExtension,
      fromUnix(1_700_000_000))
    var found = discoverSessions(directories)
    require found.len == 2
    check found[0].path == second / "two" & eventFileExtension
    check found[1].path == first / "one" & eventFileExtension

    removeFile(first / "one" & eventFileExtension)
    found = discoverSessions(directories)
    check found.len == 1
    check found[0].path == second / "two" & eventFileExtension

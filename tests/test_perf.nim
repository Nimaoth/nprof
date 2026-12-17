import std/[algorithm, os, strutils, unittest]
import memory_profiler/[event_source, perf_event_source, perf_file_event_source,
  perf_file_format, perf_session, session_discovery]

let testDir = getTempDir() / "memory-profiler-perf-tests"

proc freshPath(name: string): string =
  createDir(testDir)
  result = testDir / name & perfFileExtension
  removeFile(result)

proc pollAll(source: PerfFileEventSource): PerfEventBatch =
  ## Polls until the source has caught up with the file.
  while true:
    let batch = source.poll()
    result.addBatch(batch)
    result.state = batch.state
    result.detail = batch.detail
    result.endTimestampNs = batch.endTimestampNs
    if batch.state != pssLoading:
      return

proc event(kind: PerfEventKind, timestampNs: uint64, threadId = 1'u64,
    nameId = 0'u64, text = ""): PerfEvent =
  PerfEvent(kind: kind, timestampNs: timestampNs, threadId: threadId,
    nameId: nameId, text: text)

suite "perf file format":
  test "records round-trip through the line parser":
    var text: string
    text.addPerfHeaderLine()
    text.addNameLine(7, "draw\tpass\\1")
    text.addBeginLine(1_000, 3, 7)
    text.addEndScopeLine(2_500, 3)
    text.addFrameLine(16_000_000)
    text.addEndLine(20_000_000)
    let lines = text.splitLines()
    var parsed: PerfEvent
    var value: uint64
    template parse(line: string): ParsedLineKind =
      parsePerfLine(line, 0, line.len, parsed, value)

    check parse(lines[0]) == plkHeader
    check value == perfFileVersion
    check parse(lines[1]) == plkEvent
    check parsed.kind == pfkDefineName
    check parsed.nameId == 7
    check parsed.text == "draw\tpass\\1"
    check parse(lines[2]) == plkEvent
    check parsed.kind == pfkBegin
    check parsed.timestampNs == 1_000
    check parsed.threadId == 3
    check parsed.nameId == 7
    check parse(lines[3]) == plkEvent
    check parsed.kind == pfkEnd
    check parsed.timestampNs == 2_500
    check parsed.threadId == 3
    check parse(lines[4]) == plkEvent
    check parsed.kind == pfkFrame
    check parsed.timestampNs == 16_000_000
    check parse(lines[5]) == plkEnd
    check value == 20_000_000

  test "malformed records are rejected":
    var parsed: PerfEvent
    var value: uint64
    for line in ["b\t1\t2", "e\t1", "f\tx", "x\t1", "b\t1\t2\t3\t4",
        "memprof\t1"]:
      check parsePerfLine(line, 0, line.len, parsed, value) == plkInvalid

suite "perf file source":
  test "a finished recording is read completely":
    let path = freshPath("finished")
    var writer: PerfFileWriter
    writer.open(path)
    writer.defineName(1, "frame")
    writer.frame(0)
    writer.beginScope(0, 1, 1)
    writer.endScope(10, 1)
    writer.finish(20)
    let batch = newPerfFileEventSource(path).pollAll()
    check batch.state == pssComplete
    check batch.endTimestampNs == 20
    check batch.events.len == 4
    check hasEndMarker(path)

  test "a recording is read while it is still being written":
    let path = freshPath("live")
    var writer: PerfFileWriter
    writer.open(path)
    let source = newPerfFileEventSource(path)
    writer.defineName(1, "frame")
    writer.beginScope(5, 1, 1)
    writer.flush()
    var batch = source.pollAll()
    check batch.state == pssRecording
    check batch.events.len == 2
    writer.endScope(9, 1)
    writer.flush()
    batch = source.pollAll()
    check batch.events.len == 1
    check batch.events[0].kind == pfkEnd
    writer.close()
    source.close()

  test "live cross-thread batches can precede their frame markers":
    let path = freshPath("reordered-live")
    defer: removeFile(path)
    var writer: PerfFileWriter
    writer.open(path)
    let source = newPerfFileEventSource(path, maxBytesPerPoll = 17)
    let session = newPerfSession("reordered-live")
    writer.defineName(1, "worker")
    writer.defineName(2, "main")
    writer.beginScope(110, 2, 1)
    writer.endScope(140, 2)
    writer.flush()
    discard session.ingest(source.pollAll())
    check session.zoneCount == 1
    check session.frames.len == 0

    writer.frame(0)
    writer.beginScope(10, 1, 2)
    writer.endScope(20, 1)
    writer.flush()
    discard session.ingest(source.pollAll())
    check session.scopeTimeNs(0, [1'u64]) == 30
    check session.scopeTimeNs(0, [2'u64]) == 10
    let version = session.version

    writer.frame(100)
    writer.frame(200)
    writer.flush()
    discard session.ingest(source.pollAll())
    check session.version > version
    check session.completedFrameCount == 2
    check session.scopeTimeNs(0, [1'u64]) == 0
    check session.scopeTimeNs(1, [1'u64]) == 30
    check session.scopeTimeNs(0, [2'u64]) == 10

    writer.beginScope(160, 2, 1)
    writer.endScope(180, 2)
    writer.finish(250)
    discard session.ingest(source.pollAll())
    source.close()
    check session.isComplete
    check session.scopeTimeNs(1, [1'u64]) == 50
    check session.zoneCount == 3
    check session.unmatchedEnds == 0
    check session.threads[0].depths[0].firstZoneEndingAfter(150) == 1
    check session.frameDurationNs(2) == 50

  test "files without a header fail":
    let path = freshPath("headerless")
    writeFile(path, "b\t1\t1\t1\n")
    let batch = newPerfFileEventSource(path).pollAll()
    check batch.state == pssError

  test "both recording kinds are discovered":
    let perfPath = freshPath("discovered")
    var writer: PerfFileWriter
    writer.open(perfPath)
    writer.finish(1)
    var format: RecordingFormat
    check perfPath.detectRecordingFormat(format)
    check format == rfPerfprof
    check format.kind == rkPerformance
    let memPath = testDir / "detected.memprof"
    writeFile(memPath, "memprof\t1\n")
    check memPath.detectRecordingFormat(format)
    check format == rfMemprof
    check format.kind == rkMemory
    let textPath = testDir / "x.txt"
    writeFile(textPath, "not a recording\n")
    check not textPath.detectRecordingFormat(format)
    removeFile(memPath)
    removeFile(textPath)
    var found = false
    for entry in discoverSessions(testDir):
      if entry.path == perfPath:
        found = true
        check entry.kind == rkPerformance
        check entry.complete
    check found
    var single: DiscoveredSession
    check perfPath.discoverSession(single)
    check single.kind == rkPerformance
    check single.name == perfPath.extractFilename.changeFileExt("")
    check not (testDir / "missing.perfprof").discoverSession(single)
    check not testDir.discoverSession(single)

suite "perf session":
  test "zones are stored per thread and depth":
    let session = newPerfSession("test")
    var batch = PerfEventBatch(state: pssRecording)
    batch.events.add event(pfkDefineName, 0, nameId = 1, text = "frame")
    batch.events.add event(pfkDefineName, 0, nameId = 2, text = "update")
    batch.events.add event(pfkBegin, 100, nameId = 1)
    batch.events.add event(pfkBegin, 110, nameId = 2)
    batch.events.add event(pfkEnd, 150)
    batch.events.add event(pfkBegin, 160, nameId = 2)
    batch.events.add event(pfkEnd, 170)
    batch.events.add event(pfkBegin, 120, threadId = 2, nameId = 2)
    batch.events.add event(pfkEnd, 200)
    batch.events.add event(pfkEnd, 300, threadId = 2)
    check session.ingest(batch)
    check session.zoneCount == 4
    check session.threads.len == 2
    check session.threads[0].maxDepth == 2
    check session.threads[0].depths[0] ==
      @[PerfZone(startNs: 100, endNs: 200, nameId: 1)]
    check session.threads[0].depths[1].len == 2
    check session.threads[1].depths[0] ==
      @[PerfZone(startNs: 120, endNs: 300, nameId: 2)]
    check session.firstTimeNs == 100
    check session.currentTimeNs == 300
    check session.scopeName(2) == "update"
    check session.scopeName(9) == "Scope 9"
    check session.threads[0].depths[1].firstZoneEndingAfter(155) == 1

  test "frames total their scopes and skip same-name nesting":
    let session = newPerfSession("test")
    var batch = PerfEventBatch(state: pssRecording)
    batch.events.add event(pfkDefineName, 0, nameId = 1, text = "update")
    batch.events.add event(pfkDefineName, 0, nameId = 2, text = "updateAi")
    batch.events.add event(pfkFrame, 0)
    batch.events.add event(pfkBegin, 10, nameId = 1)
    batch.events.add event(pfkBegin, 20, nameId = 1)
    batch.events.add event(pfkEnd, 30)
    batch.events.add event(pfkEnd, 60)
    batch.events.add event(pfkFrame, 100)
    batch.events.add event(pfkBegin, 110, nameId = 2)
    batch.events.add event(pfkEnd, 115)
    batch.events.add event(pfkFrame, 200)
    discard session.ingest(batch)
    check session.frames.len == 3
    check session.completedFrameCount == 2
    check session.frameDurationNs(0) == 100
    check session.frameIndexAt(150) == 1
    check session.frameIndexAt(0) == 0
    check session.scopeTimeNs(0, [1'u64]) == 50
    check session.scopeTimeNs(1, [1'u64]) == 0
    check session.matchingNameIds("update") == @[1'u64, 2]
    check session.scopeTimeNs(1, session.matchingNameIds("update")) == 5

    discard session.ingest(PerfEventBatch(state: pssComplete,
      endTimestampNs: 250))
    check session.completedFrameCount == 3
    check session.frameDurationNs(2) == 50

  test "late frame boundaries reassign totals without double counting":
    let session = newPerfSession("late frames")
    discard session.ingest(PerfEventBatch(state: pssRecording, events: @[
      event(pfkBegin, 5, nameId = 1),
      event(pfkEnd, 9),
      event(pfkBegin, 10, nameId = 1),
      event(pfkBegin, 20, nameId = 1),
      event(pfkBegin, 30, nameId = 2),
      event(pfkEnd, 40),
      event(pfkEnd, 50),
      event(pfkEnd, 150),
      event(pfkBegin, 100, threadId = 2, nameId = 1),
      event(pfkEnd, 120, threadId = 2),
      event(pfkBegin, 200, threadId = 2, nameId = 2),
      event(pfkEnd, 210, threadId = 2)]))
    check session.frames.len == 0
    discard session.ingest(PerfEventBatch(state: pssRecording,
      events: @[event(pfkFrame, 0)]))
    check session.scopeTimeNs(0, [1'u64]) == 164
    check session.scopeTimeNs(0, [2'u64]) == 20

    # Insert boundaries in reverse order, including a duplicate.
    for timestamp in [200'u64, 100, 10, 100]:
      discard session.ingest(PerfEventBatch(state: pssRecording,
        events: @[event(pfkFrame, timestamp)]))
    check session.frames.len == 4
    check session.scopeTimeNs(0, [1'u64]) == 4
    check session.scopeTimeNs(1, [1'u64]) == 140
    check session.scopeTimeNs(1, [2'u64]) == 10
    check session.scopeTimeNs(2, [1'u64]) == 20
    check session.scopeTimeNs(2, [2'u64]) == 0
    check session.scopeTimeNs(3, [1'u64]) == 0
    check session.scopeTimeNs(3, [2'u64]) == 10
    check session.frameIndexAt(9) == 0
    check session.frameIndexAt(10) == 1
    check session.frameIndexAt(100) == 2
    check session.frameDurationNs(0) == 10
    check session.frameDurationNs(1) == 90
    check session.frameDurationNs(2) == 100
    check session.zoneCount == 6
    check session.unmatchedEnds == 0
    check session.currentTimeNs == 210

  test "an earlier first frame recovers only previously unassigned zones":
    let session = newPerfSession("earlier frame")
    discard session.ingest(PerfEventBatch(state: pssRecording, events: @[
      event(pfkFrame, 100),
      event(pfkBegin, 5, nameId = 1),
      event(pfkEnd, 9),
      event(pfkBegin, 10, nameId = 1),
      event(pfkEnd, 20),
      event(pfkBegin, 110, nameId = 1),
      event(pfkEnd, 120)]))
    discard session.ingest(PerfEventBatch(state: pssRecording,
      events: @[event(pfkFrame, 10)]))
    check session.frames.len == 2
    check session.frameIndexAt(5) == -1
    check session.scopeTimeNs(0, [1'u64]) == 10
    check session.scopeTimeNs(1, [1'u64]) == 10
    discard session.ingest(PerfEventBatch(state: pssComplete,
      events: @[event(pfkFrame, 0)], endTimestampNs: 200))
    check session.scopeTimeNs(0, [1'u64]) == 4
    check session.scopeTimeNs(1, [1'u64]) == 10
    check session.scopeTimeNs(2, [1'u64]) == 10
    check session.firstTimeNs == 0
    check session.currentTimeNs == 200

  test "all cross-thread interleavings match timestamp-ordered ingestion":
    let streams = @[
      @[event(pfkFrame, 0), event(pfkFrame, 100), event(pfkFrame, 200)],
      @[event(pfkBegin, 10, nameId = 1),
        event(pfkBegin, 20, nameId = 1), event(pfkEnd, 30),
        event(pfkEnd, 150)],
      @[event(pfkBegin, 0, threadId = 2, nameId = 2),
        event(pfkEnd, 10, threadId = 2),
        event(pfkBegin, 100, threadId = 2, nameId = 1),
        event(pfkEnd, 130, threadId = 2)]]
    var chronological: seq[PerfEvent]
    var order: seq[int]
    for streamIndex, stream in streams:
      chronological.add stream
      for _ in stream:
        order.add streamIndex
    chronological.sort(proc(a, b: PerfEvent): int =
      cmp(a.timestampNs, b.timestampNs))
    let expected = newPerfSession("ordered")
    discard expected.ingest(PerfEventBatch(state: pssComplete,
      events: chronological, endTimestampNs: 250))
    var permutations = 0
    while true:
      let session = newPerfSession("interleaved")
      var offsets = newSeq[int](streams.len)
      for streamIndex in order:
        let next = streams[streamIndex][offsets[streamIndex]]
        inc offsets[streamIndex]
        discard session.ingest(PerfEventBatch(state: pssRecording,
          events: @[next]))
      discard session.ingest(PerfEventBatch(state: pssComplete,
        endTimestampNs: 250))
      check session.zoneCount == expected.zoneCount
      check session.unmatchedEnds == 0
      check session.firstTimeNs == expected.firstTimeNs
      check session.currentTimeNs == expected.currentTimeNs
      check session.completedFrameCount == expected.completedFrameCount
      for frame in 0 ..< expected.frames.len:
        check session.frameDurationNs(frame) == expected.frameDurationNs(frame)
        for nameId in [1'u64, 2]:
          check session.scopeTimeNs(frame, [nameId]) ==
            expected.scopeTimeNs(frame, [nameId])
      for thread in session.threads:
        for expectedThread in expected.threads:
          if thread.id == expectedThread.id:
            check thread.depths == expectedThread.depths
            for depth, zones in thread.depths:
              for timestamp in [0'u64, 15, 30, 100, 151, 250]:
                check zones.firstZoneEndingAfter(timestamp) ==
                  expectedThread.depths[depth].firstZoneEndingAfter(timestamp)
      inc permutations
      if not order.nextPermutation():
        break
    check permutations == 11_550

  test "unmatched end records are ignored":
    let session = newPerfSession("test")
    var batch = PerfEventBatch(state: pssRecording)
    batch.events.add event(pfkEnd, 10)
    discard session.ingest(batch)
    check session.unmatchedEnds == 1
    check session.zoneCount == 0

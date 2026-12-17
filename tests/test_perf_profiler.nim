import std/[algorithm, atomics, os, strutils, tables, typedthreads, unittest]
import perf_profiler
import memory_profiler/[perf_event_source, perf_file_event_source, perf_session]

proc pollAll(source: PerfFileEventSource): PerfEventBatch =
  while true:
    let batch = source.poll()
    result.addBatch(batch)
    result.state = batch.state
    result.endTimestampNs = batch.endTimestampNs
    if batch.state != pssLoading:
      return

proc worker() {.thread.} =
  for _ in 0 ..< 3:
    prof("job")
    sleep(1)

proc runFrame(frame: int) =
  profilerBeginFrame()
  prof("frame")
  block:
    prof("update")
    prof("update")
    sleep(1)
  block:
    profd("render\t" & $frame)

proc readSession(path: string): PerfSession =
  let source = newPerfFileEventSource(path)
  let batch = source.pollAll()
  source.close()
  check batch.state == pssComplete
  var definedNames: Table[uint64, string]
  var lastTimestamp: Table[uint64, uint64]
  for event in batch.events:
    case event.kind
    of pfkDefineName:
      check event.nameId notin definedNames
      definedNames[event.nameId] = event.text
    of pfkDefineThreadName:
      discard
    of pfkBegin, pfkEnd:
      if event.kind == pfkBegin:
        check event.nameId in definedNames
      check event.timestampNs >= lastTimestamp.getOrDefault(event.threadId)
      check event.timestampNs <= batch.endTimestampNs
      lastTimestamp[event.threadId] = event.timestampNs
    of pfkFrame:
      check event.timestampNs <= batch.endTimestampNs
  check readFile(path).splitLines()[^2].startsWith("end\t")
  result = newPerfSession(path)
  discard result.ingest(batch)

proc countZones(session: PerfSession, name: string): int =
  for thread in session.threads:
    for depth in thread.depths:
      for zone in depth:
        if session.scopeName(zone.nameId) == name:
          inc result

var
  workerReady: Atomic[bool]
  workerMayExit: Atomic[bool]
  workerMayRecord: Atomic[bool]

proc idleWorker() {.thread.} =
  block:
    prof("idle worker")
  workerReady.store(true)
  while not workerMayExit.load():
    sleep(1)

proc busyWorker() {.thread.} =
  while not workerMayExit.load():
    block:
      prof("busy worker")
    workerReady.store(true)

proc restartingWorker() {.thread.} =
  block:
    prof("first recording")
    prof("shared")
  workerReady.store(true)
  while not workerMayRecord.load():
    sleep(1)
  block:
    prof("shared")
    prof("second recording")

proc batchWorker() {.thread.} =
  for _ in 0 ..< 2_000:
    prof("outer")
    prof("inner")

proc resetWorker() =
  workerReady.store(false)
  workerMayExit.store(false)
  workerMayRecord.store(false)

proc waitForWorker() =
  while not workerReady.load():
    sleep(1)

suite "perf profiler library":
  test "scopes from several threads are written as a .perfprof file":
    let path = getTempDir() / "memory-profiler-lib-tests" / "lib" &
      perfProfileExtension
    defer: removeFile(path)
    removeFile(path)
    check not isProfiling()
    check startProfiling(path)
    check isProfiling()
    check not startProfiling(path)
    var thread: Thread[void]
    createThread(thread, worker)
    for frame in 0 ..< 3:
      runFrame(frame)
    joinThread(thread)
    profilerBeginFrame()
    stopProfiling()
    check not isProfiling()
    prof("ignored after stop")

    let source = newPerfFileEventSource(path)
    let batch = source.pollAll()
    source.close()
    check batch.state == pssComplete
    let session = newPerfSession("lib")
    discard session.ingest(batch)
    check session.unmatchedEnds == 0
    check session.threads.len == 2
    check session.completedFrameCount == 4
    # 3 frames x (frame, 2 x update, render) + 3 jobs
    check session.zoneCount == 15 + session.countZones("perfProfiler.flush")
    check session.countZones("perfProfiler.flush") >= 5
    var names: seq[string]
    for name in session.names.values:
      names.add name
    check names.sorted == @["frame", "job", "perfProfiler.flush",
      "render\t0", "render\t1", "render\t2", "update"]
    # Nested same-name scopes count once toward the frame.
    let updateIds = session.matchingNameIds("update")
    let frameIds = session.matchingNameIds("frame")
    for frame in 0 ..< 3:
      check session.scopeTimeNs(frame, updateIds) <=
        session.scopeTimeNs(frame, frameIds)

  test "small batches remain local until stop":
    let path = getTempDir() / "memory-profiler-buffered.perfprof"
    defer: removeFile(path)
    check startProfiling(path, flushIntervalMs = 1_000)
    for _ in 0 ..< 10:
      block:
        prof("buffered")
    stopProfiling()
    let session = readSession(path)
    check session.sourceState == pssComplete
    check session.countZones("buffered") == 10
    check session.countZones("perfProfiler.flush") == 1
    check session.unmatchedEnds == 0

  test "capacity publishes batches instead of individual events":
    let path = getTempDir() / "memory-profiler-capacity.perfprof"
    defer: removeFile(path)
    check startProfiling(path, flushIntervalMs = 1_000)
    for _ in 0 ..< 10_000:
      block:
        prof("buffered")
    stopProfiling()
    let session = readSession(path)
    check session.countZones("buffered") == 10_000
    check session.countZones("perfProfiler.flush") > 1
    check session.countZones("perfProfiler.flush") < 100
    check session.unmatchedEnds == 0
    let flushId = session.matchingNameIds("perfProfiler.flush")[0]
    var batchSizes: seq[int]
    var bufferedBytes = 0
    var maxRecordBytes = 0
    var flushEnd = false
    for line in readFile(path).splitLines():
      if line.startsWith("b\t") and line.endsWith("\t" & $flushId):
        batchSizes.add bufferedBytes
        bufferedBytes = 0
        flushEnd = true
      elif flushEnd:
        check line.startsWith("e\t")
        flushEnd = false
      elif line.startsWith("b\t") or line.startsWith("e\t"):
        bufferedBytes += line.len + 1
        maxRecordBytes = max(maxRecordBytes, line.len + 1)
    for size in batchSizes[0 ..< batchSizes.high]:
      check size >= 64 * 1024
      check size < 64 * 1024 + maxRecordBytes
    check batchSizes[^1] < 64 * 1024

  test "elapsed interval publishes events for live readers":
    let path = getTempDir() / "memory-profiler-live-buffer.perfprof"
    defer: removeFile(path)
    check startProfiling(path, flushIntervalMs = 5)
    block:
      prof("live")
    sleep(10)
    block:
      prof("live")
    let source = newPerfFileEventSource(path)
    var batch: PerfEventBatch
    for _ in 0 ..< 200:
      batch.addBatch(source.pollAll())
      var published = false
      for event in batch.events:
        if event.kind == pfkEnd:
          published = true
      if published:
        break
      sleep(5)
    source.close()
    stopProfiling()
    var begins = 0
    var ends = 0
    for event in batch.events:
      if event.kind == pfkBegin:
        inc begins
      elif event.kind == pfkEnd:
        inc ends
    check begins >= 2
    check ends >= 2
    let session = readSession(path)
    check session.countZones("live") == 2
    check session.unmatchedEnds == 0

  test "concurrent batches preserve names and nested scopes":
    let path = getTempDir() / "memory-profiler-concurrent-batches.perfprof"
    defer: removeFile(path)
    check startProfiling(path, flushIntervalMs = 10)
    var threads: array[4, Thread[void]]
    for thread in threads.mitems:
      createThread(thread, batchWorker)
    for thread in threads.mitems:
      joinThread(thread)
    stopProfiling()
    let session = readSession(path)
    check session.threads.len == 4
    check session.countZones("outer") == 8_000
    check session.countZones("inner") == 8_000
    check session.unmatchedEnds == 0

  test "stop drains an idle thread before it exits":
    let path = getTempDir() / "memory-profiler-idle-thread.perfprof"
    defer: removeFile(path)
    resetWorker()
    check startProfiling(path, flushIntervalMs = 1_000)
    var thread: Thread[void]
    createThread(thread, idleWorker)
    waitForWorker()
    stopProfiling()
    workerMayExit.store(true)
    joinThread(thread)
    let session = readSession(path)
    check session.countZones("idle worker") == 1
    check session.unmatchedEnds == 0
    check session.sourceState == pssComplete

  test "stop waits for active producers without deadlocking":
    let path = getTempDir() / "memory-profiler-busy-thread.perfprof"
    defer: removeFile(path)
    resetWorker()
    check startProfiling(path, flushIntervalMs = 1)
    var thread: Thread[void]
    createThread(thread, busyWorker)
    waitForWorker()
    sleep(10)
    stopProfiling()
    workerMayExit.store(true)
    joinThread(thread)
    let session = readSession(path)
    check session.countZones("busy worker") > 0
    check session.unmatchedEnds == 0
    check session.sourceState == pssComplete

  test "thread-local caches reset between recordings":
    let firstPath = getTempDir() / "memory-profiler-restart-first.perfprof"
    let secondPath = getTempDir() / "memory-profiler-restart-second.perfprof"
    defer: removeFile(firstPath)
    defer: removeFile(secondPath)
    resetWorker()
    check startProfiling(firstPath, flushIntervalMs = 1_000)
    var thread: Thread[void]
    createThread(thread, restartingWorker)
    waitForWorker()
    stopProfiling()
    check startProfiling(secondPath, flushIntervalMs = 1_000)
    workerMayRecord.store(true)
    joinThread(thread)
    block:
      prof("main after restart")
    stopProfiling()
    let first = readSession(firstPath)
    let second = readSession(secondPath)
    check first.countZones("first recording") == 1
    check first.countZones("shared") == 1
    check second.countZones("first recording") == 0
    check second.countZones("shared") == 1
    check second.countZones("second recording") == 1
    check second.countZones("main after restart") == 1
    check first.unmatchedEnds == 0
    check second.unmatchedEnds == 0

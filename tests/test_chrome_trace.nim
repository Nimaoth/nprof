import std/[os, strutils, tables, unittest]
import memory_profiler/[chrome_trace_event_source, event_source,
  perf_event_source, perf_session, session_discovery]

let testDir = getTempDir() / "memory-profiler-chrome-tests"

proc freshPath(name: string): string =
  createDir(testDir)
  result = testDir / name
  removeFile(result)

proc pollAll(source: ChromeTraceEventSource): PerfEventBatch =
  ## Polls until the source has caught up with the file.
  for _ in 0 ..< 10_000:
    let batch = source.poll()
    result.addBatch(batch)
    result.state = batch.state
    result.detail = batch.detail
    result.endTimestampNs = batch.endTimestampNs
    if batch.state != pssLoading:
      return

proc loadTrace(path: string, maxBytesPerPoll = 4 * 1024 * 1024):
    tuple[session: PerfSession, batch: PerfEventBatch] =
  let source = newChromeTraceEventSource(path, maxBytesPerPoll)
  result.batch = source.pollAll()
  source.close()
  result.session = newPerfSession(path)
  discard result.session.ingest(result.batch)

proc nameIdOf(session: PerfSession, name: string): uint64 =
  for nameId, text in session.names:
    if text == name:
      return nameId
  0

proc threadIndex(session: PerfSession, threadId: uint64): int =
  for index, thread in session.threads:
    if thread.id == threadId:
      return index
  -1

proc sampledThreadIndex(session: PerfSession): int =
  for index, thread in session.threads:
    if session.threadName(thread.id).contains(" samples"):
      return index
  -1

const sampleTrace = """{"metadata": {
  "source": "DevTools",
  "nested": {"traceEvents": "decoy", "list": [1, 2, {"a": "]"}]}
},
"traceEvents": [
  {"args":{"name":"CrRendererMain"},"cat":"__metadata","name":"thread_name","ph":"M","pid":10,"tid":11,"ts":0},
  {"args":{"name":"Renderer"},"cat":"__metadata","name":"process_name","ph":"M","pid":10,"tid":0,"ts":0},
  {"args":{},"cat":"x","dur":100,"name":"RunTask","ph":"X","pid":10,"tid":11,"ts":1000,"tdur":90},
  {"args":{},"cat":"x","dur":40,"name":"FunctionCall","ph":"X","pid":10,"tid":11,"ts":1020},
  {"args":{},"cat":"x","name":"Begun","ph":"B","pid":10,"tid":12,"ts":1010},
  {"args":{},"cat":"x","dur":10,"name":"Inner","ph":"X","pid":10,"tid":12,"ts":1030},
  {"args":{},"cat":"x","name":"Begun","ph":"E","pid":10,"tid":12,"ts":1060},
  {"cat":"x","name":"DrawFrame","ph":"I","pid":10,"tid":11,"ts":1000,"s":"t"},
  {"cat":"x","name":"DrawFrame","ph":"I","pid":10,"tid":11,"ts":1100,"s":"t"},
  {"args":{"data":{"id":1}},"cat":"x","name":"Async","ph":"b","pid":10,"tid":11,"ts":1005,"id":"0x1"},
  {"args":{"data":{"id":1}},"cat":"x","name":"Async","ph":"e","pid":10,"tid":11,"ts":1008,"id":"0x1"}
],
"other": 1}
"""

proc checkSampleSession(session: PerfSession) =
  check session.sourceState == pssComplete
  check session.endTimestampNs == 1_100_000'u64

  # Async events are ignored; only the four scope names are defined.
  check session.names.len == 4
  check session.nameIdOf("Async") == 0

  check session.threads.len == 2
  let renderer = session.threadIndex(11)
  let worker = session.threadIndex(12)
  check renderer >= 0
  check worker >= 0
  check session.threadName(11) == "CrRendererMain (Renderer)"
  check session.threadName(12) == "Thread 12 (Renderer)"

  # Thread 11: RunTask with FunctionCall nested inside.
  check session.threads[renderer].depths.len == 2
  check session.threads[renderer].depths[0].len == 1
  check session.threads[renderer].depths[0][0].startNs == 1_000_000'u64
  check session.threads[renderer].depths[0][0].endNs == 1_100_000'u64
  check session.threads[renderer].depths[0][0].nameId ==
    session.nameIdOf("RunTask")
  check session.threads[renderer].depths[1].len == 1
  check session.threads[renderer].depths[1][0].startNs == 1_020_000'u64
  check session.threads[renderer].depths[1][0].endNs == 1_060_000'u64

  # Thread 12: a B/E pair with an X scope nested inside.
  check session.threads[worker].depths.len == 2
  check session.threads[worker].depths[0][0].startNs == 1_010_000'u64
  check session.threads[worker].depths[0][0].endNs == 1_060_000'u64
  check session.threads[worker].depths[0][0].nameId ==
    session.nameIdOf("Begun")
  check session.threads[worker].depths[1][0].startNs == 1_030_000'u64
  check session.threads[worker].depths[1][0].endNs == 1_040_000'u64

  check session.frames.len == 2
  check session.frames[0].startNs == 1_000_000'u64
  check session.frames[1].startNs == 1_100_000'u64
  check session.unmatchedEnds == 0

suite "chrome trace event source":
  test "DevTools object format loads into a session":
    let path = freshPath("devtools.json")
    writeFile(path, sampleTrace)
    let (session, batch) = loadTrace(path)
    check batch.state == pssComplete
    check batch.endTimestampNs == 1_100_000'u64
    checkSampleSession(session)

  test "tiny polls split tokens across reads":
    let path = freshPath("devtools-small-polls.json")
    writeFile(path, sampleTrace)
    let (session, batch) = loadTrace(path, maxBytesPerPoll = 7)
    check batch.state == pssComplete
    checkSampleSession(session)

  test "bare event-array format loads":
    let path = freshPath("bare-array.json")
    writeFile(path, """[
      {"name":"Work","ph":"X","pid":1,"tid":2,"ts":10,"dur":5},
      {"name":"BeginMainThreadFrame","ph":"I","pid":1,"tid":2,"ts":10}
    ]""")
    let (session, batch) = loadTrace(path)
    check batch.state == pssComplete
    check session.threads.len == 1
    check session.threads[0].id == 2'u64
    check session.threads[0].depths[0][0].startNs == 10_000'u64
    check session.threads[0].depths[0][0].endNs == 15_000'u64
    check session.frames.len == 1
    check session.frames[0].startNs == 10_000'u64

  test "unterminated scopes close at the end of the trace":
    let path = freshPath("unterminated.json")
    writeFile(path, """{"traceEvents":[
      {"name":"Task","ph":"B","pid":1,"tid":2,"ts":10},
      {"name":"Late","ph":"X","pid":1,"tid":3,"ts":20,"dur":30}
    ]}""")
    let (session, batch) = loadTrace(path)
    check batch.state == pssComplete
    let first = session.threadIndex(2)
    let second = session.threadIndex(3)
    check session.threads[second].depths[0][0].endNs == 50_000'u64
    # The B scope ends at the latest known timestamp.
    check session.threads[first].depths[0][0].startNs == 10_000'u64
    check session.threads[first].depths[0][0].endNs == 50_000'u64
    check session.unmatchedEnds == 0

  test "truncated event array keeps waiting for data":
    let path = freshPath("truncated.json")
    writeFile(path, """{"traceEvents":[
      {"name":"Task","ph":"X","pid":1,"tid":2,"ts":10,"dur":5},
      {"name":"Half","ph":"X","pid":1,"ti""")
    let source = newChromeTraceEventSource(path)
    let batch = source.pollAll()
    source.close()
    check batch.state == pssRecording
    # The complete first event is already visible.
    let session = newPerfSession(path)
    discard session.ingest(batch)
    check session.names.len == 1

  test "JSON without a traceEvents array fails":
    let path = freshPath("no-events.json")
    writeFile(path, """{"metadata": {"traceEvents": []}}""")
    let source = newChromeTraceEventSource(path)
    let batch = source.pollAll()
    source.close()
    check batch.state == pssError

  test "sampling profiles become a separate lane":
    let path = freshPath("sampled.json")
    writeFile(path, """{"traceEvents":[
      {"args":{"name":"CrRendererMain"},"cat":"__metadata","name":"thread_name","ph":"M","pid":10,"tid":11,"ts":0},
      {"args":{"name":"Renderer"},"cat":"__metadata","name":"process_name","ph":"M","pid":10,"tid":0,"ts":0},
      {"args":{},"cat":"x","dur":100,"name":"RunTask","ph":"X","pid":10,"tid":11,"ts":1000},
      {"args":{"data":{"startTime":1000}},"cat":"disabled-by-default-v8.cpu_profiler","id":"0x1","name":"Profile","ph":"P","pid":10,"tid":11,"ts":1000},
      {"args":{"data":{"cpuProfile":{"nodes":[
          {"callFrame":{"functionName":"(root)","scriptId":0},"id":1},
          {"callFrame":{"functionName":"tick","url":"app.js","lineNumber":1},"id":2,"parent":1},
          {"callFrame":{"functionName":"render(pointer)","codeType":"wasm"},"id":3,"parent":2},
          {"callFrame":{"functionName":"(idle)"},"id":4,"parent":1}
        ],"samples":[2,3,3,4,2]},"timeDeltas":[10,10,10,10,10]}},"cat":"disabled-by-default-v8.cpu_profiler","id":"0x1","name":"ProfileChunk","ph":"P","pid":10,"tid":99,"ts":1200}
    ]}""")
    let (session, batch) = loadTrace(path)
    check batch.state == pssComplete
    # The real thread and the sampled lane are separate.
    check session.threads.len == 2
    check session.threadIndex(11) >= 0
    let lane = session.sampledThreadIndex()
    check lane >= 0
    check session.threadName(session.threads[lane].id) ==
      "CrRendererMain samples (Renderer)"
    # Meta frames are hidden; sampled call frames are named scopes.
    check session.nameIdOf("(root)") == 0
    check session.nameIdOf("(idle)") == 0
    check session.nameIdOf("tick") != 0
    # The idle sample splits `tick`; `render(pointer)` nests inside it.
    check session.threads[lane].depths.len == 2
    check session.threads[lane].depths[0].len == 2
    check session.threads[lane].depths[0][0].startNs == 1_010_000'u64
    check session.threads[lane].depths[0][0].endNs == 1_040_000'u64
    check session.threads[lane].depths[0][0].nameId ==
      session.nameIdOf("tick")
    check session.threads[lane].depths[0][1].startNs == 1_050_000'u64
    check session.threads[lane].depths[0][1].endNs == 1_050_000'u64
    check session.threads[lane].depths[1].len == 1
    check session.threads[lane].depths[1][0].startNs == 1_020_000'u64
    check session.threads[lane].depths[1][0].endNs == 1_040_000'u64
    check session.threads[lane].depths[1][0].nameId ==
      session.nameIdOf("render(pointer)")
    check session.unmatchedEnds == 0

  test "sample nodes span chunks and long gaps split scopes":
    let path = freshPath("sampled-chunks.json")
    writeFile(path, """{"traceEvents":[
      {"args":{"data":{"startTime":1000}},"cat":"disabled-by-default-v8.cpu_profiler","id":"0x7","name":"Profile","ph":"P","pid":1,"tid":2,"ts":1000},
      {"args":{"data":{"cpuProfile":{"nodes":[
          {"callFrame":{"functionName":"(root)"},"id":1},
          {"callFrame":{"functionName":"foo"},"id":2,"parent":1}
        ],"samples":[2]},"timeDeltas":[10]}},"cat":"disabled-by-default-v8.cpu_profiler","id":"0x7","name":"ProfileChunk","ph":"P","pid":1,"tid":3,"ts":1100},
      {"args":{"data":{"cpuProfile":{"samples":[2,2]},"timeDeltas":[50000,10]}},"cat":"disabled-by-default-v8.cpu_profiler","id":"0x7","name":"ProfileChunk","ph":"P","pid":1,"tid":3,"ts":60000}
    ]}""")
    let (session, batch) = loadTrace(path)
    check batch.state == pssComplete
    check session.threads.len == 1
    check session.threadName(session.threads[0].id) == "Thread 2 samples"
    check session.threads[0].depths.len == 1
    # The 50 ms gap closes `foo` at the previous sample and reopens it.
    check session.threads[0].depths[0].len == 2
    check session.threads[0].depths[0][0].startNs == 1_010_000'u64
    check session.threads[0].depths[0][0].endNs == 1_010_000'u64
    check session.threads[0].depths[0][1].startNs == 51_010_000'u64
    check session.threads[0].depths[0][1].endNs == 51_020_000'u64
    check session.endTimestampNs == 51_020_000'u64

suite "recording format detection":
  test "formats are detected from content, not extensions":
    var format = rfMemprof
    let memprof = freshPath("detected.chrometrace")
    writeFile(memprof, "memprof\t1\n")
    check memprof.detectRecordingFormat(format)
    check format == rfMemprof
    check format.kind == rkMemory

    let perfprof = freshPath("detected.json")
    writeFile(perfprof, "perfprof\t1\n")
    check perfprof.detectRecordingFormat(format)
    check format == rfPerfprof
    check format.kind == rkPerformance

    let chrome = freshPath("detected.perfprof")
    writeFile(chrome, "\xEF\xBB\xBF \n" & sampleTrace)
    check chrome.detectRecordingFormat(format)
    check format == rfChromeTrace
    check format.kind == rkPerformance

    let unknown = freshPath("unknown.memprof")
    writeFile(unknown, "something else entirely")
    check not unknown.detectRecordingFormat(format)

  test "chrome traces are discovered with JSON completeness":
    let complete = freshPath("complete-trace.json")
    writeFile(complete, sampleTrace)
    var session = default(DiscoveredSession)
    check complete.discoverSession(session)
    check session.kind == rkPerformance
    check session.format == rfChromeTrace
    check session.complete

    let truncated = freshPath("truncated-trace.json")
    writeFile(truncated, """{"traceEvents":[
      {"name":"Task","ph":"X","pid":1,"ti""")
    check truncated.discoverSession(session)
    check session.format == rfChromeTrace
    check not session.complete

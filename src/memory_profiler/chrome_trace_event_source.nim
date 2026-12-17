## Reads a Chrome trace (the "Trace Event Format" JSON that Chrome's
## DevTools performance panel and `chrome://tracing` export) as a
## performance-event source. Both shapes are supported: an object with a
## `traceEvents` array, and a bare event array.
##
## Synchronous scopes come from `X` (complete) and `B`/`E` (duration)
## events. `X` events of one thread must be ordered by start time, which
## Chrome's exports guarantee; small violations are clamped rather than
## rejected. Metadata (`M`) events provide thread and process names, and
## `DrawFrame` instants mark frame boundaries, falling back to
## `BeginMainThreadFrame`, then `BeginFrame`, when a trace has none.
##
## V8 CPU-sampling data (`Profile` and `ProfileChunk` events) becomes
## scopes on a separate synthetic lane per profile, labeled after the
## profiled thread, such as `CrRendererMain samples (Renderer)`. Sample
## stacks are diffed between consecutive samples: a call frame spans from
## the first sample containing it to the first sample without it. `(idle)`
## samples and gaps longer than `sampleGapUs` close the whole stack. Async,
## flow, counter, and other event kinds are ignored.
##
## Timestamps in the file are microseconds; emitted events use nanoseconds
## like every other source. Scopes are emitted while the file loads; frame
## markers, thread names, and unterminated scopes are emitted once the
## event array is complete.

import std/[os, strutils, syncio, tables]
import memory_profiler/[perf_event_source, profiling]

include nuigi/util/compat2

const
  defaultChromeTraceMaxBytesPerPoll* = 4 * 1024 * 1024
  sampleGapUs = 30_000.0
    ## Sample gaps longer than this close the sampled stack instead of
    ## bridging unrelated work.
  sampledLaneBit = 1'u64 shl 63
    ## Marks synthetic sampled-lane keys and thread IDs.

type
  ChromeTraceStage = enum
    ctsPrelude  ## Before the opening `[` of the event array.
    ctsEvents   ## Inside the event array.
    ctsDone     ## The event array has been closed.

  RawProfileNode = object
    ## One `cpuProfile.nodes` entry: a call frame in the profile's tree.
    id: int
    parent: int
    name: string  ## `callFrame.functionName`.

  RawTraceEvent = object
    ## The fields of one trace-event object that this source consumes.
    phase: char
    name: string
    argName: string  ## `args.name`, used by metadata events.
    id: string       ## The event's `id` field when it is a string.
    tsUs: float64
    durUs: float64
    hasTs: bool
    pid: uint64
    tid: uint64
    startTimeUs: float64  ## `args.data.startTime` of `Profile` events.
    hasStartTime: bool
    nodes: seq[RawProfileNode]  ## `args.data.cpuProfile.nodes`.
    samples: seq[int]           ## `args.data.cpuProfile.samples`.
    timeDeltas: seq[float64]    ## `args.data.timeDeltas`, microseconds.

  OpenChromeScope = object
    endNs: uint64
    hasEnd: bool  ## `X` scopes know their end; `B` scopes wait for an `E`.

  ChromeThread = object
    key: uint64  ## pid in the upper 32 bits, tid in the lower.
    emittedId: uint64
    lastNs: uint64  ## Timestamp of the last emitted event on this thread.
    open: seq[OpenChromeScope]
    sampled: bool      ## A synthetic lane holding sampled scopes.
    sourceKey: uint64  ## For sampled lanes, the profiled thread's key.

  SampleNodeKind = enum
    snNormal
    snRoot  ## `(root)`; never shown.
    snIdle  ## `(idle)`; clears the sampled stack.

  SampleNode = object
    parent: int
    nameId: uint64
    kind: SampleNodeKind

  SampleProfile = object
    ## One V8 sampling profile (`Profile` plus `ProfileChunk` events).
    pid: uint64
    tid: uint64      ## The profiled thread.
    threadSlot: int  ## Synthetic lane; -1 until the first sample.
    clockUs: float64
    nodes: Table[int, SampleNode]
    openNodes: seq[int]  ## Node IDs of the currently open sampled scopes.

  ChromeTraceEventSource* = ref object of PerfEventSource
    path*: string
    file: File
    isOpen: bool
    offset: int64
    pending: string
    stage: ChromeTraceStage
    depth: int        ## Container depth while scanning the prelude.
    lastKey: string   ## Last object key seen at depth 1 in the prelude.
    failed: bool
    failure: string
    finished: bool
    names: Table[string, uint64]
    nextNameId: uint64
    threadSlots: Table[uint64, int]
    threads: seq[ChromeThread]
    claimedThreadIds: Table[uint64, int]
    threadNames: Table[uint64, string]   ## Keyed like `ChromeThread.key`.
    processNames: Table[uint64, string]  ## Keyed by pid.
    profileSlots: Table[string, int]     ## "`pid`/`id`" to profile index.
    profiles: seq[SampleProfile]
    drawFrameNs: seq[uint64]
    mainFrameNs: seq[uint64]
    beginFrameNs: seq[uint64]
    maxNs: uint64
    maxBytesPerPoll: int
    event: RawTraceEvent  ## Scratch to avoid per-event allocations.
    key: string           ## Scratch for object keys.
    stack: seq[int]       ## Scratch for sample stacks.

proc newChromeTraceEventSource*(path: string,
    maxBytesPerPoll = defaultChromeTraceMaxBytesPerPoll):
    ChromeTraceEventSource =
  ChromeTraceEventSource(path: path,
    maxBytesPerPoll: max(1, maxBytesPerPoll))

# --- JSON scanning helpers --------------------------------------------------

const jsonWhitespace = {' ', '\t', '\n', '\r'}

proc skipJsonWs(data: string, pos: var int, finish: int) =
  while pos < finish and data[pos] in jsonWhitespace:
    inc pos

proc scanJsonString(data: string, pos: var int, finish: int): bool =
  ## `data[pos]` must be `"`. Advances past the closing quote without
  ## decoding. Returns false when the string is not complete in `data`.
  inc pos
  while pos < finish:
    case data[pos]
    of '\\':
      inc pos, 2
    of '"':
      inc pos
      return true
    else:
      inc pos
  false

proc scanBalancedObject(data: string, pos: var int, finish: int): bool =
  ## `data[pos]` must be `{`. Advances past the matching `}`, honoring
  ## strings. Returns false when the object is not complete in `data`.
  var depth = 0
  while pos < finish:
    case data[pos]
    of '"':
      if not scanJsonString(data, pos, finish):
        return false
    of '{', '[':
      inc depth
      inc pos
    of '}', ']':
      dec depth
      inc pos
      if depth == 0:
        return true
    else:
      inc pos
  false

proc addUtf8(output: var string, code: int) =
  if code < 0x80:
    output.add char(code)
  elif code < 0x800:
    output.add char(0xC0 or (code shr 6))
    output.add char(0x80 or (code and 0x3F))
  elif code < 0x10000:
    output.add char(0xE0 or (code shr 12))
    output.add char(0x80 or ((code shr 6) and 0x3F))
    output.add char(0x80 or (code and 0x3F))
  else:
    output.add char(0xF0 or (code shr 18))
    output.add char(0x80 or ((code shr 12) and 0x3F))
    output.add char(0x80 or ((code shr 6) and 0x3F))
    output.add char(0x80 or (code and 0x3F))

proc readHex4(data: string, pos: var int, finish: int,
    value: var int): bool =
  if pos + 4 > finish:
    return false
  value = 0
  for _ in 0 ..< 4:
    let c = data[pos]
    value = value shl 4
    case c
    of '0' .. '9': value += ord(c) - ord('0')
    of 'a' .. 'f': value += ord(c) - ord('a') + 10
    of 'A' .. 'F': value += ord(c) - ord('A') + 10
    else: return false
    inc pos
  true

proc decodeJsonString(data: string, pos: var int, finish: int,
    output: var string): bool =
  ## `data[pos]` must be `"`. Decodes into `output` and advances past the
  ## closing quote.
  output.setLen(0)
  inc pos
  while pos < finish:
    let c = data[pos]
    case c
    of '"':
      inc pos
      return true
    of '\\':
      inc pos
      if pos >= finish:
        return false
      case data[pos]
      of '"': output.add '"'; inc pos
      of '\\': output.add '\\'; inc pos
      of '/': output.add '/'; inc pos
      of 'b': output.add '\b'; inc pos
      of 'f': output.add '\f'; inc pos
      of 'n': output.add '\n'; inc pos
      of 'r': output.add '\r'; inc pos
      of 't': output.add '\t'; inc pos
      of 'u':
        inc pos
        var code = 0
        if not readHex4(data, pos, finish, code):
          return false
        if code >= 0xD800 and code <= 0xDBFF and pos + 1 < finish and
            data[pos] == '\\' and data[pos + 1] == 'u':
          var low = 0
          var pairPos = pos + 2
          if readHex4(data, pairPos, finish, low) and
              low >= 0xDC00 and low <= 0xDFFF:
            code = 0x10000 + ((code - 0xD800) shl 10) + (low - 0xDC00)
            pos = pairPos
        output.addUtf8(code)
      else:
        return false
    else:
      output.add c
      inc pos
  false

proc parseJsonNumber(data: string, pos: var int, finish: int,
    value: var float64): bool =
  var negative = false
  if pos < finish and data[pos] == '-':
    negative = true
    inc pos
  if pos >= finish or data[pos] notin {'0' .. '9'}:
    return false
  var number = 0.0
  while pos < finish and data[pos] in {'0' .. '9'}:
    number = number * 10 + float64(ord(data[pos]) - ord('0'))
    inc pos
  if pos < finish and data[pos] == '.':
    inc pos
    if pos >= finish or data[pos] notin {'0' .. '9'}:
      return false
    var scale = 0.1
    while pos < finish and data[pos] in {'0' .. '9'}:
      number += float64(ord(data[pos]) - ord('0')) * scale
      scale *= 0.1
      inc pos
  if pos < finish and data[pos] in {'e', 'E'}:
    inc pos
    var expNegative = false
    if pos < finish and data[pos] in {'+', '-'}:
      expNegative = data[pos] == '-'
      inc pos
    if pos >= finish or data[pos] notin {'0' .. '9'}:
      return false
    var exponent = 0
    while pos < finish and data[pos] in {'0' .. '9'}:
      exponent = min(exponent * 10 + ord(data[pos]) - ord('0'), 400)
      inc pos
    var factor = 1.0
    for _ in 0 ..< exponent:
      factor *= 10.0
    if expNegative: number /= factor
    else: number *= factor
  value = if negative: -number else: number
  true

proc skipJsonValue(data: string, pos: var int, finish: int): bool =
  ## Skips one value of any type. The value must be complete in `data`.
  skipJsonWs(data, pos, finish)
  if pos >= finish:
    return false
  case data[pos]
  of '"':
    scanJsonString(data, pos, finish)
  of '{', '[':
    scanBalancedObject(data, pos, finish)
  else:
    while pos < finish and data[pos] notin {',', '}', ']'} + jsonWhitespace:
      inc pos
    true

# --- trace-event object parsing ---------------------------------------------

proc reset(event: var RawTraceEvent) =
  event.phase = '\0'
  event.name.setLen(0)
  event.argName.setLen(0)
  event.id.setLen(0)
  event.tsUs = 0
  event.durUs = 0
  event.hasTs = false
  event.pid = 0
  event.tid = 0
  event.startTimeUs = 0
  event.hasStartTime = false
  event.nodes.setLen(0)
  event.samples.setLen(0)
  event.timeDeltas.setLen(0)

proc toId(number: float64): uint64 =
  if number <= 0: 0'u64 else: uint64(number)

proc parseNumberArray(data: string, pos: var int, finish: int,
    output: var seq[float64]): bool =
  ## Parses a JSON array of numbers, appending to `output`. Non-array
  ## values are skipped.
  skipJsonWs(data, pos, finish)
  if pos >= finish:
    return false
  if data[pos] != '[':
    return skipJsonValue(data, pos, finish)
  inc pos
  var number = 0.0
  while true:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      return false
    case data[pos]
    of ']':
      inc pos
      return true
    of ',':
      inc pos
    else:
      if not parseJsonNumber(data, pos, finish, number):
        return false
      output.add number

proc parseIntArray(data: string, pos: var int, finish: int,
    output: var seq[int]): bool =
  ## Like `parseNumberArray` for integer values.
  skipJsonWs(data, pos, finish)
  if pos >= finish:
    return false
  if data[pos] != '[':
    return skipJsonValue(data, pos, finish)
  inc pos
  var number = 0.0
  while true:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      return false
    case data[pos]
    of ']':
      inc pos
      return true
    of ',':
      inc pos
    else:
      if not parseJsonNumber(data, pos, finish, number):
        return false
      output.add int(number)

template parseObjectFields(data: string, pos: var int, finish: int,
    key: var string, onField: untyped): untyped =
  ## Parses `{ "key": value, ... }`, invoking `onField` with the cursor on
  ## each value and the field name in `key`. `onField` must consume the
  ## value and evaluate to false on malformed input. Non-object values are
  ## skipped.
  block fields:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      break fields
    if data[pos] != '{':
      if not skipJsonValue(data, pos, finish):
        break fields
      return true
    inc pos
    while true:
      skipJsonWs(data, pos, finish)
      if pos >= finish:
        break fields
      case data[pos]
      of '}':
        inc pos
        return true
      of ',':
        inc pos
      of '"':
        if not decodeJsonString(data, pos, finish, key):
          break fields
        skipJsonWs(data, pos, finish)
        if pos >= finish or data[pos] != ':':
          break fields
        inc pos
        skipJsonWs(data, pos, finish)
        if pos >= finish:
          break fields
        if not onField:
          break fields
      else:
        break fields
  return false

proc parseCallFrame(data: string, pos: var int, finish: int,
    name: var string, key: var string): bool =
  ## Parses a `callFrame` object, extracting `functionName`.
  parseObjectFields(data, pos, finish, key):
    if key == "functionName" and data[pos] == '"':
      decodeJsonString(data, pos, finish, name)
    else:
      skipJsonValue(data, pos, finish)

proc parseProfileNode(data: string, pos: var int, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses one `cpuProfile.nodes` entry and appends it to `event.nodes`.
  skipJsonWs(data, pos, finish)
  if pos >= finish:
    return false
  if data[pos] != '{':
    return skipJsonValue(data, pos, finish)
  inc pos
  var node = RawProfileNode(id: 0, parent: 0, name: "")
  var number = 0.0
  while true:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      return false
    case data[pos]
    of '}':
      inc pos
      if node.id > 0:
        event.nodes.add node
      return true
    of ',':
      inc pos
    of '"':
      if not decodeJsonString(data, pos, finish, key):
        return false
      skipJsonWs(data, pos, finish)
      if pos >= finish or data[pos] != ':':
        return false
      inc pos
      skipJsonWs(data, pos, finish)
      if pos >= finish:
        return false
      if key == "id":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        node.id = int(number)
      elif key == "parent":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        node.parent = int(number)
      elif key == "callFrame":
        if not parseCallFrame(data, pos, finish, node.name, key):
          return false
      elif not skipJsonValue(data, pos, finish):
        return false
    else:
      return false

proc parseNodeArray(data: string, pos: var int, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses the `cpuProfile.nodes` array. Non-array values are skipped.
  skipJsonWs(data, pos, finish)
  if pos >= finish:
    return false
  if data[pos] != '[':
    return skipJsonValue(data, pos, finish)
  inc pos
  while true:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      return false
    case data[pos]
    of ']':
      inc pos
      return true
    of ',':
      inc pos
    else:
      if not parseProfileNode(data, pos, finish, event, key):
        return false

proc parseCpuProfile(data: string, pos: var int, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses `args.data.cpuProfile`, extracting nodes and samples.
  parseObjectFields(data, pos, finish, key):
    if key == "nodes":
      parseNodeArray(data, pos, finish, event, key)
    elif key == "samples":
      parseIntArray(data, pos, finish, event.samples)
    else:
      skipJsonValue(data, pos, finish)

proc parseArgsData(data: string, pos: var int, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses `args.data`, extracting the sampling-profile fields.
  parseObjectFields(data, pos, finish, key):
    if key == "startTime":
      var number = 0.0
      if not parseJsonNumber(data, pos, finish, number):
        return false
      event.startTimeUs = number
      event.hasStartTime = true
      true
    elif key == "cpuProfile":
      parseCpuProfile(data, pos, finish, event, key)
    elif key == "timeDeltas":
      parseNumberArray(data, pos, finish, event.timeDeltas)
    else:
      skipJsonValue(data, pos, finish)

proc parseArgs(data: string, pos: var int, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses the `args` object, extracting `name` and `data` fields.
  parseObjectFields(data, pos, finish, key):
    if key == "name" and data[pos] == '"':
      decodeJsonString(data, pos, finish, event.argName)
    elif key == "data":
      parseArgsData(data, pos, finish, event, key)
    else:
      skipJsonValue(data, pos, finish)

proc parseTraceEvent(data: string, start, finish: int,
    event: var RawTraceEvent, key: var string): bool =
  ## Parses one complete event object in `data[start ..< finish]`.
  event.reset()
  var pos = start
  skipJsonWs(data, pos, finish)
  if pos >= finish or data[pos] != '{':
    return false
  inc pos
  var number = 0.0
  while true:
    skipJsonWs(data, pos, finish)
    if pos >= finish:
      return false
    case data[pos]
    of '}':
      inc pos
      return true
    of ',':
      inc pos
    of '"':
      if not decodeJsonString(data, pos, finish, key):
        return false
      skipJsonWs(data, pos, finish)
      if pos >= finish or data[pos] != ':':
        return false
      inc pos
      skipJsonWs(data, pos, finish)
      if pos >= finish:
        return false
      template decodeInto(target: untyped) =
        if data[pos] != '"' or not decodeJsonString(data, pos, finish, target):
          return false
      if key == "ph":
        var phase = ""
        decodeInto(phase)
        event.phase = if phase.len == 1: phase[0] else: '\0'
      elif key == "name":
        decodeInto(event.name)
      elif key == "ts":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        event.tsUs = number
        event.hasTs = true
      elif key == "dur":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        event.durUs = number
      elif key == "pid":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        event.pid = toId(number)
      elif key == "tid":
        if not parseJsonNumber(data, pos, finish, number):
          return false
        event.tid = toId(number)
      elif key == "id":
        if data[pos] == '"':
          if not decodeJsonString(data, pos, finish, event.id):
            return false
        elif not skipJsonValue(data, pos, finish):
          return false
      elif key == "args":
        if not parseArgs(data, pos, finish, event, key):
          return false
      elif not skipJsonValue(data, pos, finish):
        return false
    else:
      return false

# --- event conversion ---------------------------------------------------------

proc fail(source: ChromeTraceEventSource, message: string) =
  source.failed = true
  source.failure = message
  if source.isOpen:
    source.file.close()
    source.isOpen = false

proc toNs(us: float64): uint64 =
  if us <= 0: 0'u64 else: uint64(us * 1000.0 + 0.5)

proc threadKey(pid, tid: uint64): uint64 =
  (pid shl 32) or (tid and 0xFFFF_FFFF'u64)

proc threadSlot(source: ChromeTraceEventSource, pid, tid: uint64): int =
  let key = threadKey(pid, tid)
  result = source.threadSlots.getOrDefault(key, -1)
  if result < 0:
    result = source.threads.len
    # Keep the plain tid as the visible thread ID unless another process
    # already uses it.
    var emitted = tid
    if source.claimedThreadIds.getOrDefault(emitted, -1) >= 0:
      emitted = key
    source.claimedThreadIds[emitted] = result
    source.threadSlots[key] = result
    source.threads.add ChromeThread(key: key, emittedId: emitted)

proc internName(source: ChromeTraceEventSource, name: string,
    batch: var PerfEventBatch): uint64 =
  result = source.names.getOrDefault(name, 0)
  if result == 0:
    inc source.nextNameId
    result = source.nextNameId
    source.names[name] = result
    batch.events.add PerfEvent(kind: pfkDefineName, nameId: result,
      text: name)

proc emitEnd(source: ChromeTraceEventSource, slot: int, timestampNs: uint64,
    batch: var PerfEventBatch) =
  template thread: untyped = source.threads[slot]
  let ns = max(timestampNs, thread.lastNs)
  batch.events.add PerfEvent(kind: pfkEnd, timestampNs: ns,
    threadId: thread.emittedId)
  thread.lastNs = ns
  source.maxNs = max(source.maxNs, ns)

proc settleScopes(source: ChromeTraceEventSource, slot: int,
    timestampNs: uint64, batch: var PerfEventBatch) =
  ## Closes `X` scopes that ended at or before `timestampNs`.
  template thread: untyped = source.threads[slot]
  while thread.open.len > 0:
    let top = thread.open[^1]
    if not top.hasEnd or top.endNs > timestampNs:
      break
    discard thread.open.pop()
    source.emitEnd(slot, top.endNs, batch)

proc beginScope(source: ChromeTraceEventSource, slot: int,
    startNs, endNs: uint64, hasEnd: bool, nameId: uint64,
    batch: var PerfEventBatch) =
  template thread: untyped = source.threads[slot]
  let start = max(startNs, thread.lastNs)
  source.settleScopes(slot, start, batch)
  var finish = max(endNs, start)
  if hasEnd and thread.open.len > 0:
    # A scope partially overlapping its parent is clamped to keep nesting.
    let top = thread.open[^1]
    if top.hasEnd and finish > top.endNs:
      finish = top.endNs
  batch.events.add PerfEvent(kind: pfkBegin, timestampNs: start,
    threadId: thread.emittedId, nameId: nameId)
  thread.lastNs = start
  source.maxNs = max(source.maxNs, start)
  thread.open.add OpenChromeScope(endNs: finish, hasEnd: hasEnd)

proc endScope(source: ChromeTraceEventSource, slot: int,
    timestampNs: uint64, batch: var PerfEventBatch) =
  template thread: untyped = source.threads[slot]
  let ns = max(timestampNs, thread.lastNs)
  source.settleScopes(slot, ns, batch)
  var hasOpenDurationScope = false
  for index in 0 ..< thread.open.len:
    if not thread.open[index].hasEnd:
      hasOpenDurationScope = true
      break
  if not hasOpenDurationScope:
    return  # Unmatched `E`; ignored like unmatched ends elsewhere.
  # `X` scopes still open above the `B` scope would outlive it; close them.
  while thread.open.len > 0:
    let top = thread.open.pop()
    source.emitEnd(slot, ns, batch)
    if not top.hasEnd:
      break

proc sampledLaneLabel(source: ChromeTraceEventSource,
    sourceKey: uint64): string =
  result = source.threadNames.getOrDefault(sourceKey, "")
  if result.len == 0:
    result = "Thread " & $(sourceKey and 0xFFFF_FFFF'u64)
  result.add " samples"
  let process = source.processNames.getOrDefault(sourceKey shr 32, "")
  if process.len > 0:
    result.add " (" & process & ")"

proc profileIndex(source: ChromeTraceEventSource): int =
  ## Finds or creates the sampling profile addressed by the current event's
  ## pid and `id`.
  let key = $source.event.pid & "/" & source.event.id
  result = source.profileSlots.getOrDefault(key, -1)
  if result < 0:
    result = source.profiles.len
    source.profileSlots[key] = result
    # Chunks arriving before their `Profile` event fall back to the chunk's
    # own thread and timestamp.
    let startUs =
      if source.event.hasStartTime: source.event.startTimeUs
      elif source.event.hasTs: source.event.tsUs
      else: 0.0
    source.profiles.add SampleProfile(pid: source.event.pid,
      tid: source.event.tid, threadSlot: -1, clockUs: startUs)

proc sampledLaneSlot(source: ChromeTraceEventSource, profileIdx: int,
    batch: var PerfEventBatch): int =
  ## The profile's synthetic lane, created on the first emitted scope.
  template profile: untyped = source.profiles[profileIdx]
  result = profile.threadSlot
  if result >= 0:
    return
  result = source.threads.len
  let sourceKey = threadKey(profile.pid, profile.tid)
  var emitted = sampledLaneBit or uint64(profileIdx)
  while source.claimedThreadIds.getOrDefault(emitted, -1) >= 0:
    inc emitted
  source.claimedThreadIds[emitted] = result
  source.threadSlots[emitted] = result
  source.threads.add ChromeThread(key: emitted, emittedId: emitted,
    sampled: true, sourceKey: sourceKey)
  profile.threadSlot = result
  # Label the lane right away; `finalize` re-emits it with any metadata
  # that arrives later.
  batch.events.add PerfEvent(kind: pfkDefineThreadName, threadId: emitted,
    text: source.sampledLaneLabel(sourceKey))

proc emitSampleBegin(source: ChromeTraceEventSource, slot: int,
    nameId: uint64, timestampNs: uint64, batch: var PerfEventBatch) =
  template thread: untyped = source.threads[slot]
  let ns = max(timestampNs, thread.lastNs)
  batch.events.add PerfEvent(kind: pfkBegin, timestampNs: ns,
    threadId: thread.emittedId, nameId: nameId)
  thread.lastNs = ns
  source.maxNs = max(source.maxNs, ns)

proc setSampleStack(source: ChromeTraceEventSource, profileIdx: int,
    tsUs: float64, batch: var PerfEventBatch) =
  ## Makes `source.stack` the profile's open stack at `tsUs`: scopes
  ## leaving the common prefix close and new ones open.
  template profile: untyped = source.profiles[profileIdx]
  var common = 0
  while common < profile.openNodes.len and common < source.stack.len and
      profile.openNodes[common] == source.stack[common]:
    inc common
  if profile.openNodes.len == common and source.stack.len == common:
    return
  let slot = source.sampledLaneSlot(profileIdx, batch)
  let ns = toNs(tsUs)
  var index = profile.openNodes.len
  while index > common:
    source.emitEnd(slot, ns, batch)
    dec index
  profile.openNodes.setLen(common)
  index = common
  while index < source.stack.len:
    let nodeId = source.stack[index]
    let nameId = profile.nodes.getOrDefault(nodeId,
      SampleNode(parent: 0, nameId: 0, kind: snNormal)).nameId
    source.emitSampleBegin(slot, nameId, ns, batch)
    profile.openNodes.add nodeId
    inc index

proc applySample(source: ChromeTraceEventSource, profileIdx: int,
    nodeId: int, tsUs: float64, batch: var PerfEventBatch) =
  template profile: untyped = source.profiles[profileIdx]
  if not profile.nodes.hasKey(nodeId):
    return  # A sample referencing an unknown node is ignored.
  # Build the stack outermost-first, dropping meta nodes.
  source.stack.setLen(0)
  var current = nodeId
  var idle = false
  var steps = 0
  while current != 0 and steps < 512:
    inc steps
    let node = profile.nodes.getOrDefault(current,
      SampleNode(parent: 0, nameId: 0, kind: snRoot))
    case node.kind
    of snNormal: source.stack.add current
    of snIdle: idle = true
    of snRoot: discard
    current = node.parent
  if idle:
    source.stack.setLen(0)
  var low = 0
  var high = source.stack.len - 1
  while low < high:
    swap(source.stack[low], source.stack[high])
    inc low
    dec high
  source.setSampleStack(profileIdx, tsUs, batch)

proc handleProfileEvent(source: ChromeTraceEventSource,
    batch: var PerfEventBatch) =
  ## Applies a `Profile` or `ProfileChunk` event: nodes extend the
  ## profile's call tree, samples become scopes on its sampled lane.
  template event: untyped = source.event
  let profileIdx = source.profileIndex()
  template profile: untyped = source.profiles[profileIdx]
  for index in 0 ..< event.nodes.len:
    var node = SampleNode(parent: event.nodes[index].parent, nameId: 0,
      kind: snNormal)
    template name: untyped = event.nodes[index].name
    if name == "(root)":
      node.kind = snRoot
    elif name == "(idle)":
      node.kind = snIdle
    elif name.len == 0:
      node.nameId = source.internName("(anonymous)", batch)
    else:
      node.nameId = source.internName(name, batch)
    profile.nodes[event.nodes[index].id] = node
  let count = min(event.samples.len, event.timeDeltas.len)
  for index in 0 ..< count:
    let previousUs = profile.clockUs
    profile.clockUs += event.timeDeltas[index]
    if event.timeDeltas[index] > sampleGapUs:
      # Long gaps end the sampled stack instead of bridging unrelated work.
      source.stack.setLen(0)
      source.setSampleStack(profileIdx, previousUs, batch)
    source.applySample(profileIdx, event.samples[index], profile.clockUs,
      batch)

proc handleParsedEvent(source: ChromeTraceEventSource,
    batch: var PerfEventBatch) =
  template event: untyped = source.event
  case event.phase
  of 'X':
    if not event.hasTs or event.name.len == 0:
      return
    let slot = source.threadSlot(event.pid, event.tid)
    let nameId = source.internName(event.name, batch)
    source.beginScope(slot, toNs(event.tsUs),
      toNs(event.tsUs + max(0.0, event.durUs)), true, nameId, batch)
  of 'B':
    if not event.hasTs or event.name.len == 0:
      return
    let slot = source.threadSlot(event.pid, event.tid)
    let nameId = source.internName(event.name, batch)
    source.beginScope(slot, toNs(event.tsUs), 0, false, nameId, batch)
  of 'E':
    if not event.hasTs:
      return
    source.endScope(source.threadSlot(event.pid, event.tid),
      toNs(event.tsUs), batch)
  of 'I', 'i', 'R':
    if not event.hasTs:
      return
    let ns = toNs(event.tsUs)
    if event.name == "DrawFrame":
      source.drawFrameNs.add ns
      source.maxNs = max(source.maxNs, ns)
    elif event.name == "BeginMainThreadFrame":
      source.mainFrameNs.add ns
    elif event.name == "BeginFrame":
      source.beginFrameNs.add ns
  of 'M':
    if event.name == "thread_name" and event.argName.len > 0:
      source.threadNames[threadKey(event.pid, event.tid)] = event.argName
    elif event.name == "process_name" and event.argName.len > 0:
      source.processNames[event.pid] = event.argName
  of 'P':
    if event.name == "Profile" or event.name == "ProfileChunk":
      source.handleProfileEvent(batch)
  else:
    discard

proc finalize(source: ChromeTraceEventSource, batch: var PerfEventBatch) =
  ## Emits everything that had to wait for the end of the event array.
  # Open sampled stacks close at their profile's last sample.
  for index in 0 ..< source.profiles.len:
    source.stack.setLen(0)
    source.setSampleStack(index, source.profiles[index].clockUs, batch)

  var endNs = source.maxNs
  for slot in 0 ..< source.threads.len:
    for index in 0 ..< source.threads[slot].open.len:
      let scope = source.threads[slot].open[index]
      if scope.hasEnd:
        endNs = max(endNs, scope.endNs)
  for slot in 0 ..< source.threads.len:
    template thread: untyped = source.threads[slot]
    while thread.open.len > 0:
      let top = thread.open.pop()
      source.emitEnd(slot, if top.hasEnd: top.endNs else: endNs, batch)

  template frameTimes: untyped =
    if source.drawFrameNs.len > 0: source.drawFrameNs
    elif source.mainFrameNs.len > 0: source.mainFrameNs
    else: source.beginFrameNs
  for index in 0 ..< frameTimes.len:
    let ns = frameTimes[index]
    batch.events.add PerfEvent(kind: pfkFrame, timestampNs: ns)
    source.maxNs = max(source.maxNs, ns)

  for slot in 0 ..< source.threads.len:
    let thread = source.threads[slot].addr
    if thread.sampled:
      batch.events.add PerfEvent(kind: pfkDefineThreadName,
        threadId: thread.emittedId,
        text: source.sampledLaneLabel(thread.sourceKey))
      continue
    var label = source.threadNames.getOrDefault(thread.key, "")
    let process = source.processNames.getOrDefault(thread.key shr 32, "")
    if label.len == 0 and process.len == 0:
      continue
    if label.len == 0:
      label = "Thread " & $(thread.key and 0xFFFF_FFFF'u64)
    if process.len > 0:
      label.add " (" & process & ")"
    batch.events.add PerfEvent(kind: pfkDefineThreadName,
      threadId: thread.emittedId, text: label)
  source.finished = true

# --- incremental file scanning ------------------------------------------------

proc consume(source: ChromeTraceEventSource, batch: var PerfEventBatch) =
  ## Processes `source.pending`, keeping an incomplete trailing token for
  ## the next poll so every scan starts at a token boundary.
  prof("ChromeTraceEventSource.parse")
  template data: untyped = source.pending
  var pos = 0
  var keep = -1
  while pos < data.len and not source.failed and keep < 0:
    case source.stage
    of ctsPrelude:
      case data[pos]
      of ' ', '\t', '\n', '\r', ',', ':':
        inc pos
      of '{':
        inc source.depth
        inc pos
      of '[':
        if source.depth == 0 or
            (source.depth == 1 and source.lastKey == "traceEvents"):
          source.stage = ctsEvents
        else:
          inc source.depth
        inc pos
      of '}', ']':
        dec source.depth
        inc pos
        if source.depth <= 0:
          source.fail("No traceEvents array found")
      of '"':
        var stringEnd = pos
        if not scanJsonString(data, stringEnd, data.len):
          keep = pos
          break
        if source.depth == 1:
          # A string directly followed by `:` is a top-level object key.
          var lookahead = stringEnd
          skipJsonWs(data, lookahead, data.len)
          if lookahead >= data.len:
            keep = pos
            break
          if data[lookahead] == ':':
            var decodePos = pos
            discard decodeJsonString(data, decodePos, data.len,
              source.lastKey)
        pos = stringEnd
      else:
        inc pos  # Numbers and literals carry no structure.
    of ctsEvents:
      case data[pos]
      of ' ', '\t', '\n', '\r', ',':
        inc pos
      of ']':
        inc pos
        source.stage = ctsDone
        source.finalize(batch)
      of '{':
        var objectEnd = pos
        if not scanBalancedObject(data, objectEnd, data.len):
          keep = pos
          break
        if parseTraceEvent(data, pos, objectEnd, source.event, source.key):
          source.handleParsedEvent(batch)
        else:
          source.fail("Malformed trace event object")
        pos = objectEnd
      else:
        source.fail("Unexpected character in traceEvents array")
    of ctsDone:
      pos = data.len  # Anything after the event array is irrelevant.
  if keep < 0:
    keep = pos
  if source.failed or keep >= data.len:
    source.pending.setLen(0)
  elif keep > 0:
    source.pending = source.pending[keep .. ^1]

proc openedFileSize(file: File): int64 {.canRaise.} =
  file.setFilePos(0, fspEnd)
  file.getFilePos()

proc readAt(file: File, offset: int64, buffer: pointer,
    size: int): int {.canRaise.} =
  file.setFilePos(offset)
  file.readBuffer(buffer, size)

method poll*(source: ChromeTraceEventSource): PerfEventBatch =
  prof("ChromeTraceEventSource.poll")
  result = PerfEventBatch(state: pssLoading)
  if source.failed:
    return PerfEventBatch(state: pssError, detail: source.failure)
  if source.finished:
    return PerfEventBatch(state: pssComplete, detail: "Trace loaded",
      endTimestampNs: source.maxNs)

  if not source.isOpen:
    try:
      source.file = open(source.path, fmRead)
      source.isOpen = true
    except:
      source.fail("Cannot open " & source.path)
      return PerfEventBatch(state: pssError, detail: source.failure)

  var fileSize: int64
  try:
    when defined(nimony):
      fileSize = openedFileSize(source.file)
    else:
      fileSize = getFileSize(source.file)
  except:
    source.fail("Cannot read size of " & source.path)
    return PerfEventBatch(state: pssError, detail: source.failure)
  if fileSize < source.offset:
    source.fail("File was truncated or replaced while reading")
    return PerfEventBatch(state: pssError, detail: source.failure)

  let available = fileSize - source.offset
  let toRead = int(min(available, source.maxBytesPerPoll.int64))
  if toRead > 0:
    block:
      prof("ChromeTraceEventSource.read")
      let previousLen = source.pending.len
      source.pending.setLen(previousLen + toRead)
      var bytesRead = 0
      try:
        bytesRead = source.file.readAt(source.offset,
          source.pending.readRawData(previousLen), toRead)
      except:
        source.fail("Cannot read " & source.path)
        return PerfEventBatch(state: pssError, detail: source.failure)
      source.pending.setLen(previousLen + bytesRead)
      source.offset += bytesRead
    source.consume(result)

  if source.failed:
    result.state = pssError
    result.detail = source.failure
  elif source.finished:
    result.state = pssComplete
    result.detail = "Trace loaded"
    result.endTimestampNs = source.maxNs
    source.file.close()
    source.isOpen = false
  elif source.offset < fileSize:
    result.state = pssLoading
    result.detail = "Loaded " & $(source.offset * 100 div max(1, fileSize)) &
      "%"
  else:
    result.state = pssRecording
    result.detail = "Waiting for more trace data"

method sourceTypeName*(source: ChromeTraceEventSource): string =
  "Chrome trace: " & source.path.extractFilename

method close*(source: ChromeTraceEventSource) =
  if source.isOpen:
    source.file.close()
    source.isOpen = false

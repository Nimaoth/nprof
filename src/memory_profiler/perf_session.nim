## Performance-profile session: turns scope begin/end events into closed
## zones per thread and nesting depth, and keeps per-frame scope totals for
## the frame-time plots.

import std/[algorithm, strutils, tables]
import memory_profiler/[perf_event_source, profiling]

include nuigi/util/compat2

type
  PerfZone* = object
    startNs*: uint64
    endNs*: uint64
    nameId*: uint64
    nestedSameName: bool

  OpenScope = object
    nameId: uint64
    startNs: uint64

  PerfThread* = object
    id*: uint64
    depths*: seq[seq[PerfZone]]
      ## Closed zones per nesting depth (0 is outermost). Zones at the same
      ## depth of one thread never overlap, so each list is ordered by both
      ## start and end time.
    open: seq[OpenScope]

  PerfFrame* = object
    startNs*: uint64
    scopeTotalsNs*: Table[uint64, uint64]
      ## Time per scope name ID for zones that started in this frame. Zones
      ## nested inside a zone with the same name are not counted again.

  PerfSession* = ref object
    name*: string
    source*: PerfEventSource
    sourceState*: ProfileSourceState
    sourceDetail*: string
    names*: Table[uint64, string]
    threadNames*: Table[uint64, string]
    threads*: seq[PerfThread]
    threadSlots: Table[uint64, int]
    frames*: seq[PerfFrame]
    firstTimeNs*: uint64
    currentTimeNs*: uint64
    endTimestampNs*: uint64
    zoneCount*: int
    unmatchedEnds*: int
      ## End records without an open scope on their thread; ignored.
    version*: int
      ## Changes whenever names, zones, or frames change.
    hasTime: bool

proc newPerfSession*(name: string,
    source: PerfEventSource = newUnconfiguredPerfEventSource()):
    PerfSession =
  PerfSession(name: name, source: source, sourceState: pssUnconfigured)

proc isComplete*(session: PerfSession): bool =
  session.sourceState == pssComplete

proc scopeName*(session: PerfSession, nameId: uint64): string =
  session.names.getOrDefault(nameId, "Scope " & $nameId)

proc threadName*(session: PerfSession, threadId: uint64): string =
  session.threadNames.getOrDefault(threadId, "Thread " & $threadId)

proc lowerBoundFrame(frames: openArray[PerfFrame], timestampNs: uint64): int =
  var low = 0
  var high = frames.len
  while low < high:
    let middle = low + (high - low) div 2
    if frames[middle].startNs < timestampNs:
      low = middle + 1
    else:
      high = middle
  low

proc upperBoundFrame(frames: openArray[PerfFrame], timestampNs: uint64): int =
  var low = 0
  var high = frames.len
  while low < high:
    let middle = low + (high - low) div 2
    if frames[middle].startNs <= timestampNs:
      low = middle + 1
    else:
      high = middle
  low

proc lowerBoundZoneStart(zones: openArray[PerfZone],
    timestampNs: uint64): int =
  var low = 0
  var high = zones.len
  while low < high:
    let middle = low + (high - low) div 2
    if zones[middle].startNs < timestampNs:
      low = middle + 1
    else:
      high = middle
  low

proc lowerBoundZoneEnd(zones: openArray[PerfZone],
    timestampNs: uint64): int =
  var low = 0
  var high = zones.len
  while low < high:
    let middle = low + (high - low) div 2
    if zones[middle].endNs < timestampNs:
      low = middle + 1
    else:
      high = middle
  low

proc threadSlot(session: PerfSession, threadId: uint64): int =
  result = session.threadSlots.getOrDefault(threadId, -1)
  if result < 0:
    result = session.threads.len
    session.threadSlots[threadId] = result
    session.threads.add PerfThread(id: threadId)

proc frameIndexAt*(session: PerfSession, timestampNs: uint64): int =
  ## Index of the frame containing `timestampNs`, or -1 before the first
  ## frame.
  upperBoundFrame(session.frames, timestampNs) - 1

proc completedFrameCount*(session: PerfSession): int =
  ## The last frame is still running until the next frame starts or the
  ## recording ends.
  if session.isComplete: session.frames.len
  else: max(0, session.frames.len - 1)

proc frameEndNs*(session: PerfSession, index: int): uint64 =
  if index + 1 < session.frames.len:
    session.frames[index + 1].startNs
  elif session.isComplete:
    max(session.frames[index].startNs, session.endTimestampNs)
  else:
    max(session.frames[index].startNs, session.currentTimeNs)

proc frameDurationNs*(session: PerfSession, index: int): uint64 =
  session.frameEndNs(index) - session.frames[index].startNs

proc noteTime(session: PerfSession, timestampNs: uint64) =
  if not session.hasTime:
    session.firstTimeNs = timestampNs
    session.hasTime = true
  session.firstTimeNs = min(session.firstTimeNs, timestampNs)
  session.currentTimeNs = max(session.currentTimeNs, timestampNs)

proc addFrame(session: PerfSession, timestampNs: uint64) =
  let index = lowerBoundFrame(session.frames, timestampNs)
  if index < session.frames.len and
      session.frames[index].startNs == timestampNs:
    return
  session.frames.insert(PerfFrame(startNs: timestampNs), index)

  # Other threads may have published closed zones before this boundary.
  # Only zones starting in the newly introduced frame need reassignment.
  for threadIndex in 0 ..< session.threads.len:
    let depthCount = session.threads[threadIndex].depths.len
    for depthIndex in 0 ..< depthCount:
      var zoneIndex = lowerBoundZoneStart(
        session.threads[threadIndex].depths[depthIndex], timestampNs)
      let zoneCount = session.threads[threadIndex].depths[depthIndex].len
      while zoneIndex < zoneCount:
        let zone {.cursor.} =
          session.threads[threadIndex].depths[depthIndex][zoneIndex]
        if index + 1 < session.frames.len and
            zone.startNs >= session.frames[index + 1].startNs:
          break
        if not zone.nestedSameName:
          let duration = zone.endNs - zone.startNs
          if index > 0:
            session.frames[index - 1].scopeTotalsNs.mgetOrPut(zone.nameId, 0) -=
              duration
          session.frames[index].scopeTotalsNs.mgetOrPut(zone.nameId, 0) +=
            duration
        inc zoneIndex

proc closeScope(session: PerfSession, slot: int, timestampNs: uint64) =
  let thread = session.threads[slot].addr
  if thread.open.len == 0:
    inc session.unmatchedEnds
    return
  let scope = thread.open.pop()
  let depth = thread.open.len
  if thread.depths.len <= depth:
    thread.depths.setLen(depth + 1)
  var zone = PerfZone(startNs: scope.startNs,
    endNs: max(scope.startNs, timestampNs), nameId: scope.nameId)
  for ancestor in thread.open:
    if ancestor.nameId == zone.nameId:
      zone.nestedSameName = true
      break
  thread.depths[depth].add zone
  inc session.zoneCount

  if zone.nestedSameName:
    return
  let frame = session.frameIndexAt(zone.startNs)
  if frame >= 0:
    session.frames[frame].scopeTotalsNs.mgetOrPut(zone.nameId, 0) +=
      zone.endNs - zone.startNs

proc processEvent(session: PerfSession, event: PerfEvent) =
  case event.kind
  of pfkDefineName:
    session.names[event.nameId] = event.text
  of pfkDefineThreadName:
    session.threadNames[event.threadId] = event.text
  of pfkBegin:
    session.noteTime(event.timestampNs)
    let slot = session.threadSlot(event.threadId)
    session.threads[slot].open.add OpenScope(nameId: event.nameId,
      startNs: event.timestampNs)
  of pfkEnd:
    session.noteTime(event.timestampNs)
    session.closeScope(session.threadSlot(event.threadId), event.timestampNs)
  of pfkFrame:
    session.noteTime(event.timestampNs)
    session.addFrame(event.timestampNs)

proc ingest*(session: PerfSession, batch: PerfEventBatch): bool =
  ## Applies a polled batch. Returns true when anything visible changed.
  prof("PerfSession.ingest")
  result = batch.events.len > 0 or batch.state != session.sourceState or
    batch.detail != session.sourceDetail
  session.sourceState = batch.state
  session.sourceDetail = batch.detail
  for event in batch.events:
    session.processEvent(event)
  if batch.state == pssComplete:
    session.noteTime(batch.endTimestampNs)
    session.endTimestampNs = max(batch.endTimestampNs, session.currentTimeNs)
  if result:
    inc session.version

proc firstZoneEndingAfter*(zones: openArray[PerfZone],
    timestampNs: uint64): int =
  ## Index of the first zone that ends at or after `timestampNs`.
  lowerBoundZoneEnd(zones, timestampNs)

proc maxDepth*(thread: PerfThread): int =
  ## Number of depth rows that contain closed zones.
  thread.depths.len

proc matchingNameIds*(session: PerfSession, prefix: string): seq[uint64] =
  ## IDs of all scope names starting with `prefix`.
  result = @[]
  for nameId, name in uncheckedBorrow(session.names):
    if name.startsWith(prefix):
      result.add nameId
  result.sort()

proc scopeTimeNs*(session: PerfSession, frame: int,
    nameIds: openArray[uint64]): uint64 =
  ## Time spent in the given scopes during `frame`.
  result = 0'u64
  let totals = session.frames[frame].scopeTotalsNs.addr
  for nameId in nameIds:
    result += totals[].getOrDefault(nameId)

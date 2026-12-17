import std/[algorithm, strutils, tables]
import memory_profiler/[event_source, profiling]

include nuigi/util/compat2

const
  maxSamples* = 2048
  initialSampleIntervalUs* = 100_000'u64
  stackRateIntervalUs* = 100_000'u64
    ## Allocation rates are measured over `stackRateWindow` samples taken at
    ## this event-time interval (5 seconds in total).
  stackRateWindow* = 50
  stackHistoryLength* = 121
    ## Per-stack live-byte history: 2 minutes at 1 second resolution and
    ## 10 minutes at 5 second resolution.
  fineStackHistoryIntervalUs* = 1_000_000'u64
  coarseStackHistoryIntervalUs* = 5_000_000'u64
  untaggedSlot* = 0

type
  TrackedAllocation* = object
    size*: int
    tagSet*: int
      ## Index into `ProfileSession.tagSets`.
    stackId*: uint64
    timestampUs*: uint64

  StackUsage* = object
    liveBytes*: int
    liveAllocations*: int
    totalAllocations*: int
    allocationsPerSecond*: float64
    baselineBytes*: int
    baselineAllocations*: int
    baselineTotalAllocations*: int
    baselineAllocationsPerSecond*: float64
    historySlot: int

  MemorySample* = object
    timestampUs*: uint64
    totalBytes*: int
    totalEvents*: int
    tagBytes*: seq[int]
      ## Indexed by tag slot. Samples taken before a tag was first seen are
      ## shorter; missing entries are zero.

  SeriesKind* = enum
    skEventRate
    skTotal
    skUntagged
    skTag

  Series* = object
    kind*: SeriesKind
    tagSlot*: int

  TagSortKey = tuple[name: string, slot: int]

  StackMetric = enum
    smTotalAllocations
    smLiveBytes

  StackSampler = object
    ## One value per stack recorded on a fixed event-time grid, kept in a
    ## ring buffer of `length` samples.
    metric: StackMetric
    intervalUs: uint64
    length: int
    times: seq[uint64]
    values: seq[int]
      ## `historySlot * length + ring index`.
    cursor: int
    count: int
    nextUs: uint64
    version: int

  ProfileSession* = ref object
    id*: int
    name*: string
    source*: ProfileEventSource
    sourceState*: ProfileSourceState
    sourceDetail*: string
    currentTimeUs*: uint64
    totalBytes*: int
    totalEvents*: int
    allocations*: Table[uint64, TrackedAllocation]
    tagIds*: seq[uint64]
      ## Tag ID for each tag slot. Slot 0 is reserved for untagged (ID 0).
    tagSlots*: Table[uint64, int]
    tagNames*: Table[uint64, string]
    tagBytes*: seq[int]
      ## Live bytes per tag slot. An allocation with several tags counts
      ## toward each of them.
    tagSets*: seq[seq[int]]
      ## Distinct combinations of tag slots, sorted. Set 0 is untagged.
    tagSetIndex: Table[seq[int], int]
    tagSetScratch: seq[int]
    stackTexts*: Table[uint64, string]
    stackUsage*: Table[uint64, StackUsage]
    samples*: seq[MemorySample]
    sampleIntervalUs*: uint64
    nextSampleUs: uint64
    baselineCaptured*: bool
    baselineTotalBytes*: int
    baselineTagBytes*: seq[int]
    baselineEventRate*: float64
    stackCount: int
    rateSampler: StackSampler
    fineSampler: StackSampler
    coarseSampler: StackSampler

var nextSessionId = 1

proc initStackSampler(metric: StackMetric, intervalUs: uint64,
    length: int): StackSampler =
  StackSampler(metric: metric, intervalUs: intervalUs, length: length,
    times: newSeq[uint64](length))

proc addStack(sampler: var StackSampler) =
  sampler.values.setLen(sampler.values.len + sampler.length)

proc oldestIndex(sampler: StackSampler): int =
  if sampler.count < sampler.length: 0 else: sampler.cursor

proc newestIndex(sampler: StackSampler): int =
  (sampler.cursor - 1 + sampler.length) mod sampler.length

proc sample(sampler: var StackSampler, stacks: Table[uint64, StackUsage],
    timestampUs: uint64): bool =
  ## Records every grid point up to `timestampUs`. Called before an event is
  ## applied, so the current state is the state at each of those points.
  ## Returns true when at least one sample was recorded.
  if timestampUs < sampler.nextUs:
    return false
  prof("StackSampler.sample")
  var iterations = 0
  while sampler.nextUs <= timestampUs:
    let cursor = sampler.cursor
    sampler.times[cursor] = sampler.nextUs
    for usage in stacks.values:
      sampler.values[usage.historySlot * sampler.length + cursor] =
        case sampler.metric
        of smTotalAllocations: usage.totalAllocations
        of smLiveBytes: usage.liveBytes
    sampler.cursor = (cursor + 1) mod sampler.length
    sampler.count = min(sampler.length, sampler.count + 1)
    sampler.nextUs += sampler.intervalUs
    inc iterations
    if iterations >= sampler.length and sampler.nextUs <= timestampUs:
      # The whole ring now holds identical values, and so would every
      # further grid point, so jump to the end of the gap.
      let skipped = (timestampUs - sampler.nextUs) div sampler.intervalUs
      sampler.nextUs += skipped * sampler.intervalUs
      for index in 0 ..< sampler.length:
        sampler.times[index] += skipped * sampler.intervalUs
      iterations = 0
  inc sampler.version
  true

proc newProfileSession*(name: string,
    source: ProfileEventSource = newUnconfiguredEventSource()):
    ProfileSession =
  result = ProfileSession(id: nextSessionId, name: name, source: source,
    sourceState: pssUnconfigured, sampleIntervalUs: initialSampleIntervalUs,
    tagIds: @[0'u64], tagBytes: @[0], baselineTagBytes: @[0],
    tagSets: @[@[untaggedSlot]],
    rateSampler: initStackSampler(smTotalAllocations, stackRateIntervalUs,
      stackRateWindow),
    fineSampler: initStackSampler(smLiveBytes, fineStackHistoryIntervalUs,
      stackHistoryLength),
    coarseSampler: initStackSampler(smLiveBytes,
      coarseStackHistoryIntervalUs, stackHistoryLength))
  result.tagSlots[0] = untaggedSlot
  result.tagSetIndex[@[untaggedSlot]] = 0
  assumeSyncBlock:
    inc nextSessionId

proc tagSlot*(session: ProfileSession, tagId: uint64): int =
  ## Returns the slot for `tagId`, allocating one the first time it is seen.
  result = session.tagSlots.getOrDefault(tagId, -1)
  if result < 0:
    result = session.tagIds.len
    session.tagSlots[tagId] = result
    session.tagIds.add tagId
    session.tagBytes.add 0
    session.baselineTagBytes.add 0

proc tagName*(session: ProfileSession, tagId: uint64): string =
  if tagId == 0:
    return "Untagged"
  session.tagNames.getOrDefault(tagId, "Tag " & $tagId)

proc tagSetFor*(session: ProfileSession, tagIds: openArray[uint64]): int =
  ## Returns the index of the tag set for `tagIds`, ignoring order,
  ## duplicates, and the untagged ID 0.
  result = 0
  session.tagSetScratch.setLen(0)
  for tagId in tagIds:
    let slot = session.tagSlot(tagId)
    if slot != untaggedSlot and slot notin session.tagSetScratch:
      session.tagSetScratch.add slot
  if session.tagSetScratch.len == 0:
    return 0
  session.tagSetScratch.sort()
  result = session.tagSetIndex.getOrDefault(session.tagSetScratch, -1)
  if result < 0:
    result = session.tagSets.len
    session.tagSets.add session.tagSetScratch
    session.tagSetIndex[session.tagSetScratch] = result

proc tagSetLabel*(session: ProfileSession, tagSet: int): string =
  ## Comma-separated tag names of a tag set.
  result = ""
  for index in 0 ..< session.tagSets[tagSet].len:
    if index > 0:
      result.add ", "
    let slot = session.tagSets[tagSet][index]
    result.add session.tagName(session.tagIds[slot])

proc stackText*(session: ProfileSession, stackId: uint64): string =
  if stackId == 0:
    return ""
  session.stackTexts.getOrDefault(stackId, "Stack " & $stackId)

proc eventRateAt*(session: ProfileSession, index: int): float64 =
  ## Events per second between sample `index - 1` and sample `index`. The
  ## first sample has no predecessor and reuses the rate of the second.
  if index == 0 and session.samples.len > 1:
    return session.eventRateAt(1)
  if index <= 0 or index >= session.samples.len:
    return 0
  let previous = session.samples[index - 1]
  let current = session.samples[index]
  if current.timestampUs <= previous.timestampUs:
    return 0
  float64(current.totalEvents - previous.totalEvents) * 1_000_000.0 /
    float64(current.timestampUs - previous.timestampUs)

proc latestEventRate*(session: ProfileSession): float64 =
  session.eventRateAt(session.samples.len - 1)

proc setBaseline*(session: ProfileSession) =
  prof("ProfileSession.setBaseline")
  session.baselineTotalBytes = session.totalBytes
  session.baselineTagBytes = session.tagBytes
  session.baselineEventRate = session.latestEventRate()
  for usage in uncheckedBorrow(session.stackUsage).mvalues:
    usage.baselineBytes = usage.liveBytes
    usage.baselineAllocations = usage.liveAllocations
    usage.baselineTotalAllocations = usage.totalAllocations
    usage.baselineAllocationsPerSecond = usage.allocationsPerSecond
  session.baselineCaptured = true

proc recordSample(session: ProfileSession, timestampUs: uint64) =
  prof("ProfileSession.recordSample")
  session.samples.add MemorySample(timestampUs: timestampUs,
    totalBytes: session.totalBytes, totalEvents: session.totalEvents,
    tagBytes: session.tagBytes)
  if not session.baselineCaptured:
    session.setBaseline()
  if session.samples.len >= maxSamples:
    # Halve the resolution so the history always covers the whole recording.
    var write = 0
    for read in countup(0, session.samples.len - 1, 2):
      session.samples[write] = move session.samples[read]
      inc write
    session.samples.setLen(write)
    session.sampleIntervalUs *= 2

proc updateStackRates(session: ProfileSession) =
  prof("ProfileSession.updateStackRates")
  let sampler = session.rateSampler.addr
  if sampler.count < 2:
    return
  let oldest = sampler[].oldestIndex()
  let newest = sampler[].newestIndex()
  let elapsedUs = sampler.times[newest] - sampler.times[oldest]
  for usage in uncheckedBorrow(session.stackUsage).mvalues:
    let base = usage.historySlot * sampler.length
    usage.allocationsPerSecond =
      if elapsedUs == 0: 0.0
      else: float64(max(0, sampler.values[base + newest] -
        sampler.values[base + oldest])) * 1_000_000.0 / float64(elapsedUs)

proc sampleStacks(session: ProfileSession, timestampUs: uint64) =
  if session.rateSampler.sample(session.stackUsage, timestampUs):
    session.updateStackRates()
  discard session.fineSampler.sample(session.stackUsage, timestampUs)
  discard session.coarseSampler.sample(session.stackUsage, timestampUs)

proc advanceTo(session: ProfileSession, timestampUs: uint64) =
  if timestampUs < session.currentTimeUs:
    return
  session.sampleStacks(timestampUs)
  session.currentTimeUs = timestampUs
  if timestampUs >= session.nextSampleUs:
    session.recordSample(timestampUs)
    let interval = session.sampleIntervalUs
    session.nextSampleUs = (timestampUs div interval + 1) * interval

proc removeAllocation(session: ProfileSession, pointer: uint64) =
  if not session.allocations.hasKey(pointer):
    return
  let allocation = session.allocations.getOrDefault(pointer)
  session.allocations.del(pointer)
  session.totalBytes -= allocation.size
  for index in 0 ..< session.tagSets[allocation.tagSet].len:
    let slot = session.tagSets[allocation.tagSet][index]
    session.tagBytes[slot] -= allocation.size
  if session.stackUsage.hasKey(allocation.stackId):
    var usage = session.stackUsage.getOrDefault(allocation.stackId)
    usage.liveBytes -= allocation.size
    dec usage.liveAllocations
    session.stackUsage[allocation.stackId] = usage

proc addAllocation(session: ProfileSession, pointer: uint64, size: int,
    tagIds: openArray[uint64], stackId, timestampUs: uint64) =
  session.removeAllocation(pointer)
  let tagSet = session.tagSetFor(tagIds)
  session.allocations[pointer] = TrackedAllocation(size: size,
    tagSet: tagSet, stackId: stackId, timestampUs: timestampUs)
  session.totalBytes += size
  for index in 0 ..< session.tagSets[tagSet].len:
    let slot = session.tagSets[tagSet][index]
    session.tagBytes[slot] += size
  if session.stackUsage.hasKey(stackId):
    var usage = session.stackUsage.getOrDefault(stackId)
    usage.liveBytes += size
    inc usage.liveAllocations
    inc usage.totalAllocations
    session.stackUsage[stackId] = usage
  else:
    session.stackUsage[stackId] = StackUsage(liveBytes: size,
      liveAllocations: 1, totalAllocations: 1,
      historySlot: session.stackCount)
    inc session.stackCount
    session.rateSampler.addStack()
    session.fineSampler.addStack()
    session.coarseSampler.addStack()

proc processEvent(session: ProfileSession, event: ProfileEvent,
    tagIds: openArray[uint64]) =
  case event.kind
  of pekDefineTag:
    session.tagNames[event.tagId] = event.text
    discard session.tagSlot(event.tagId)
    return
  of pekDefineStack:
    session.stackTexts[event.stackId] = event.text
    return
  of pekAllocate:
    session.advanceTo(event.timestampUs)
    session.addAllocation(event.pointer, event.size, tagIds,
      event.stackId, event.timestampUs)
  of pekReallocate:
    session.advanceTo(event.timestampUs)
    session.removeAllocation(event.pointer)
    session.addAllocation(event.newPointer, event.size, tagIds,
      event.stackId, event.timestampUs)
  of pekFree:
    session.advanceTo(event.timestampUs)
    session.removeAllocation(event.pointer)
  inc session.totalEvents

proc finishSampling*(session: ProfileSession) =
  ## Records the latest state so the history ends at the most recent event.
  if session.samples.len == 0 or
      session.samples[^1].timestampUs != session.currentTimeUs or
      session.samples[^1].totalEvents != session.totalEvents:
    session.recordSample(session.currentTimeUs)

proc ingest*(session: ProfileSession, batch: ProfileEventBatch): bool =
  prof("ProfileSession.ingest")
  ## Applies a polled batch. Returns true when anything visible changed.
  result = batch.events.len > 0 or batch.state != session.sourceState or
    batch.detail != session.sourceDetail
  session.sourceState = batch.state
  session.sourceDetail = batch.detail
  for event in batch.events:
    session.processEvent(event, batch.eventTags(event))
  if result and batch.state == pssComplete:
    session.finishSampling()

proc tagSeries*(session: ProfileSession): seq[Series] =
  prof("ProfileSession.tagSeries")
  ## One series per tag (excluding untagged), sorted alphabetically by name.
  var sortedTags: seq[TagSortKey] = @[]
  for slot in 1 ..< session.tagIds.len:
    let name = session.tagName(session.tagIds[slot]).toLowerAscii()
    sortedTags.add (name, slot)
  sortedTags.sort(proc(a, b: TagSortKey): int =
    result = cmp(a.name, b.name)
    if result == 0:
      result = cmp(a.slot, b.slot))
  result = newSeqOfCap[Series](sortedTags.len)
  for index in 0 ..< sortedTags.len:
    let tag {.cursor.} = sortedTags[index]
    result.add Series(kind: skTag, tagSlot: tag[1])

proc seriesLabel*(session: ProfileSession, series: Series): string =
  case series.kind
  of skEventRate: "Allocator events/s"
  of skTotal: "Total"
  of skUntagged: "Untagged"
  of skTag: session.tagName(session.tagIds[series.tagSlot])

proc sampleValue*(session: ProfileSession, series: Series,
    index: int): float64 =
  let sample = session.samples[index].addr
  case series.kind
  of skEventRate: session.eventRateAt(index)
  of skTotal: sample.totalBytes.float64
  of skUntagged, skTag:
    let slot = if series.kind == skUntagged: untaggedSlot
      else: series.tagSlot
    if slot < sample.tagBytes.len: sample.tagBytes[slot].float64 else: 0.0

proc currentValue*(session: ProfileSession, series: Series): float64 =
  case series.kind
  of skEventRate: session.latestEventRate()
  of skTotal: session.totalBytes.float64
  of skUntagged: session.tagBytes[untaggedSlot].float64
  of skTag: session.tagBytes[series.tagSlot].float64

proc baselineValue*(session: ProfileSession, series: Series): float64 =
  case series.kind
  of skEventRate: session.baselineEventRate
  of skTotal: session.baselineTotalBytes.float64
  of skUntagged: session.baselineTagBytes[untaggedSlot].float64
  of skTag: session.baselineTagBytes[series.tagSlot].float64

proc stackHistoryVersion*(session: ProfileSession): int =
  ## Changes whenever new per-stack live-byte history has been recorded.
  session.fineSampler.version + session.coarseSampler.version

proc maxStackHistoryUs*(): uint64 =
  coarseStackHistoryIntervalUs * uint64(stackHistoryLength - 1)

proc stackHistory*(session: ProfileSession, usage: StackUsage,
    windowUs: uint64, values: var seq[int]): uint64 =
  ## Fills `values` with the stack's live bytes over the last `windowUs` of
  ## recorded history, oldest first, at the finest resolution that covers
  ## the window. Samples are evenly spaced. Returns the covered duration.
  result = 0'u64
  values.setLen(0)
  let sampler =
    if windowUs <= fineStackHistoryIntervalUs *
        uint64(stackHistoryLength - 1):
      session.fineSampler.addr
    else:
      session.coarseSampler.addr
  if sampler.count == 0:
    return 0
  let newest = sampler[].newestIndex()
  let newestUs = sampler.times[newest]
  let base = usage.historySlot * sampler.length
  var index = newest
  for _ in 0 ..< sampler.count:
    let ageUs = newestUs - sampler.times[index]
    if ageUs > windowUs:
      break
    values.add sampler.values[base + index]
    result = ageUs
    index = (index - 1 + sampler.length) mod sampler.length
  var low = 0
  var high = values.high
  while low < high:
    let value = values[low]
    values[low] = values[high]
    values[high] = value
    inc low
    dec high

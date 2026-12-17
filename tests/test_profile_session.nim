import std/[sequtils, tables, unittest]
import memory_profiler/[event_source, leak_detection, profile_session,
  stack_metrics]

type
  TestEventSource = ref object of ProfileEventSource
    batch: ProfileEventBatch

method poll(source: TestEventSource): ProfileEventBatch =
  result = source.batch
  source.batch.events.setLen(0)

method sourceTypeName(source: TestEventSource): string =
  "Test source"

type
  TestEvent = object
    event: ProfileEvent
    tags: seq[uint64]

converter toTestEvent(event: ProfileEvent): TestEvent =
  TestEvent(event: event)

proc allocTags(pointer: uint64, size: int, tags: seq[uint64],
    stackId = 0'u64, timestampUs = 0'u64): TestEvent =
  TestEvent(event: ProfileEvent(kind: pekAllocate, pointer: pointer,
    size: size, stackId: stackId, timestampUs: timestampUs), tags: tags)

proc alloc(pointer: uint64, size: int, tagId = 0'u64, stackId = 0'u64,
    timestampUs = 0'u64): TestEvent =
  allocTags(pointer, size, if tagId == 0: @[] else: @[tagId], stackId,
    timestampUs)

proc realloc(pointer, newPointer: uint64, size: int, tags: seq[uint64],
    stackId = 0'u64): TestEvent =
  TestEvent(event: ProfileEvent(kind: pekReallocate, pointer: pointer,
    newPointer: newPointer, size: size, stackId: stackId), tags: tags)

proc free(pointer: uint64, timestampUs = 0'u64): TestEvent =
  ProfileEvent(kind: pekFree, pointer: pointer, timestampUs: timestampUs)

proc defineTag(tagId: uint64, name: string): TestEvent =
  ProfileEvent(kind: pekDefineTag, tagId: tagId, text: name)

proc toBatch(events: openArray[TestEvent],
    state = pssRecording): ProfileEventBatch =
  result.state = state
  for entry in events:
    result.addEvent(entry.event, entry.tags)

proc feed(session: ProfileSession, events: varargs[TestEvent]) =
  discard session.ingest(toBatch(events))

suite "profile sessions":
  test "allocate, reallocate, and free update independent aggregates":
    let session = newProfileSession("test")
    session.feed(
      defineTag(1, "UI"),
      ProfileEvent(kind: pekDefineStack, stackId: 5, text: "panel"),
      alloc(1, 128, 1, 5),
      alloc(2, 64, 2, 6))
    check session.totalBytes == 192
    check session.allocations.len == 2
    check session.tagBytes[session.tagSlot(1)] == 128
    check session.tagName(1) == "UI"
    check session.stackText(5) == "panel"
    check session.stackUsage[5].liveAllocations == 1
    check session.totalEvents == 2

    session.feed(realloc(1, 3, 256, @[1'u64], stackId = 5))
    check session.totalBytes == 320
    check not session.allocations.hasKey(1)
    check session.allocations[3].size == 256
    check session.stackUsage[5].totalAllocations == 2
    check session.stackUsage[5].liveAllocations == 1

    session.feed(free(3))
    check session.totalBytes == 64
    check session.allocations.len == 1
    check session.tagBytes[session.tagSlot(1)] == 0
    check session.totalEvents == 4

  test "allocating an already tracked pointer replaces the old allocation":
    let session = newProfileSession("reuse")
    session.feed(alloc(1, 100, 1, 1), alloc(1, 40, 2, 2))
    check session.totalBytes == 40
    check session.tagBytes[session.tagSlot(1)] == 0
    check session.stackUsage[1].liveAllocations == 0

  test "source implementations are polled through the shared interface":
    let source = TestEventSource(batch: toBatch([alloc(7, 42)]))
    let session = newProfileSession("remote", source)
    check session.source.sourceTypeName() == "Test source"
    check session.ingest(session.source.poll())
    check session.totalBytes == 42
    check session.source.poll().events.len == 0

  test "separate profile sessions do not share allocation state":
    let first = newProfileSession("first")
    let second = newProfileSession("second")
    first.feed(alloc(1, 99))
    check first.totalBytes == 99
    check second.totalBytes == 0
    check second.allocations.len == 0

  test "memory baseline is captured with the first sample and can be reset":
    let session = newProfileSession("baseline")
    session.feed(alloc(1, 64, 1, 1))
    check session.baselineCaptured
    check session.baselineTotalBytes == 0
    session.feed(alloc(2, 32, 1, 1))
    session.setBaseline()
    check session.baselineTotalBytes == 96
    check session.baselineTagBytes[session.tagSlot(1)] == 96
    check session.stackUsage[1].baselineBytes == 96
    check session.stackUsage[1].baselineAllocations == 2

  test "samples follow event timestamps":
    let session = newProfileSession("timeline")
    for index in 0 ..< 10:
      session.feed alloc(uint64(index + 1), 10,
        timestampUs = uint64(index) * 250_000)
    check session.currentTimeUs == 2_250_000
    check session.samples.len == 10
    check session.allocations[4].timestampUs == 750_000

  test "sample history is downsampled to cover long recordings":
    let session = newProfileSession("long")
    var events: seq[TestEvent]
    for index in 0 ..< maxSamples * 3:
      events.add alloc(uint64(index + 1), 1,
        timestampUs = uint64(index) * initialSampleIntervalUs)
    session.feed(events)
    check session.samples.len < maxSamples
    check session.samples[0].timestampUs == 0
    check session.sampleIntervalUs > initialSampleIntervalUs

  test "finished recordings end their history at the last event":
    let session = newProfileSession("finished")
    session.feed(alloc(1, 10, timestampUs = 0),
      alloc(2, 10, timestampUs = 50_000))
    check session.samples.len == 1
    discard session.ingest(ProfileEventBatch(state: pssComplete))
    check session.samples.len == 2
    check session.samples[^1].totalBytes == 20

suite "memory history series":
  test "every defined tag has its own history":
    let session = newProfileSession("tags")
    session.feed(defineTag(1, "UI"), defineTag(2, "Audio"),
      defineTag(3, "Idle"))
    session.feed(alloc(1, 100, 1, timestampUs = 0),
      alloc(2, 300, 2, timestampUs = 100_000),
      alloc(3, 50, 0, timestampUs = 200_000),
      free(1, timestampUs = 300_000))
    let series = session.tagSeries()
    check series.len == 3
    check session.seriesLabel(series[0]) == "Audio"
    check session.seriesLabel(series[1]) == "Idle"
    check session.seriesLabel(series[2]) == "UI"
    check session.currentValue(series[0]) == 300
    check session.currentValue(series[1]) == 0

    let ui = Series(kind: skTag, tagSlot: session.tagSlot(1))
    var history: seq[float64]
    for index in 0 ..< session.samples.len:
      history.add session.sampleValue(ui, index)
    check history == @[0.0, 100.0, 100.0, 100.0]
    check session.sampleValue(Series(kind: skUntagged), 3) == 50
    check session.sampleValue(Series(kind: skTotal), 3) == 450

  test "tag charts are sorted alphabetically, ignoring case":
    let session = newProfileSession("order")
    session.feed(defineTag(1, "zeta"), defineTag(2, "Beta"),
      defineTag(3, "alpha"), alloc(1, 1000, 1))
    var labels: seq[string]
    for entry in session.tagSeries():
      labels.add session.seriesLabel(entry)
    check labels == @["alpha", "Beta", "zeta"]

  test "allocations with several tags count toward each of them":
    let session = newProfileSession("multi")
    session.feed(defineTag(1, "UI"), defineTag(2, "Text"),
      defineTag(3, "Audio"))
    session.feed(allocTags(1, 100, @[1'u64, 2]),
      allocTags(2, 50, @[2'u64]),
      allocTags(3, 10, @[2'u64, 1, 2, 0]))
    let ui = session.tagSlot(1)
    let text = session.tagSlot(2)
    check session.totalBytes == 160
    check session.tagBytes[ui] == 110
    check session.tagBytes[text] == 160
    check session.tagBytes[session.tagSlot(3)] == 0
    check session.tagBytes[untaggedSlot] == 0
    check session.allocations[1].tagSet == session.allocations[3].tagSet
    check session.tagSetLabel(session.allocations[1].tagSet) == "UI, Text"

    session.feed(realloc(1, 4, 40, @[3'u64]), free(3))
    check session.tagBytes[ui] == 0
    check session.tagBytes[text] == 50
    check session.tagBytes[session.tagSlot(3)] == 40
    check session.tagSetLabel(session.allocations[4].tagSet) == "Audio"

  test "allocations without tags are untagged":
    let session = newProfileSession("untagged")
    session.feed(allocTags(1, 70, @[]), allocTags(2, 30, @[0'u64]))
    check session.tagBytes[untaggedSlot] == 100
    check session.tagSetLabel(session.allocations[1].tagSet) == "Untagged"
    check session.allocations[1].tagSet == session.allocations[2].tagSet

  test "tags first seen later read as zero in earlier samples":
    let session = newProfileSession("late tag")
    session.feed(alloc(1, 10, timestampUs = 0),
      alloc(2, 20, 7, timestampUs = 100_000),
      alloc(3, 30, 7, timestampUs = 200_000))
    let late = Series(kind: skTag, tagSlot: session.tagSlot(7))
    check session.sampleValue(late, 0) == 0
    check session.sampleValue(late, 2) == 20
    check session.seriesLabel(late) == "Tag 7"

  test "event rate is measured between samples":
    let session = newProfileSession("rate")
    var events: seq[TestEvent]
    for index in 0 ..< 20:
      events.add alloc(uint64(index + 1), 1,
        timestampUs = uint64(index) * 10_000)
    events.add alloc(100, 1, timestampUs = 200_000)
    session.feed(events)
    check session.samples.len == 3
    check session.eventRateAt(1) == 100.0
    check session.eventRateAt(0) == 100.0
    check session.currentValue(Series(kind: skEventRate)) == 100.0

suite "stack allocation chart":
  proc rateSession(): ProfileSession =
    ## Stack 1 allocates 100/s and stack 2 allocates 10/s for 6 seconds.
    result = newProfileSession("stacks")
    var events: seq[TestEvent]
    var pointer = 1'u64
    for ms in 0 ..< 6000:
      let timestampUs = uint64(ms) * 1000
      if ms mod 10 == 0:
        events.add alloc(pointer, 16, stackId = 1, timestampUs = timestampUs)
        inc pointer
      if ms mod 100 == 0:
        events.add alloc(pointer, 4096, stackId = 2,
          timestampUs = timestampUs)
        inc pointer
    result.feed(events)

  test "allocation rates use a sliding event-time window":
    let session = rateSession()
    check abs(session.stackUsage[1].allocationsPerSecond - 100.0) < 3
    check abs(session.stackUsage[2].allocationsPerSecond - 10.0) < 1

  test "allocation rates fall to zero after the window passes":
    let session = rateSession()
    session.feed(alloc(999_999, 1, stackId = 3, timestampUs = 20_000_000))
    check session.stackUsage[1].allocationsPerSecond == 0
    check session.stackUsage[2].allocationsPerSecond == 0

  test "sort modes order stacks by their metric and apply thresholds":
    let session = rateSession()
    var selection = session.selectStacks(ssmLiveBytes)
    check selection.visible.len == 1
    check selection.visible[0].stackId == 2
    check selection.hiddenAllocations == 600
    check selection.hiddenBytes == 600 * 16

    selection = session.selectStacks(ssmLiveAllocations)
    check selection.visible.len == 1
    check selection.visible[0].stackId == 1

    selection = session.selectStacks(ssmAllocationsPerSecond)
    check selection.visible.len == 1
    check selection.visible[0].stackId == 1

    selection = session.selectStacks(ssmTotalAllocations)
    check selection.visible.len == 0
    check selection.hiddenAllocations == 660

  test "comparison totals split around a reference stack":
    let session = newProfileSession("compare")
    session.feed(alloc(1, 300_000, stackId = 1), alloc(2, 400_000,
      stackId = 2), alloc(3, 500_000, stackId = 3))
    let selection = session.selectStacks(ssmLiveBytes)
    check selection.visible.len == 3
    let comparison = selection.visible.compareWith(
      selection.visible[1].usage, ssmLiveBytes)
    check comparison.largerBytes == 500_000
    check comparison.smallerBytes == 300_000
    check comparison.largerAllocations == 1

  test "stack baselines follow the session baseline":
    let session = newProfileSession("stack baseline")
    session.feed(alloc(1, 100, stackId = 1))
    session.setBaseline()
    session.feed(alloc(2, 50, stackId = 1), free(1))
    let usage = session.stackUsage[1]
    check usage.metricValue(ssmLiveBytes) == 50
    check usage.baselineMetricValue(ssmLiveBytes) == 100
    check usage.metricValue(ssmTotalAllocations) == 2
    check usage.baselineMetricValue(ssmTotalAllocations) == 1
    check formatSignedMetric(-50, ssmLiveBytes) == "-50 B"

suite "growing allocation sites":
  proc leakSession(): ProfileSession =
    ## Over 40 seconds, stack 1 leaks 1 KB every 100 ms, stack 2 grows and
    ## is freed again every 2 seconds, and stack 3 holds 1 MB the whole time.
    result = newProfileSession("leaks")
    var events: seq[TestEvent]
    var pointer = 1'u64
    var sawtooth: seq[uint64]
    events.add alloc(999_999, 1024 * 1024, stackId = 3)
    for step in 0 ..< 400:
      let timestampUs = uint64(step) * 100_000
      events.add alloc(pointer, 1024, stackId = 1, timestampUs = timestampUs)
      inc pointer
      if sawtooth.len == 20:
        for freed in sawtooth:
          events.add free(freed, timestampUs)
        sawtooth.setLen(0)
      events.add alloc(pointer, 8192, stackId = 2, timestampUs = timestampUs)
      sawtooth.add pointer
      inc pointer
    result.feed(events)

  test "growth statistics come from a least-squares fit":
    var entry = GrowingStack(coveredSeconds: 3)
    entry.measureGrowth([0, 10, 20, 30])
    check entry.growthBytes == 30
    check abs(entry.bytesPerSecond - 10) < 1e-9
    check abs(entry.fit - 1) < 1e-9
    check entry.nonDecreasingSteps == 1

    entry.measureGrowth([0, 20, 10, 30])
    check entry.fit < 1
    check abs(entry.nonDecreasingSteps - 2 / 3) < 1e-9

    entry.measureGrowth([30, 20, 10, 0])
    check entry.bytesPerSecond < 0
    check entry.fit == 0

  test "only steadily growing stacks are reported":
    let session = leakSession()
    let growing = session.findGrowingStacks(GrowthCriteria(window: gw30s,
      minFit: 0.8, minGrowthBytes: 64 * 1024))
    check growing.len == 1
    let leak = growing[0]
    check leak.stackId == 1
    check leak.coveredSeconds == 30
    check leak.history.len == 31
    check leak.growthBytes == 30 * 10 * 1024
    check abs(leak.bytesPerSecond - 10 * 1024) < 1
    check leak.fit > 0.99
    check leak.nonDecreasingSteps == 1

  test "the minimum growth and fit thresholds filter results":
    let session = leakSession()
    check session.findGrowingStacks(GrowthCriteria(window: gw30s,
      minFit: 0.8, minGrowthBytes: 400 * 1024)).len == 0
    check session.findGrowingStacks(GrowthCriteria(window: gw30s,
      minFit: 1.01, minGrowthBytes: 0)).len == 0

  test "long windows use the coarse history":
    let session = leakSession()
    var values: seq[int]
    let usage = session.stackUsage[1]
    check session.stackHistory(usage, gw10s.durationUs, values) == 10_000_000
    check values.len == 11
    check session.stackHistory(usage, gw5m.durationUs, values) == 35_000_000
    check values == @[0, 50, 100, 150, 200, 250, 300, 350].mapIt(it * 1024)
    let growing = session.findGrowingStacks(GrowthCriteria(window: gw5m,
      minFit: 0.8, minGrowthBytes: 64 * 1024))
    check growing.len == 1
    check growing[0].coveredSeconds == 35

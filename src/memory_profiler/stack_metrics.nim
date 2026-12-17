## Sort modes, thresholds, and aggregates for the stack allocation chart.

import std/[algorithm, tables]
import memory_profiler/[formatting, profile_session, profiling]

include nuigi/util/compat2

const
  stackMinLiveBytes* = 200 * 1024
  stackMinLiveAllocations* = 500
  stackMinTotalAllocations* = 40_000
  stackMinAllocationsPerSecond* = 20.0

type
  StackSortMode* = enum
    ssmLiveBytes
    ssmLiveAllocations
    ssmTotalAllocations
    ssmAllocationsPerSecond

  StackEntry* = object
    stackId*: uint64
    usage*: StackUsage

  StackSelection* = object
    ## Stacks passing the sort mode's threshold, sorted by its metric.
    visible*: seq[StackEntry]
    hiddenBytes*: int
    hiddenAllocations*: int

  StackComparison* = object
    ## Totals of the stacks ranking above and below a given stack.
    largerBytes*: int
    largerAllocations*: int
    smallerBytes*: int
    smallerAllocations*: int

  StackEntrySortKey = tuple[metric: float64, liveBytes: int,
    stackId: uint64, entry: StackEntry]

proc compareStackEntrySortKeys(a, b: StackEntrySortKey): int =
  result = cmp(b.metric, a.metric)
  if result == 0:
    result = cmp(b.liveBytes, a.liveBytes)
  if result == 0:
    result = cmp(a.stackId, b.stackId)

proc label*(mode: StackSortMode): string =
  case mode
  of ssmLiveBytes: "Live size"
  of ssmLiveAllocations: "Live allocations"
  of ssmTotalAllocations: "Total allocations"
  of ssmAllocationsPerSecond: "Allocations/s"

proc metricValue*(usage: StackUsage, mode: StackSortMode): float64 =
  case mode
  of ssmLiveBytes: max(0, usage.liveBytes).float64
  of ssmLiveAllocations: max(0, usage.liveAllocations).float64
  of ssmTotalAllocations: max(0, usage.totalAllocations).float64
  of ssmAllocationsPerSecond: max(0.0, usage.allocationsPerSecond)

proc baselineMetricValue*(usage: StackUsage, mode: StackSortMode): float64 =
  case mode
  of ssmLiveBytes: max(0, usage.baselineBytes).float64
  of ssmLiveAllocations: max(0, usage.baselineAllocations).float64
  of ssmTotalAllocations: max(0, usage.baselineTotalAllocations).float64
  of ssmAllocationsPerSecond: max(0.0, usage.baselineAllocationsPerSecond)

proc threshold*(mode: StackSortMode): float64 =
  case mode
  of ssmLiveBytes: stackMinLiveBytes.float64
  of ssmLiveAllocations: stackMinLiveAllocations.float64
  of ssmTotalAllocations: stackMinTotalAllocations.float64
  of ssmAllocationsPerSecond: stackMinAllocationsPerSecond

proc formatMetric*(value: float64, mode: StackSortMode): string =
  case mode
  of ssmLiveBytes: formatBytes(int(value))
  of ssmLiveAllocations, ssmTotalAllocations: $int(value)
  of ssmAllocationsPerSecond: formatRate(value)

proc formatSignedMetric*(value: float64, mode: StackSortMode): string =
  case mode
  of ssmLiveBytes: formatSignedBytes(int(value))
  of ssmLiveAllocations, ssmTotalAllocations: formatSignedCount(int(value))
  of ssmAllocationsPerSecond: formatSignedRate(value)

proc thresholdLabel*(mode: StackSortMode): string =
  ">= " & formatMetric(mode.threshold, mode)

proc passesThreshold*(usage: StackUsage, mode: StackSortMode): bool =
  usage.metricValue(mode) >= mode.threshold

proc selectStacks*(session: ProfileSession,
    mode: StackSortMode): StackSelection =
  prof("selectStacks")
  result = StackSelection(visible: @[])
  var sortedEntries: seq[StackEntrySortKey] = @[]
  for stackId, usage in uncheckedBorrow(session.stackUsage):
    if usage.passesThreshold(mode):
      let entry = StackEntry(stackId: stackId, usage: usage)
      sortedEntries.add (usage.metricValue(mode), usage.liveBytes, stackId,
        entry)
    else:
      result.hiddenBytes += max(0, usage.liveBytes)
      result.hiddenAllocations += max(0, usage.liveAllocations)
  sortedEntries.sort(compareStackEntrySortKeys)
  result.visible = newSeqOfCap[StackEntry](sortedEntries.len)
  for index in 0 ..< sortedEntries.len:
    let item {.cursor.} = sortedEntries[index]
    result.visible.add item.entry

proc compareWith*(entries: openArray[StackEntry], reference: StackUsage,
    mode: StackSortMode): StackComparison =
  result = StackComparison()
  let referenceValue = reference.metricValue(mode)
  for entry in entries:
    let value = entry.usage.metricValue(mode)
    if value > referenceValue:
      result.largerBytes += max(0, entry.usage.liveBytes)
      result.largerAllocations += max(0, entry.usage.liveAllocations)
    elif value < referenceValue:
      result.smallerBytes += max(0, entry.usage.liveBytes)
      result.smallerAllocations += max(0, entry.usage.liveAllocations)

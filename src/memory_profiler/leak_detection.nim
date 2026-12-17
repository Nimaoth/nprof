## Finds allocation sites whose live size grows steadily, which is the
## typical signature of a leak.
##
## For every stack, the live bytes over the selected window are fitted with a
## least-squares line. A stack is reported when the line rises, fits the data
## well (R² of at least `minFit`), and the live size grew by at least
## `minGrowthBytes` over the window.

import std/[algorithm, tables]
import memory_profiler/[profile_session, profiling]

include nuigi/util/compat2

const
  minGrowthSamples* = 4

type
  GrowthWindow* = enum
    gw10s = "10 s"
    gw30s = "30 s"
    gw1m = "1 min"
    gw2m = "2 min"
    gw5m = "5 min"
    gw10m = "10 min"

  GrowthCriteria* = object
    window*: GrowthWindow
    minFit*: float64
    minGrowthBytes*: int

  GrowingStack* = object
    stackId*: uint64
    history*: seq[int]
      ## Live bytes over the window, oldest first, evenly spaced.
    coveredSeconds*: float64
    growthBytes*: int
      ## Live bytes at the end of the window minus those at its start.
    bytesPerSecond*: float64
      ## Slope of the fitted line.
    fit*: float64
      ## R² of the fitted line; 1 means perfectly linear growth.
    nonDecreasingSteps*: float64
      ## Fraction of sample-to-sample steps in which the size did not shrink.

proc durationUs*(window: GrowthWindow): uint64 =
  let seconds = case window
    of gw10s: 10
    of gw30s: 30
    of gw1m: 60
    of gw2m: 120
    of gw5m: 300
    of gw10m: 600
  uint64(seconds) * 1_000_000

proc defaultGrowthCriteria*(): GrowthCriteria =
  GrowthCriteria(window: gw1m, minFit: 0.8, minGrowthBytes: 64 * 1024)

proc measureGrowth*(entry: var GrowingStack, values: openArray[int]) =
  ## Fills the growth statistics of `entry` from evenly spaced `values`
  ## covering `entry.coveredSeconds`.
  let count = values.len
  entry.growthBytes = 0
  entry.bytesPerSecond = 0
  entry.fit = 0
  entry.nonDecreasingSteps = 0
  if count < 2:
    return
  entry.growthBytes = values[^1] - values[0]
  var meanX = 0.0
  var meanY = 0.0
  for index, value in values:
    meanX += index.float64
    meanY += value.float64
  meanX /= count.float64
  meanY /= count.float64
  var sxx = 0.0
  var sxy = 0.0
  var syy = 0.0
  var nonDecreasing = 0
  for index, value in values:
    let dx = index.float64 - meanX
    let dy = value.float64 - meanY
    sxx += dx * dx
    sxy += dx * dy
    syy += dy * dy
    if index > 0 and value >= values[index - 1]:
      inc nonDecreasing
  entry.nonDecreasingSteps = nonDecreasing.float64 / float64(count - 1)
  let slopePerSample = sxy / sxx
  if entry.coveredSeconds > 0:
    entry.bytesPerSecond = slopePerSample * float64(count - 1) /
      entry.coveredSeconds
  if syy > 0 and sxy > 0:
    entry.fit = sxy * sxy / (sxx * syy)

proc findGrowingStacks*(session: ProfileSession,
    criteria: GrowthCriteria): seq[GrowingStack] =
  ## Stacks matching `criteria`, largest growth first.
  prof("findGrowingStacks")
  var values: seq[int] = @[]
  result = @[]
  for stackId, usage in uncheckedBorrow(session.stackUsage):
    let coveredUs = session.stackHistory(usage,
      criteria.window.durationUs, values)
    if values.len < minGrowthSamples:
      continue
    var entry = GrowingStack(stackId: stackId,
      coveredSeconds: coveredUs.float64 / 1_000_000.0)
    entry.measureGrowth(values)
    if entry.bytesPerSecond > 0 and entry.fit >= criteria.minFit and
        entry.growthBytes >= criteria.minGrowthBytes:
      entry.history = values
      result.add entry
  result.sort(proc(a, b: GrowingStack): int =
    result = cmp(b.growthBytes, a.growthBytes)
    if result == 0:
      result = cmp(a.stackId, b.stackId))

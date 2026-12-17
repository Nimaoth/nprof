## Memory history charts and the stack allocation chart.

import std/[strutils, tables]
import nuigi
import nuigi/widgets
import nuigi/widgets/collapsing_header
import nuigi/layout/flex
import nuigi/core/vecmath
import nuigi/core/[arena, array_view]
import memory_profiler/[formatting, leak_detection, profile_session,
  profiling, stack_metrics]

include nuigi/util/compat2

const
  defaultStackMaxBars* = 256.0'f32
  maxVisibleGrowingStacks = 20

type
  SessionView* = ref object
    ## Per-session UI state that is not part of the profiling data.
    stackSortMode*: StackSortMode
    stackMaxBars*: float32
    hoveredStackId*: uint64
    hasHoveredStack*: bool
    growthWindow*: GrowthWindow
    growthMinFit*: float32
    growthMinKilobytes*: float32
    growthCache: seq[GrowingStack]
    growthCacheVersion: int
    growthCacheCriteria: GrowthCriteria
    growthCacheValid: bool
    expandedGrowthStacks: Table[uint64, bool]
      ## Whether a growing stack's trace is expanded; collapsed by default.

  ChartDraw = ref object
    session: ProfileSession
    view: SessionView
    series: Series
    stacks: seq[StackEntry]
    stackMode: StackSortMode
    values: seq[int]

var
  chartDraws: seq[ChartDraw]
  chartDrawCursor: int
  chartNeedsRender: bool

proc newSessionView*(): SessionView =
  let criteria = defaultGrowthCriteria()
  SessionView(stackSortMode: ssmLiveBytes, stackMaxBars: defaultStackMaxBars,
    growthWindow: criteria.window, growthMinFit: criteria.minFit.float32,
    growthMinKilobytes: float32(criteria.minGrowthBytes div 1024))

proc beginChartFrame*() =
  ## Must be called once per frame before any chart is built.
  assumeSyncBlock:
    chartDrawCursor = 0

proc takeChartNeedsRender*(): bool =
  ## True once after a chart needs another frame, for example because its
  ## hover state changed content rendered outside the chart.
  assumeSyncBlock:
    result = chartNeedsRender
    chartNeedsRender = false

proc requestChartRender*() =
  ## Requests another frame after a chart changes shared UI state.
  assumeSyncBlock:
    chartNeedsRender = true

proc acquireChartDraw(session: ProfileSession): ChartDraw =
  # Deferred build callbacks run at the end of the frame, so their data must
  # stay alive until then; draw records are reused across frames.
  assumeSyncBlock:
    if chartDrawCursor >= chartDraws.len:
      chartDraws.add ChartDraw(session: session, view: newSessionView())
    result = chartDraws[chartDrawCursor]
    result.session = session
    inc chartDrawCursor

proc upColor(): UiColor = rgba(0.75'f32, 0.35'f32, 0.35'f32, 1)
proc downColor(): UiColor = rgba(0.35'f32, 0.45'f32, 0.85'f32, 1)
proc flatColor(): UiColor = rgba(0.6'f32, 0.6'f32, 0.6'f32, 1)
proc chartBackground*(): UiColor = rgba(0.07'f32, 0.08'f32, 0.11'f32, 1)

proc brighten(color: UiColor, amount: float32): UiColor =
  rgba(min(1, color.r + amount), min(1, color.g + amount),
    min(1, color.b + amount), color.a)

proc formatSeriesValue(series: Series, value: float64): string =
  if series.kind == skEventRate: formatRate(value)
  else: formatBytes(int(value))

proc formatSignedSeriesValue(series: Series, value: float64): string =
  if series.kind == skEventRate: formatSignedRate(value)
  else: formatSignedBytes(int(value))

proc hoveredLocalX*(builder: var UiBuilder, nodeIndex: int,
    size: Vec2): float32 =
  ## Mouse x relative to the node, or -1 when the node is not hovered.
  ## Uses the previous frame's position because that is what is on screen.
  let origin = builder.absoluteNodePosPrev(builder.currentNode.id, nodeIndex)
  let mouse = builder.frameCtx.input.mouse
  if builder.wasHovered(nodeIndex, includeChildren = true) and
      mouse.x >= origin.x and mouse.x < origin.x + size.x and
      mouse.y >= origin.y and mouse.y < origin.y + size.y:
    mouse.x - origin.x
  else:
    -1

proc chartSize*(builder: var UiBuilder, nodeIndex: int): Vec2 =
  ## Fill sizes are not always resolved when deferred builds run, so fall
  ## back to the size from the previous, fully laid out frame.
  result = builder.currentNode.size
  if result.x > 0 and result.y > 0:
    return
  let previous = builder.previousNodeIndex(builder.currentNode.id, nodeIndex)
  if previous >= 0:
    result = builder.previousFrame.nodes[previous].size
  if result.x <= 0 or result.y <= 0:
    assumeSyncBlock:
      chartNeedsRender = true

proc chartTooltip*(builder: var UiBuilder, text: string) =
  builder.node("chart-tooltip"):
    discard builder.fit().padding(3).fillBackground()
      .backgroundColor(rgba(0'f32, 0'f32, 0'f32, 0.8'f32))
    builder.label(text)

proc drawSeriesChart(builder: var UiBuilder, nodeIndex, userData: int)
    {.nimcall, raises: [].} =
  prof("drawSeriesChart")
  let draw = cast[ChartDraw](userData)
  let session = draw.session
  let series = draw.series
  let size = builder.chartSize(nodeIndex)
  let sampleCount = session.samples.len
  if sampleCount == 0 or size.x <= 0 or size.y <= 0:
    builder.label("Waiting for samples")
    return

  # Like Nev's profiler, each bar averages a range of samples and roughly
  # two pixels are used per bar.
  let barCount = min(sampleCount, max(1, int(size.x * 0.5'f32)))
  var values = newSeq[float64](barCount)
  var minValue = Inf
  var maxValue = -Inf
  for bar in 0 ..< barCount:
    let first = bar * sampleCount div barCount
    let last = max(first + 1, (bar + 1) * sampleCount div barCount)
    var sum = 0.0
    for index in first ..< last:
      sum += session.sampleValue(series, index)
    values[bar] = sum / float64(last - first)
    minValue = min(minValue, values[bar])
    maxValue = max(maxValue, values[bar])

  # Bars grow up from the baseline when above it and down when below it.
  let baseline = session.baselineValue(series)
  let maxAbove = max(0.0, maxValue - baseline)
  let maxBelow = max(0.0, baseline - minValue)
  let zeroY =
    if maxBelow <= 0: size.y
    elif maxAbove <= 0: 0'f32
    else: size.y * 0.5'f32
  let barWidth = size.x / barCount.float32
  let drawnWidth = if barWidth > 3: barWidth - 1 else: barWidth
  let localX = builder.hoveredLocalX(nodeIndex, size)
  let hoveredBar = if localX < 0: -1
    else: clamp(int(localX / barWidth), 0, barCount - 1)

  var commands = builder.frame.arena[].allocArray(barCount + 2,
    UiRenderCommand)
  for bar in 0 ..< barCount:
    let delta = values[bar] - baseline
    let x = bar.float32 * barWidth
    var color = if delta >= 0: upColor() else: downColor()
    if bar == hoveredBar:
      color = color.brighten(0.25)
    if delta >= 0:
      let height = if maxAbove > 0: zeroY * float32(delta / maxAbove)
        else: 0'f32
      let barHeight = max(1'f32, height)
      commands[bar] = UiRenderCommand(kind: CmdRectFill,
        pos: vec2(x, zeroY - barHeight), size: vec2(drawnWidth, barHeight),
        color: color)
    else:
      let height = (size.y - zeroY) * float32(-delta / maxBelow)
      commands[bar] = UiRenderCommand(kind: CmdRectFill,
        pos: vec2(x, zeroY), size: vec2(drawnWidth, max(1'f32, height)),
        color: color)
  commands[barCount] = UiRenderCommand(kind: CmdRectFill,
    pos: vec2(0, clamp(zeroY - 0.5'f32, 0, size.y - 1)), size: vec2(size.x, 1),
    color: rgba(1'f32, 1'f32, 1'f32, 0.25'f32))
  commands[barCount + 1] = UiRenderCommand(kind: CmdRectFill,
    pos: vec2(max(0, hoveredBar).float32 * barWidth, 0),
    size: vec2(if hoveredBar >= 0: max(1'f32, drawnWidth) else: 0'f32,
      size.y), color: rgba(1'f32, 1'f32, 1'f32, 0.08'f32))
  discard builder.customRenderCommands(commands)

  if hoveredBar >= 0:
    let first = hoveredBar * sampleCount div barCount
    let last = max(first + 1, (hoveredBar + 1) * sampleCount div barCount)
    let seconds = (session.samples[first].timestampUs.float64 +
      session.samples[last - 1].timestampUs.float64) * 0.5 / 1_000_000.0
    let value = values[hoveredBar]
    builder.chartTooltip(formatSeconds(seconds) & "  " &
      series.formatSeriesValue(value) & "  (" &
      series.formatSignedSeriesValue(value - baseline) & " from baseline)")

proc renderSeriesChart*(builder: var UiBuilder, session: ProfileSession,
    series: Series, height: float32, key: string) =
  prof("renderSeriesChart")
  let current = session.currentValue(series)
  let delta = current - session.baselineValue(series)
  builder.label(session.seriesLabel(series) & ": " &
    series.formatSeriesValue(current) & "  |  " &
    series.formatSignedSeriesValue(delta) & " from baseline")
  let draw = acquireChartDraw(session)
  draw.session = session
  draw.series = series
  builder.node(key):
    discard builder.fillX().height(height).fillBackground()
      .backgroundColor(chartBackground())
      .deferBuild(drawSeriesChart, cast[int](draw))

proc drawStackChart(builder: var UiBuilder, nodeIndex, userData: int)
    {.nimcall, raises: [].} =
  prof("drawStackChart")
  let draw = cast[ChartDraw](userData)
  let size = builder.chartSize(nodeIndex)
  let count = draw.stacks.len
  if count == 0 or size.x <= 0 or size.y <= 0:
    builder.label("No allocation sites above the threshold.")
    return
  let mode = draw.stackMode
  var maxMetric = 1.0
  for index in 0 ..< draw.stacks.len:
    let entry {.cursor.} = draw.stacks[index]
    maxMetric = max(maxMetric, max(entry.usage.metricValue(mode),
      entry.usage.baselineMetricValue(mode)))
  let barWidth = size.x / count.float32
  let drawnWidth = max(1'f32, if barWidth > 3: barWidth - 1 else: barWidth)
  let view = draw.view

  let localX = builder.hoveredLocalX(nodeIndex, size)
  if localX >= 0:
    let hoveredId = draw.stacks[clamp(int(localX / barWidth), 0,
      count - 1)].stackId
    if not view.hasHoveredStack or view.hoveredStackId != hoveredId:
      view.hoveredStackId = hoveredId
      view.hasHoveredStack = true
      assumeSyncBlock:
        chartNeedsRender = true

  var commands = builder.frame.arena[].allocArray(count * 2, UiRenderCommand)
  for index in 0 ..< draw.stacks.len:
    let entry {.cursor.} = draw.stacks[index]
    let current = entry.usage.metricValue(mode)
    let baseline = entry.usage.baselineMetricValue(mode)
    let trend = if current > baseline: upColor()
      elif current < baseline: downColor()
      else: flatColor()
    let hovered = view.hasHoveredStack and
      entry.stackId == view.hoveredStackId
    let currentHeight = max(1'f32, size.y * float32(current / maxMetric))
    let baselineHeight = max(1'f32, size.y * float32(baseline / maxMetric))
    let x = index.float32 * barWidth
    commands[index * 2] = UiRenderCommand(kind: CmdRectFill,
      pos: vec2(x, size.y - currentHeight),
      size: vec2(drawnWidth, currentHeight),
      color: if hovered: trend.brighten(0.25) else: trend)
    commands[index * 2 + 1] = UiRenderCommand(kind: CmdRectFill,
      pos: vec2(x, size.y - baselineHeight),
      size: vec2(drawnWidth, baselineHeight),
      color: rgba(trend.r * 0.8'f32, trend.g * 0.8'f32, trend.b * 0.8'f32,
        0.5'f32))
  discard builder.customRenderCommands(commands)

proc renderStackDetails(builder: var UiBuilder, session: ProfileSession,
    selection: StackSelection, view: SessionView) =
  prof("renderStackDetails")
  let mode = view.stackSortMode
  let hiddenText = "Below threshold: " & formatBytes(selection.hiddenBytes) &
    " in " & $selection.hiddenAllocations & " live allocations"
  var hoveredIndex = -1
  if view.hasHoveredStack:
    for index, entry in selection.visible:
      if entry.stackId == view.hoveredStackId:
        hoveredIndex = index
        break
  if hoveredIndex < 0:
    builder.label("Hover a bar to inspect its allocation site.")
    builder.label(hiddenText)
    return

  let entry = selection.visible[hoveredIndex]
  let usage = entry.usage
  let current = usage.metricValue(mode)
  let baseline = usage.baselineMetricValue(mode)
  let comparison = selection.visible.compareWith(usage, mode)
  builder.label("Stack " & $entry.stackId & "  (rank " & $(hoveredIndex + 1) &
    " of " & $selection.visible.len & ")")
  builder.label("Live: " & formatBytes(usage.liveBytes) & " in " &
    $usage.liveAllocations & " allocations")
  builder.label("Total allocations: " & $usage.totalAllocations & "  |  " &
    formatRate(usage.allocationsPerSecond))
  builder.label(mode.label & ": " & formatMetric(current, mode) &
    "  |  baseline " & formatMetric(baseline, mode) & "  |  " &
    formatSignedMetric(current - baseline, mode))
  builder.label("Ranked higher: " & formatBytes(comparison.largerBytes) &
    " in " & $comparison.largerAllocations & " allocations")
  builder.label("Ranked lower: " & formatBytes(comparison.smallerBytes) &
    " in " & $comparison.smallerAllocations & " allocations")
  builder.label(hiddenText)
  let stack = session.stackText(entry.stackId)
  builder.layoutVertical("hovered-stack-trace"):
    discard builder.fillX().fitY().padding(6).gap(2).fillBackground()
      .styleIndex(UiStyleIndexPanel)
    if stack.len == 0:
      builder.label("Unknown allocation site")
    for frame in stack.splitLines():
      builder.label(frame)

proc renderStackChart*(builder: var UiBuilder, session: ProfileSession,
    view: SessionView, height: float32 = 140) =
  prof("renderStackChart")
  let mode = view.stackSortMode
  let selection = session.selectStacks(mode)
  let visibleCount = min(selection.visible.len,
    max(1, int(view.stackMaxBars)))
  builder.label($selection.visible.len & " of " & $session.stackUsage.len &
    " allocation sites with " & mode.label.toLowerAscii & " " &
    mode.thresholdLabel & "  (showing " & $visibleCount & ")")
  builder.layoutHorizontal("stack-sort-modes"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Sort by:")
    for candidate in ssmLiveBytes .. ssmAllocationsPerSecond:
      let text = if candidate == mode: "[" & candidate.label & "]"
        else: candidate.label
      if builder.button(text):
        view.stackSortMode = candidate
  builder.layoutHorizontal("stack-max-bars"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Max bars:")
    discard builder.dragFloat(view.stackMaxBars, defaultStackMaxBars, 16, 512)

  let draw = acquireChartDraw(session)
  draw.session = session
  draw.view = view
  draw.stackMode = mode
  draw.stacks.setLen(0)
  for index in 0 ..< visibleCount:
    draw.stacks.add selection.visible[index]
  builder.node("stack-allocation-chart"):
    discard builder.fillX().height(height).fillBackground()
      .backgroundColor(chartBackground())
      .deferBuild(drawStackChart, cast[int](draw))
  builder.renderStackDetails(session, selection, view)

proc drawSparkline(builder: var UiBuilder, nodeIndex, userData: int)
    {.nimcall, raises: [].} =
  prof("drawSparkline")
  let draw = cast[ChartDraw](userData)
  let size = builder.chartSize(nodeIndex)
  let count = draw.values.len
  if count < 2 or size.x <= 0 or size.y <= 0:
    return
  # Scale between the smallest and largest value so the trend is visible
  # even when the growth is small compared with the total size.
  var minimum = draw.values[0]
  var maximum = draw.values[0]
  for index in 0 ..< draw.values.len:
    let value = draw.values[index]
    minimum = min(minimum, value)
    maximum = max(maximum, value)
  let span = max(1, maximum - minimum).float32
  template point(index: int): Vec2 =
    vec2(index.float32 / float32(count - 1) * size.x,
      size.y - 1 - float32(draw.values[index] - minimum) / span *
        (size.y - 2))
  var commands = builder.frame.arena[].allocArray(count - 1, UiRenderCommand)
  for index in 1 ..< count:
    commands[index - 1] = UiRenderCommand(kind: CmdLine,
      pos: point(index - 1), pos2: point(index), thickness: 1.5,
      color: upColor())
  discard builder.customRenderCommands(commands)

proc renderStackLines(builder: var UiBuilder, stack: string) =
  if stack.len == 0:
    builder.label("Unknown allocation site")
  for frame in stack.splitLines():
    builder.label(frame)

proc stackTooltip(builder: var UiBuilder, stack: string) =
  ## Like Nuigi's `tooltip`, but opens below the cursor in the upper half of
  ## the window so tall stack traces are not cut off at the top.
  let mouse = builder.frameCtx.input.mouse
  let below = mouse.y < builder.frameCtx.viewportSize.y * 0.5'f32
  let style = builder.themeStyle(UiStyleIndexTooltip)
  builder.withParent(builder.overlays):
    builder.layoutVertical("growth-stack-tooltip"):
      discard builder.fit().padding(6).gap(2)
        .backgroundColor(style[].fillColor).borderWidth(1)
        .borderColor(style[].borderColor)
      builder.renderStackLines(stack)
      discard builder.offsets(mouse.x + 12'f32,
        mouse.y + (if below: 16'f32 else: -4'f32),
        0'f32, 0'f32).pivot(0'f32, if below: 0'f32 else: 1'f32)
        .finishAnchors().noHover()

proc growthCriteria(view: SessionView): GrowthCriteria =
  GrowthCriteria(window: view.growthWindow,
    minFit: clamp(view.growthMinFit.float64, 0, 1),
    minGrowthBytes: int(max(0'f32, view.growthMinKilobytes) * 1024))

proc growingStacks(session: ProfileSession,
    view: SessionView): seq[GrowingStack] =
  ## Cached until new stack history is recorded or the criteria change.
  let criteria = view.growthCriteria()
  let version = session.stackHistoryVersion()
  if not view.growthCacheValid or view.growthCacheVersion != version or
      view.growthCacheCriteria != criteria:
    view.growthCache = session.findGrowingStacks(criteria)
    view.growthCacheVersion = version
    view.growthCacheCriteria = criteria
    view.growthCacheValid = true
  view.growthCache

proc renderGrowingStacks*(builder: var UiBuilder, session: ProfileSession,
    view: SessionView) =
  prof("renderGrowingStacks")
  builder.layoutHorizontal("growth-window"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Window:")
    for window in gw10s .. gw10m:
      let text = if window == view.growthWindow: "[" & $window & "]"
        else: $window
      if builder.button(text):
        view.growthWindow = window
  builder.layoutHorizontal("growth-thresholds"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Min line fit:")
    discard builder.dragFloat(view.growthMinFit, 0.8'f32, 0'f32, 1'f32,
      trackWidth = 90'f32)
    builder.label("Min growth (KB):")
    discard builder.dragFloat(view.growthMinKilobytes, 64'f32, 0'f32,
      65536'f32, trackWidth = 90'f32)

  let growing = session.growingStacks(view)
  var covered = 0.0
  for entry in growing:
    covered = max(covered, entry.coveredSeconds)
  var summary = $growing.len & " allocation sites grew steadily over the " &
    "last " & $view.growthWindow
  let windowSeconds = view.growthWindow.durationUs.float64 / 1_000_000.0
  if growing.len > 0 and covered < windowSeconds - 0.5:
    summary.add " (only " & formatSeconds(covered) & " recorded)"
  builder.label(summary)
  if growing.len == 0:
    builder.label("No allocation site's live size grew steadily in this " &
      "window.")

  for index in 0 ..< min(growing.len, maxVisibleGrowingStacks):
    let entry = growing[index].addr
    builder.layoutVertical("growing-stack-" & $entry.stackId):
      discard builder.fillX().fitY().padding(6).gap(2).fillBackground()
        .styleIndex(UiStyleIndexPanel)
      builder.label(formatSignedBytes(entry.growthBytes) & " in " &
        formatSeconds(entry.coveredSeconds) & "  (" &
        formatBytes(int(entry.bytesPerSecond)) & "/s)  |  stack " &
        $entry.stackId)
      builder.label("Line fit " & formatFloat(entry.fit, ffDecimal, 2) &
        "  |  never shrank in " &
        $int(entry.nonDecreasingSteps * 100 + 0.5) & "% of steps")
      # The cached entry is only refreshed on new history samples, so read
      # the live usage directly.
      let usage = session.stackUsage.getOrDefault(entry.stackId)
      builder.label("Live: " & formatBytes(usage.liveBytes) & " in " &
        $usage.liveAllocations & " allocations")
      let stack = session.stackText(entry.stackId)
      var expanded = view.expandedGrowthStacks.getOrDefault(entry.stackId)
      let draw = acquireChartDraw(session)
      draw.values = entry.history
      builder.node("growth-sparkline"):
        discard builder.fillX().height(32).fillBackground()
          .backgroundColor(chartBackground())
          .deferBuild(drawSparkline, cast[int](draw))
        if not expanded and builder.wasHovered():
          builder.stackTooltip(stack)
      builder.collapsingHeader("Stack trace", expanded):
        builder.layoutVertical("growing-stack-trace"):
          discard builder.fillX().fitY().padding(4).gap(2)
          builder.renderStackLines(stack)
      if expanded != view.expandedGrowthStacks.getOrDefault(entry.stackId):
        view.expandedGrowthStacks[entry.stackId] = expanded

## Frame-time plots and flame graph for performance sessions.
##
## Adapted from Nuigi's `nuigi/debug/profiler_ui`, which visualizes the
## in-process profiler. This copy reads a recorded `PerfSession` instead of
## Nuigi's global event buffer, shows every recorded thread, and splits the
## time plots and the flame graph into separate panels.

import std/[algorithm, math, strutils, tables]
import nuigi
import nuigi/widgets
import nuigi/widgets/plot
import nuigi/layout/flex
import nuigi/core/vecmath
import nuigi/core/[arena, array_view]
import memory_profiler/[charts, formatting, perf_session, profiling]

include nuigi/util/compat2

const
  NsPerUs = 1000.0
  NsPerMs = 1_000_000.0
  FlameRowHeight* = 20.0
    ## Height of a single flame-graph row in pixels.
  FlameLaneHeader = 18.0
  FlameLaneGap = 6.0
  FlameEdgeMargin = 25.0
  MinZoneWidth = 2.0
    ## Narrower zones are merged into dimmed blocks.
  MinLabelWidth = 10.0
  MaxFlameRects = 50000
  MaxPlotStats* = 64
  MinScaleX = 1e-7
  MaxScaleX = 1000.0
  defaultPlotFrames = 512.0'f32
  defaultPlotScaleMs = 33.3'f32
  defaultHitchMs = 20.0'f32

type
  PerfView* = ref object
    ## Per-session UI state for a performance session.
    session: PerfSession
      ## Set every frame before the deferred plot and flame graph run.
    plottedScopes*: seq[string]
      ## Scope-name prefixes plotted next to the frame time.
    plottedScopesText*: string
    plotScaleMs*: float32
    plotFrames*: float32
    plotFollowsLatest*: bool
    plotLastFrame*: float64
      ## Rightmost plotted frame when not following the latest frame.
    followLatest*: bool
    selectedFrameValue*: float32
      ## Selected frame when not following the latest frame.
    hitchMs*: float32
    scaleX*: float64
      ## Flame graph pixels per microsecond.
    scrollX*: float64
    scrollY*: float64
    fitPending: bool
    fitWidth: float64
      ## Width of the last automatic fit, or 0 after the user zooms or pans.
    panning: bool
    plotPanning: bool
    plotDragDistance: float64
    flameWidth: float64
    samples: seq[seq[float32]]
    nameIds: seq[seq[uint64]]
    nameIdsVersion: int
    nameIdsKey: seq[string]

  FlameRect = object
    x1, x2, y: float64
    depth: int
    nameId: uint64
    startNs: uint64
    durationNs: uint64
    threadId: uint64
    merged: bool

func hsvToRgba*(h, s, v: float32, a: float32 = 1.0'f32): UiColor =
  ## Convert an HSV color (h in [0,1), s/v in [0,1]) to a UiColor.
  let hh = h - floor(h)
  let i = int(hh * 6.0'f32)
  let f = hh * 6.0'f32 - i.float32
  let p = v * (1.0'f32 - s)
  let q = v * (1.0'f32 - f * s)
  let t = v * (1.0'f32 - (1.0'f32 - f) * s)
  case i mod 6
  of 0: rgba(v, t, p, a)
  of 1: rgba(q, v, p, a)
  of 2: rgba(p, v, t, a)
  of 3: rgba(p, q, v, a)
  of 4: rgba(t, p, v, a)
  else: rgba(v, p, q, a)

proc newPerfView*(): PerfView =
  PerfView(plotScaleMs: defaultPlotScaleMs, plotFrames: defaultPlotFrames,
    plotFollowsLatest: true, followLatest: true, hitchMs: defaultHitchMs,
    scaleX: 0.5, fitPending: true)

proc parsePlottedScopes*(text: string): seq[string] =
  result = newSeq[string](0)
  for part in text.split(','):
    let scope = part.strip()
    if scope.len > 0 and scope notin result:
      result.add scope

proc togglePlottedScope*(view: PerfView, scope: string) =
  let index = view.plottedScopes.find(scope)
  if index >= 0:
    view.plottedScopes.delete(index)
  else:
    view.plottedScopes.add scope
  view.plottedScopesText = view.plottedScopes.join(", ")

proc selectedFrame*(view: PerfView, session: PerfSession): int =
  ## Selected completed frame, or -1 before the first frame completes.
  let completed = session.completedFrameCount
  if completed == 0:
    return -1
  if view.followLatest:
    return completed - 1
  clamp(int(view.selectedFrameValue), 0, completed - 1)

proc plotRange(view: PerfView, session: PerfSession): (float64, float64) =
  ## First and last plotted frame.
  let completed = session.completedFrameCount
  if completed < 2:
    return (0.0, 0.0)
  let span = clamp(view.plotFrames.float64 - 1, 1.0,
    max(1.0, (completed - 1).float64))
  let last =
    if view.plotFollowsLatest: (completed - 1).float64
    else: clamp(view.plotLastFrame, span, (completed - 1).float64)
  (max(0.0, last - span), last)

proc movePlot(view: PerfView, session: PerfSession, last: float64) =
  let (firstFrame, lastFrame) = view.plotRange(session)
  view.plotLastFrame = clamp(last, lastFrame - firstFrame,
    (session.completedFrameCount - 1).float64)
  view.plotFollowsLatest =
    view.plotLastFrame >= (session.completedFrameCount - 1).float64

proc revealInPlot(view: PerfView, session: PerfSession, frame: int) =
  let (first, last) = view.plotRange(session)
  if frame.float64 >= first and frame.float64 <= last:
    return
  let completed = session.completedFrameCount
  view.plotLastFrame = min((completed - 1).float64,
    frame.float64 + view.plotFrames.float64 / 2)
  view.plotFollowsLatest = view.plotLastFrame >= (completed - 1).float64

proc selectFrame*(view: PerfView, session: PerfSession, frame: int) =
  ## Selects `frame`, fits it into the flame graph, and scrolls the plot to
  ## it if necessary.
  view.followLatest = false
  view.selectedFrameValue = frame.float32
  view.fitPending = true
  view.revealInPlot(session, frame)

proc findHitch(view: PerfView, session: PerfSession, start,
    step: int): int =
  let thresholdNs = uint64(max(0'f32, view.hitchMs) * NsPerMs)
  var frame = start + step
  while frame >= 0 and frame < session.completedFrameCount:
    if session.frameDurationNs(frame) >= thresholdNs:
      return frame
    frame += step
  -1

proc plottedNameIds(view: PerfView, session: PerfSession) =
  ## Resolves the plotted prefixes to name IDs once per session change.
  if view.nameIdsVersion == session.version and
      view.nameIdsKey == view.plottedScopes and
      view.nameIds.len == view.plottedScopes.len:
    return
  view.nameIds.setLen(0)
  for index in 0 ..< view.plottedScopes.len:
    let scope {.cursor.} = view.plottedScopes[index]
    view.nameIds.add session.matchingNameIds(scope)
  view.nameIdsVersion = session.version
  view.nameIdsKey = view.plottedScopes

proc formatMs(ns: uint64): string =
  formatFloat(ns.float64 / NsPerMs, ffDecimal, 3) & " ms"

proc samplePlot(x: float32, userData: int): float32 {.gcsafe,
    raises: [].} =
  let values = cast[ptr seq[float32]](userData)
  if values[].len == 0:
    return 0
  values[][clamp(int(x + 0.5'f32), 0, values[].high)]

proc frameCoordinate(session: PerfSession, timestampNs: float64): float64 =
  let completed = session.completedFrameCount
  if timestampNs <= session.frames[0].startNs.float64:
    return 0
  if timestampNs >= session.frameEndNs(completed - 1).float64:
    return completed.float64
  var low = 0
  var high = completed
  while low + 1 < high:
    let middle = low + (high - low) div 2
    if session.frames[middle].startNs.float64 <= timestampNs:
      low = middle
    else:
      high = middle
  low.float64 + (timestampNs - session.frames[low].startNs.float64) /
    max(1.0, session.frameDurationNs(low).float64)

proc flameTransform(view: PerfView, session: PerfSession, width: float64):
    tuple[anchorNs, scale, scroll: float64, fitting: bool] =
  result = (0.0, view.scaleX, view.scrollX, false)
  let selected = view.selectedFrame(session)
  result.anchorNs =
    if selected >= 0: session.frameEndNs(selected).float64
    else: session.currentTimeNs.float64
  if view.fitPending or (view.fitWidth > 0 and view.fitWidth != width):
    let span =
      if selected >= 0: session.frameDurationNs(selected)
      else: session.currentTimeNs - session.firstTimeNs
    if span > 0:
      result.scale = clamp((width - FlameEdgeMargin * 2) /
        (span.float64 / NsPerUs), MinScaleX, MaxScaleX)
      result.scroll = 0
      result.fitting = true

proc flameTimeRange(view: PerfView, session: PerfSession): (float64, float64) =
  let transform = view.flameTransform(session, view.flameWidth)
  let right = transform.anchorNs + (FlameEdgeMargin - transform.scroll) /
    transform.scale * NsPerUs
  (right - view.flameWidth / transform.scale * NsPerUs, right)

proc drawFramePlot(builder: var UiBuilder, nodeIndex, userData: int)
    {.nimcall, raises: [].} =
  prof("drawFramePlot")
  let view = cast[PerfView](userData)
  let session = view.session
  let size = builder.chartSize(nodeIndex)
  let completed = session.completedFrameCount
  if size.x <= 0 or size.y <= 0:
    return
  if completed < 2:
    builder.chartTooltip("Waiting for frames")
    return

  let input = builder.frameCtx.input
  let localX = builder.hoveredLocalX(nodeIndex, size)
  if builder.previousOutput.scrolledId == builder.currentNode.id:
    if ModAlt in input.modsDown:
      let (first, last) = view.plotRange(session)
      view.movePlot(session, last - input.wheel.y.float64 * 20 /
        size.x.float64 * (last - first))
    elif ModShift in input.modsDown:
      view.plotScaleMs = clamp(view.plotScaleMs *
        pow(1.1, -input.wheel.y.float64).float32, 0.1'f32, 10000'f32)
    else:
      let (first, last) = view.plotRange(session)
      let mouseFraction = clamp(localX.float64 / size.x.float64, 0.0, 1.0)
      let anchor = first + mouseFraction * (last - first)
      view.plotFrames = (1 + clamp((last - first) *
        pow(1.1, -input.wheel.y.float64), 1.0,
        (completed - 1).float64)).float32
      view.movePlot(session,
        anchor + (1 - mouseFraction) * (view.plotFrames.float64 - 1))

  if MouseLeft in input.mousePressed and localX >= 0:
    view.plotPanning = true
    view.plotDragDistance = 0
  if MouseLeft notin input.mouseDown:
    view.plotPanning = false
  if view.plotPanning:
    view.plotDragDistance += abs(input.mouseDelta.x.float64)
    let (first, last) = view.plotRange(session)
    view.movePlot(session, last - input.mouseDelta.x.float64 /
      size.x.float64 * (last - first))

  let (rangeFirst, rangeLast) = view.plotRange(session)
  let firstFrame = int(floor(rangeFirst))
  let lastFrame = min(completed - 1, int(ceil(rangeLast)))
  let count = lastFrame - firstFrame + 1
  let span = rangeLast - rangeFirst
  if localX >= 0 and builder.wasClicked(nodeIndex) and
      view.plotDragDistance <= 3:
    let clicked = clamp(int(rangeFirst +
      localX.float64 / size.x.float64 * span + 0.5), 0, completed - 1)
    view.selectFrame(session, clicked)

  # Series 0 is the frame time; the others are the plotted scopes.
  view.plottedNameIds(session)
  let statCount = min(view.plottedScopes.len + 1, MaxPlotStats)
  view.samples.setLen(statCount)
  for stat in 0 ..< statCount:
    view.samples[stat].setLen(count)
    for index in 0 ..< count:
      let frame = firstFrame + index
      let ns =
        if stat == 0: session.frameDurationNs(frame)
        else: session.scopeTimeNs(frame, view.nameIds[stat - 1])
      view.samples[stat][index] = float32(ns.float64 / NsPerMs)

  let lineColors = [
    rgba(0.95'f32, 0.85'f32, 0.20'f32, 1.0'f32),
    rgba(0.20'f32, 0.85'f32, 0.30'f32, 1.0'f32),
    rgba(0.35'f32, 0.55'f32, 0.95'f32, 1.0'f32),
    rgba(0.90'f32, 0.35'f32, 0.35'f32, 1.0'f32),
  ]
  let fillColors = [
    rgba(0.95'f32, 0.85'f32, 0.20'f32, 0.25'f32),
    rgba(0.20'f32, 0.85'f32, 0.30'f32, 0.25'f32),
    rgba(0.35'f32, 0.55'f32, 0.95'f32, 0.25'f32),
    rgba(0.90'f32, 0.35'f32, 0.35'f32, 0.25'f32),
  ]
  var series = newSeq[PlotSeries](statCount)
  for stat in 0 ..< statCount:
    let label = if stat == 0: "Frame" else: view.plottedScopes[stat - 1]
    series[stat] = PlotSeries(
      fn: samplePlot,
      userData: cast[int](view.samples[stat].addr),
      label: uiString(label),
      lineColor: lineColors[stat mod lineColors.len],
      fillTopColor: fillColors[stat mod fillColors.len],
      fillBottomColor: rgba(0.0'f32, 0.0'f32, 0.0'f32, 0.0'f32),
    )

  # LLVM cannot currently capture a tuple-destructured binding directly.
  let hoverFrameOffset = firstFrame.float32
  let transformHoverX: PlotXTransformFn =
    proc(x: float32): float32 {.closure, gcsafe, raises: [].} =
      x + hoverFrameOffset
  var plotCommands = buildPlotVertices(
    builder,
    builder.absoluteNodePos(nodeIndex),
    size,
    vec2((rangeFirst - firstFrame.float64).float32,
      (rangeLast - firstFrame.float64).float32),
    vec2(0.0'f32, view.plotScaleMs),
    series,
    resolution = clamp(count, 2, max(2, int(size.x))),
    lineThickness = 1.5'f32,
    mousePos = (if localX >= 0: input.mouse else: vec2(-1'f32, -1'f32)),
    transformHoverX = transformHoverX,
  )

  # Overlays use node-local coordinates.
  const overlayCount = 3
  var commands = builder.frame.arena[].allocArray(
    plotCommands.len + overlayCount, UiRenderCommand)
  for index in 0 ..< plotCommands.len:
    commands[index] = plotCommands.data[index]
  let hitchY = size.y - view.hitchMs / max(0.1'f32, view.plotScaleMs) * size.y
  commands[plotCommands.len] = UiRenderCommand(kind: CmdRectFill,
    pos: vec2(0, clamp(hitchY, 0, size.y - 1)),
    size: vec2(if hitchY >= 0: size.x else: 0'f32, 1),
    color: rgba(0.9'f32, 0.35'f32, 0.35'f32, 0.35'f32))
  let selected = view.selectedFrame(session)
  let selectedVisible = selected.float64 >= rangeFirst and
    selected.float64 <= rangeLast
  let selectedX = ((selected.float64 - rangeFirst) / span).float32 * size.x
  commands[plotCommands.len + 1] = UiRenderCommand(kind: CmdRectFill,
    pos: vec2(clamp(selectedX - 1, 0, size.x - 2), 0),
    size: vec2(if selectedVisible: 2'f32 else: 0'f32, size.y),
    color: rgba(1'f32, 1'f32, 1'f32, 0.35'f32))
  var highlightLeft = 0.0
  var highlightRight = 0.0
  if view.flameWidth > 0:
    let (startNs, endNs) = view.flameTimeRange(session)
    highlightLeft = clamp((session.frameCoordinate(startNs) - rangeFirst) /
      span * size.x.float64, 0.0, size.x.float64)
    highlightRight = clamp((session.frameCoordinate(endNs) - rangeFirst) /
      span * size.x.float64, 0.0, size.x.float64)
  commands[plotCommands.len + 2] = UiRenderCommand(kind: CmdRectFill,
    pos: vec2(highlightLeft, 0),
    size: vec2(max(0.0, highlightRight - highlightLeft), size.y),
    color: rgba(0.35'f32, 0.65'f32, 1'f32, 0.15'f32))
  discard builder.customRenderCommands(commands)

proc renderFrameTimes*(builder: var UiBuilder, session: PerfSession,
    view: PerfView) =
  ## Frame-time history with optional per-scope plots.
  prof("renderFrameTimes")
  view.session = session
  let completed = session.completedFrameCount
  builder.label($completed & " frames  |  " & $session.zoneCount &
    " scopes on " & $session.threads.len & " threads  |  Recording time: " &
    formatSeconds((session.currentTimeNs - session.firstTimeNs).float64 /
      1_000_000_000.0))
  builder.layoutHorizontal("perf-plot-scopes"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Plotted scopes:")
    if builder.textField(view.plottedScopesText,
        "comma-separated name prefixes, e.g. update, render"):
      view.plottedScopes = parsePlottedScopes(view.plottedScopesText)
  builder.layoutHorizontal("perf-plot-scale"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Plot scale (ms):")
    discard builder.dragFloat(view.plotScaleMs, defaultPlotScaleMs, 0.1'f32,
      10000'f32, trackWidth = 90)
    builder.label("Frames:")
    discard builder.dragFloat(view.plotFrames, defaultPlotFrames, 2,
      max(2, completed).float32,
      trackWidth = 90)
    if not view.plotFollowsLatest and builder.button("Show latest"):
      view.plotFollowsLatest = true
  builder.label("Click: inspect frame  |  Wheel: zoom frames  |  " &
    "Shift+wheel: plot scale  |  Alt+wheel / drag: scroll frames")
  builder.node("perf-frame-plot"):
    discard builder.fillX().fillY().maskChildren().scrollable()
      .fillBackground().backgroundColor(chartBackground())
      .deferBuild(drawFramePlot, cast[int](view))

proc drawFlameGraph(builder: var UiBuilder, nodeIndex, userData: int)
    {.nimcall, raises: [].} =
  prof("drawFlameGraph")
  let view = cast[PerfView](userData)
  let session = view.session
  let size = builder.chartSize(nodeIndex)
  if size.x <= 0 or size.y <= 0:
    return
  if view.flameWidth != size.x.float64:
    view.flameWidth = size.x.float64
    requestChartRender()
  if session.zoneCount == 0:
    builder.chartTooltip("Waiting for scopes")
    return
  let
    width = size.x.float64
    height = size.y.float64
    previousScale = view.scaleX
    previousScroll = view.scrollX

  # The selected frame's end is anchored near the right edge, like the
  # original profiler anchors the current frame.
  let selected = view.selectedFrame(session)
  let transform = view.flameTransform(session, width)
  let anchorNs = transform.anchorNs
  let xOffset = width - FlameEdgeMargin
  # A fitted view refits when the window is resized until the user zooms or
  # pans, because docked windows settle their size over the first frames.
  if transform.fitting:
    view.scaleX = transform.scale
    view.scrollX = transform.scroll
    view.fitPending = false
    view.fitWidth = width

  template toX(ns: float64): float64 =
    (ns - anchorNs) / NsPerUs * view.scaleX + xOffset +
      view.scrollX
  template toNs(x: float64): float64 =
    anchorNs + (x - xOffset - view.scrollX) / view.scaleX *
      NsPerUs

  # --- interaction (zoom / pan) using the previous frame's node position ---
  let input = builder.frameCtx.input
  let origin = builder.absoluteNodePosPrev(builder.currentNode.id, nodeIndex)
  let mouseX = input.mouse.x.float64 - origin.x.float64
  if builder.previousOutput.scrolledId == builder.currentNode.id:
    if ModAlt in input.modsDown:
      view.scrollX += input.wheel.y.float64 * 20.0
      view.fitWidth = 0
    elif ModShift in input.modsDown:
      view.scrollY -= input.wheel.y.float64 * FlameRowHeight * 2
    else:
      let mouseNs = toNs(mouseX)
      view.scaleX = clamp(view.scaleX * pow(1.1, input.wheel.y.float64),
        MinScaleX, MaxScaleX)
      view.scrollX += mouseX - toX(mouseNs)
      view.fitWidth = 0
  if MouseLeft in input.mousePressed and
      builder.wasHovered(nodeIndex, includeChildren = true):
    view.panning = true
  if MouseLeft notin input.mouseDown:
    view.panning = false
  if view.panning:
    if input.mouseDelta.x != 0:
      view.fitWidth = 0
    view.scrollX += input.mouseDelta.x.float64
    view.scrollY -= input.mouseDelta.y.float64

  var contentHeight = 0.0
  var threadOrder = newSeq[tuple[id: uint64, index: int]](0)
  for threadIndex in 0 ..< session.threads.len:
    let thread = session.threads[threadIndex].addr
    threadOrder.add (thread.id, threadIndex)
    contentHeight += FlameLaneHeader +
      max(1, thread[].maxDepth).float64 * FlameRowHeight + FlameLaneGap
  threadOrder.sort(proc(a, b: tuple[id: uint64, index: int]): int =
    cmp(a.id, b.id))
  view.scrollY = clamp(view.scrollY, 0, max(0.0, contentHeight - height))

  let viewStartNs = uint64(max(0.0, toNs(0)))
  let viewEndNs = uint64(max(0.0, toNs(width)))
  if view.scaleX != previousScale or view.scrollX != previousScroll:
    requestChartRender()

  # --- gather visible zones --------------------------------------------------
  var rects = newSeq[FlameRect](0)
  var lanes = newSeq[tuple[y: float64, threadId: uint64]](0)
  var laneY = -view.scrollY
  block gather:
    for entry in threadOrder:
      let thread = session.threads[entry.index].addr
      lanes.add (laneY, thread.id)
      let rowsTop = laneY + FlameLaneHeader
      laneY = rowsTop + max(1, thread[].maxDepth).float64 * FlameRowHeight +
        FlameLaneGap
      for depth in 0 ..< thread[].maxDepth:
        let y = rowsTop + depth.float64 * FlameRowHeight
        if y >= height:
          break
        if y + FlameRowHeight <= 0:
          continue
        template zones: untyped = thread.depths[depth]
        var index = zones.firstZoneEndingAfter(viewStartNs)
        while index < zones.len:
          let zone = zones[index]
          if zone.startNs > viewEndNs:
            break
          let x1 = toX(zone.startNs.float64)
          let x2 = toX(zone.endNs.float64)
          if x2 - x1 >= MinZoneWidth:
            rects.add FlameRect(x1: x1, x2: x2, y: y, depth: depth,
              nameId: zone.nameId, startNs: zone.startNs,
              durationNs: zone.endNs - zone.startNs, threadId: thread.id)
            inc index
          else:
            # Merge this and the following tiny zones into one block, so
            # each pixel column needs at most one rectangle.
            let skipNs = uint64(max(0.0, toNs(x1 + MinZoneWidth)))
            let next = index + 1 + zones.toOpenArray(index + 1,
              zones.high).firstZoneEndingAfter(skipNs)
            let lastX = toX(zones[next - 1].endNs.float64)
            rects.add FlameRect(x1: x1, x2: max(x1 + 1, lastX), y: y,
              depth: depth, merged: true)
            index = next
          if rects.len >= MaxFlameRects:
            break gather

  # --- emit custom render commands -------------------------------------------
  var frameLines = newSeq[float64](0)
  if session.frames.len > 0:
    var frame = max(0, session.frameIndexAt(viewStartNs))
    while frame < session.frames.len and
        session.frames[frame].startNs <= viewEndNs and
        frameLines.len < int(width):
      frameLines.add toX(session.frames[frame].startNs.float64)
      inc frame
  let strokeColor = builder.themeStyle(UiStyleIndexStage)[].borderColor
  var commands = builder.frame.arena[].allocEmptyArray(
    1 + frameLines.len + rects.len * 2, UiRenderCommand)
  template emit(command: UiRenderCommand) =
    commands.add command
  if selected >= 0:
    let x1 = clamp(toX(session.frames[selected].startNs.float64), 0,
      width)
    let x2 = clamp(toX(session.frameEndNs(selected).float64), 0, width)
    emit UiRenderCommand(kind: CmdRectFill, pos: vec2(x1, 0),
      size: vec2(x2 - x1, size.y),
      color: rgba(1'f32, 1'f32, 1'f32, 0.05'f32))
  for x in frameLines:
    if x >= 0 and x <= width:
      emit UiRenderCommand(kind: CmdRectFill, pos: vec2(x, 0),
        size: vec2(1, size.y),
        color: rgba(1'f32, 1'f32, 1'f32, 0.15'f32))
  for rect in rects:
    let x1 = max(-1.0, rect.x1)
    let x2 = min(width + 1, rect.x2)
    if x2 <= x1:
      continue
    let color = hsvToRgba(rect.depth.float32 * 0.1'f32, 0.8'f32,
      if rect.merged: 0.45'f32 else: 0.8'f32)
    emit UiRenderCommand(kind: CmdRectFill, pos: vec2(x1, rect.y),
      size: vec2(x2 - x1, FlameRowHeight), color: color)
    if not rect.merged:
      emit UiRenderCommand(kind: CmdRectStroke, pos: vec2(x1, rect.y),
        size: vec2(x2 - x1, FlameRowHeight), color: strokeColor,
        thickness: 1)
  discard builder.customRenderCommands(commands)

  # --- thread headers and labels for zones wide enough to fit one -----------
  for lane in lanes:
    if lane.y + FlameLaneHeader <= 0 or lane.y >= height:
      continue
    builder.node:
      discard builder.anchors(0, 0, 0, 0)
        .offsets(4, float32(lane.y + 1), size.x,
          float32(lane.y + FlameLaneHeader))
        .finishAnchors().noHover()
      discard builder.fontSize(12).text(session.threadName(lane.threadId))

  let tooltipStyle = builder.themeStyle(UiStyleIndexTooltip)
  for rect in rects:
    let left = max(0.0, rect.x1)
    let right = min(width, rect.x2)
    if rect.merged or right - left <= MinLabelWidth:
      continue
    let name = session.scopeName(rect.nameId)
    builder.node:
      discard builder.anchors(0, 0, 0, 0)
        .offsets(float32(left + 2), float32(rect.y + 2), float32(right - 2),
          float32(rect.y + FlameRowHeight - 2))
        .finishAnchors()
      discard builder.noChildHover().maskChildren()
      discard builder.textColor(rgba(0.0'f32, 0.0'f32, 0.0'f32, 1.0'f32))
        .fontSize(12).padding(1)
      discard builder.text(name)
      if builder.wasRightClicked(builder.currentNode):
        view.togglePlottedScope(name)
      if builder.wasHovered(builder.currentNode):
        let frame = session.frameIndexAt(rect.startNs)
        builder.tooltip:
          discard builder.fit().padding(4)
          discard builder.backgroundColor(tooltipStyle[].fillColor)
            .borderWidth(1).borderColor(tooltipStyle[].borderColor)
          builder.label(name & "  " & formatMs(rect.durationNs) &
            "\n" & session.threadName(rect.threadId) & ", depth " &
            $rect.depth &
            (if frame >= 0: ", frame " & $frame else: "") &
            "\nStarts at " & formatMs(rect.startNs - session.firstTimeNs) &
            "\nRight-click to toggle it in the frame-time plot")

proc renderFlameGraph*(builder: var UiBuilder, session: PerfSession,
    view: PerfView) =
  ## Scopes of all threads on a shared time axis around the selected frame.
  prof("renderFlameGraph")
  view.session = session
  let completed = session.completedFrameCount
  let selected = view.selectedFrame(session)
  builder.layoutHorizontal("flame-frame-controls"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Frame")
    var frameValue = max(0, selected).float32
    if builder.dragFloat(frameValue, 0, 0, max(1, completed - 1).float32,
        trackWidth = 90):
      view.followLatest = false
      view.selectedFrameValue = frameValue
      view.revealInPlot(session, view.selectedFrame(session))
    if builder.checkbox("Follow latest", view.followLatest):
      view.fitPending = true
    if builder.button("Fit frame"):
      view.fitPending = true
    builder.label(if selected >= 0:
      "Frame " & $selected & " of " & $completed & ": " &
        formatMs(session.frameDurationNs(selected))
    else: "No complete frames")
  builder.layoutHorizontal("flame-hitch-controls"):
    discard builder.fillX().fitY().gap(6).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    builder.label("Hitch (ms)")
    discard builder.dragFloat(view.hitchMs, defaultHitchMs, 0.1'f32,
      1000'f32, trackWidth = 90)
    if builder.button("Previous hitch"):
      let frame = view.findHitch(session, max(0, selected), -1)
      if frame >= 0:
        view.selectFrame(session, frame)
    if builder.button("Next hitch"):
      let frame = view.findHitch(session, selected, 1)
      if frame >= 0:
        view.selectFrame(session, frame)
  builder.label("Wheel: zoom  |  Drag or Alt+wheel: pan  |  Shift+wheel: " &
    "scroll threads  |  Right-click a scope to plot it")
  builder.node("perf-flame-graph"):
    discard builder.fillX().fillY().maskChildren().scrollable()
      .fillBackground()
      .backgroundColor(builder.themeStyle(UiStyleIndexStage)[].fillColor)
      .deferBuild(drawFlameGraph, cast[int](view))

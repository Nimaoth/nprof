import std/unittest
import nuigi
import nuigi/core/vecmath
import memory_profiler/[charts, perf_charts, perf_event_source, perf_session]

proc measureText(text: openArray[char], fontId: int16, fontSize: float32,
    maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement {.gcsafe,
    raises: [].} =
  UiTextArrangement(fontSize: fontSize,
    size: vec2(text.len.float32 * 6, 16))

proc testSession(startNs = 1_000_000'u64,
    anchorNs = 1_000_000_000_000'u64): PerfSession =
  result = newPerfSession("precision")
  discard result.ingest(PerfEventBatch(state: pssRecording, events: @[
    PerfEvent(kind: pfkDefineName, nameId: 1, text: "scope"),
    PerfEvent(kind: pfkFrame, timestampNs: 0),
    PerfEvent(kind: pfkBegin, timestampNs: startNs, threadId: 1, nameId: 1),
    PerfEvent(kind: pfkEnd, timestampNs: startNs + 20_000, threadId: 1),
    PerfEvent(kind: pfkFrame, timestampNs: anchorNs)]))

proc render(builder: var UiBuilder, session: PerfSession, view: PerfView,
    input = UiInputSnapshot(), depth = 0): seq[UiRenderCommand] =
  discard builder.beginUiFrame(800, 400, input)
  builder.layoutVertical("test"):
    discard builder.size(800, 400)
    builder.renderFlameGraph(session, view)
  builder.endUiFrame()
  let zoneColor = hsvToRgba(depth.float32 * 0.1'f32, 0.8, 0.8)
  for command in builder.frameOutput.commands:
    if command.kind == CmdRectFill and command.color == zoneColor:
      result.add command

proc prepare(builder: var UiBuilder, session: PerfSession,
    view: PerfView) =
  for frame in 0 ..< 3:
    discard builder.render(session, view)
  view.scaleX = 1.0
  # Position the scope 100 pixels from the left despite its distance to the anchor.
  let startNs = session.threads[0].depths[0][0].startNs
  view.scrollX = (session.frameEndNs(0).float64 - startNs.float64) / 1000 -
    (800 - 25) + 100

const
  selectedColor = rgba(1'f32, 1'f32, 1'f32, 0.35'f32)
  hitchColor = rgba(0.9'f32, 0.35'f32, 0.35'f32, 0.35'f32)
  highlightColor = rgba(0.35'f32, 0.65'f32, 1'f32, 0.15'f32)

proc historySession(count = 100): PerfSession =
  result = newPerfSession("history")
  var events = newSeq[PerfEvent](0)
  for frame in 0 .. count:
    events.add PerfEvent(kind: pfkFrame,
      timestampNs: frame.uint64 * 1_000_000)
  events.add PerfEvent(kind: pfkBegin, timestampNs: 10_000,
    threadId: 1, nameId: 1)
  events.add PerfEvent(kind: pfkEnd, timestampNs: 20_000, threadId: 1)
  discard result.ingest(PerfEventBatch(state: pssRecording, events: events))

proc renderPlot(builder: var UiBuilder, session: PerfSession, view: PerfView,
    input = UiInputSnapshot()): seq[UiRenderCommand] =
  discard builder.beginUiFrame(800, 400, input)
  builder.layoutVertical("test-plot"):
    discard builder.size(800, 400)
    builder.renderFrameTimes(session, view)
  builder.endUiFrame()
  for command in builder.frameOutput.commands:
    if command.kind == CmdRectFill and command.color in
        [selectedColor, hitchColor, highlightColor]:
      result.add command

proc overlay(commands: seq[UiRenderCommand], color: UiColor): UiRenderCommand =
  for command in commands:
    if command.color == color:
      return command

proc plotMouse(commands: seq[UiRenderCommand], fraction = 0.5'f32): Vec2 =
  let hitch = commands.overlay(hitchColor)
  let selected = commands.overlay(selectedColor)
  vec2(hitch.pos.x + hitch.size.x * fraction, selected.pos.y + 10)

proc preparePlot(builder: var UiBuilder, session: PerfSession, view: PerfView):
    seq[UiRenderCommand] =
  for frame in 0 ..< 3:
    result = builder.renderPlot(session, view)

suite "frame plot navigation":
  test "horizontal wheel zoom anchors the frame under the mouse":
    var builder = newBuilder(measureText)
    let session = historySession()
    let view = newPerfView()
    view.plotFrames = 41
    view.followLatest = false
    view.selectedFrameValue = 79
    let initial = builder.preparePlot(session, view)
    let mouse = initial.plotMouse()
    let scale = view.plotScaleMs
    let zoomed = builder.renderPlot(session, view,
      UiInputSnapshot(mouse: mouse, wheel: vec2(0, 1)))
    check abs(view.plotFrames.float64 - (1 + 40 / 1.1)) < 0.001
    check view.plotScaleMs == scale
    check abs(zoomed.overlay(selectedColor).pos.x -
      initial.overlay(selectedColor).pos.x) < 0.001

  test "zooming out includes the full history beyond the old frame limit":
    var builder = newBuilder(measureText)
    let session = historySession(10_000)
    let view = newPerfView()
    let initial = builder.preparePlot(session, view)
    let mouse = initial.plotMouse()
    discard builder.renderPlot(session, view,
      UiInputSnapshot(mouse: mouse, wheel: vec2(0, -100)))
    check view.plotFrames == 10_000
    check view.plotFollowsLatest
    view.followLatest = false
    view.selectedFrameValue = 0
    let full = builder.renderPlot(session, view)
    require full.overlay(selectedColor).size.x == 2
    check full.overlay(selectedColor).pos.x == full.overlay(hitchColor).pos.x

  test "alt panning clamps at the left edge without shrinking the span":
    var builder = newBuilder(measureText)
    let session = historySession()
    let view = newPerfView()
    view.plotFrames = 21
    let initial = builder.preparePlot(session, view)
    let mouse = initial.plotMouse()
    let scale = view.plotScaleMs
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      wheel: vec2(0, 10_000), modsDown: {ModAlt}))
    check view.plotLastFrame == 20
    check view.plotFrames == 21
    check view.plotScaleMs == scale
    view.followLatest = false
    view.selectedFrameValue = 10
    let left = builder.renderPlot(session, view)
    let hitch = left.overlay(hitchColor)
    check abs(left.overlay(selectedColor).pos.x -
      (hitch.pos.x + hitch.size.x / 2 - 1)) < 0.001
    discard builder.renderPlot(session, view, UiInputSnapshot(
      mouse: left.plotMouse(), wheel: vec2(0, -10_000), modsDown: {ModAlt}))
    check view.plotFollowsLatest
    check view.plotFrames == 21

  test "shift wheel changes only the vertical scale":
    var builder = newBuilder(measureText)
    let session = historySession()
    let view = newPerfView()
    view.plotFrames = 21
    let initial = builder.preparePlot(session, view)
    let scale = view.plotScaleMs
    discard builder.renderPlot(session, view, UiInputSnapshot(
      mouse: initial.plotMouse(), wheel: vec2(0, 1), modsDown: {ModShift}))
    check abs(view.plotScaleMs.float64 - scale.float64 / 1.1) < 0.001
    check view.plotFrames == 21
    check view.plotFollowsLatest

  test "horizontal dragging pans fractionally and does not select a frame":
    var builder = newBuilder(measureText)
    let session = historySession()
    let view = newPerfView()
    view.plotFrames = 21
    let initial = builder.preparePlot(session, view)
    let mouse = initial.plotMouse()
    let width = initial.overlay(hitchColor).size.x.float64
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      mouseDown: {MouseLeft}, mouseDelta: vec2(10.25, 0)))
    check abs(view.plotLastFrame - (99 - 10.25 / width * 20)) < 0.001
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    discard builder.renderPlot(session, view)
    check view.followLatest
    check view.plotFrames == 21

  test "clicking still selects the frame under the mouse":
    var builder = newBuilder(measureText)
    let session = historySession()
    let view = newPerfView()
    view.plotFrames = 21
    let initial = builder.preparePlot(session, view)
    let mouse = initial.plotMouse()
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
    discard builder.renderPlot(session, view, UiInputSnapshot(mouse: mouse,
      mouseReleased: {MouseLeft}))
    discard builder.renderPlot(session, view)
    check not view.followLatest
    check view.selectedFrameValue == 89

suite "flame graph plot highlight":
  test "the highlight interpolates frame times and follows flame zoom and pan":
    var builder = newBuilder(measureText)
    var plotBuilder = newBuilder(measureText)
    let session = historySession(10)
    let view = newPerfView()
    view.followLatest = false
    view.selectedFrameValue = 4
    discard builder.render(session, view)
    discard builder.render(session, view)
    discard builder.render(session, view)
    view.scaleX = 0.4
    view.scrollX = 25
    # With an 800px flame graph this displays 3ms .. 5ms (frames 3 .. 5).
    let initial = plotBuilder.preparePlot(session, view)
    let hitch = initial.overlay(hitchColor)
    let highlight = initial.overlay(highlightColor)
    require highlight.size.x > 0
    check abs(highlight.pos.x - (hitch.pos.x + hitch.size.x * 3 / 9)) < 0.001
    check abs(highlight.size.x - hitch.size.x * 2 / 9) < 0.001

    view.scrollX += 100
    let panned = plotBuilder.renderPlot(session, view).overlay(highlightColor)
    check abs(panned.pos.x - (highlight.pos.x - hitch.size.x * 0.25 / 9)) < 0.001
    check abs(panned.size.x - highlight.size.x) < 0.001
    view.scaleX *= 2
    let zoomed = plotBuilder.renderPlot(session, view).overlay(highlightColor)
    check abs(zoomed.size.x - highlight.size.x / 2) < 0.001

  test "the highlight handles unequal frame durations and clips to the plot":
    var builder = newBuilder(measureText)
    var plotBuilder = newBuilder(measureText)
    let session = historySession(4)
    session.frames[2].startNs = 3_000_000
    session.frames[3].startNs = 6_000_000
    session.frames[4].startNs = 10_000_000
    let view = newPerfView()
    view.followLatest = false
    view.selectedFrameValue = 1
    for frame in 0 ..< 3:
      discard builder.render(session, view)
    view.scaleX = 0.2
    view.scrollX = -275
    # Display 0.5ms .. 4.5ms: frame coordinates 0.5 .. 2.5.
    let initial = plotBuilder.preparePlot(session, view)
    let hitch = initial.overlay(hitchColor)
    let highlight = initial.overlay(highlightColor)
    require highlight.size.x > 0
    check abs(highlight.pos.x - (hitch.pos.x + hitch.size.x * 0.5 / 3)) < 0.001
    check abs(highlight.size.x - hitch.size.x * 2 / 3) < 0.001
    view.scaleX = 0.01
    let clipped = plotBuilder.renderPlot(session, view).overlay(highlightColor)
    check clipped.pos.x == hitch.pos.x
    check clipped.size.x == hitch.size.x
    view.scrollX = 1_000_000
    let outside = plotBuilder.renderPlot(session, view).overlay(highlightColor)
    check outside.size.x == 0

  test "flame interaction requests another render for the plot overlay":
    var builder = newBuilder(measureText)
    let session = testSession()
    let view = newPerfView()
    builder.prepare(session, view)
    let initial = builder.render(session, view)
    require initial.len == 1
    discard takeChartNeedsRender()
    discard builder.render(session, view, UiInputSnapshot(
      mouse: initial[0].pos + vec2(5, 5), wheel: vec2(0, 1)))
    check takeChartNeedsRender()

suite "flame graph thread ordering":
  test "lanes use numeric thread IDs and reorder when a live thread arrives":
    var builder = newBuilder(measureText)
    let session = newPerfSession("thread-order")
    discard session.ingest(PerfEventBatch(state: pssRecording, events: @[
      PerfEvent(kind: pfkFrame, timestampNs: 0),
      PerfEvent(kind: pfkBegin, timestampNs: 1_000_000, threadId: 10, nameId: 1),
      PerfEvent(kind: pfkEnd, timestampNs: 1_100_000, threadId: 10),
      PerfEvent(kind: pfkBegin, timestampNs: 1_000_000, threadId: 2, nameId: 1),
      PerfEvent(kind: pfkEnd, timestampNs: 1_020_000, threadId: 2),
      PerfEvent(kind: pfkFrame, timestampNs: 2_000_000)]))
    let view = newPerfView()
    builder.prepare(session, view)
    let initial = builder.render(session, view)
    require initial.len == 2
    check initial[0].size.x == 20
    check initial[1].size.x == 100
    check initial[0].pos.y < initial[1].pos.y

    discard session.ingest(PerfEventBatch(state: pssRecording, events: @[
      PerfEvent(kind: pfkBegin, timestampNs: 1_000_000, threadId: 1, nameId: 1),
      PerfEvent(kind: pfkEnd, timestampNs: 1_010_000, threadId: 1)]))
    let zones = builder.render(session, view)
    require zones.len == 3
    check zones[0].size.x == 10
    check zones[1].size.x == 20
    check zones[2].size.x == 100
    check zones[0].pos.y == initial[0].pos.y
    check zones[0].pos.y < zones[1].pos.y
    check zones[1].pos.y < zones[2].pos.y
    check session.threads[0].id == 10
    check session.threads[1].id == 2
    check session.threads[2].id == 1

suite "flame graph precision":
  test "alt wheel pans horizontally and shift wheel scrolls vertically":
    var builder = newBuilder(measureText)
    let session = testSession()
    let view = newPerfView()
    builder.prepare(session, view)
    let zone = session.threads[0].depths[0][0]
    session.threads[0].depths.setLen(100)
    session.threads[0].depths[0] = @[zone]
    let initial = builder.render(session, view)
    require initial.len == 1
    let mouse = initial[0].pos + vec2(5, 5)
    let scrollX = view.scrollX
    discard builder.render(session, view, UiInputSnapshot(mouse: mouse,
      wheel: vec2(0, 1), modsDown: {ModAlt}))
    check view.scrollX == scrollX + 20
    check view.scaleX == 1
    check view.scrollY == 0
    discard builder.render(session, view, UiInputSnapshot(mouse: mouse,
      wheel: vec2(0, -1), modsDown: {ModShift}))
    check view.scrollY == FlameRowHeight * 2
    check view.scrollX == scrollX + 20
    check view.scaleX == 1

  test "normal and large positive and negative offsets preserve subpixel geometry":
    for times in [(1_000_000'u64, 2_000_000'u64),
        (1_000_000'u64, 1_000_000_000_000'u64),
        (1_000_000_000_000'u64, 1_000_000'u64)]:
      var builder = newBuilder(measureText)
      let session = testSession(times[0], times[1])
      let view = newPerfView()
      builder.prepare(session, view)
      for step in 0 .. 4:
        let zones = builder.render(session, view)
        require zones.len == 1
        check abs(zones[0].pos.x.float64 - (100.0 + step.float64 * 0.25)) < 0.001
        check abs(zones[0].size.x - 20) < 0.001
        view.scrollX += 0.25

  test "large vertical offsets preserve subpixel row positions":
    var builder = newBuilder(measureText)
    let session = testSession()
    let view = newPerfView()
    builder.prepare(session, view)
    const depth = 1_000_000
    let zone = session.threads[0].depths[0][0]
    session.threads[0].depths = newSeq[seq[PerfZone]](depth + 50)
    session.threads[0].depths[depth] = @[zone]
    view.scrollY = depth.float64 * FlameRowHeight + 18 - 100
    let initial = builder.render(session, view, depth = depth)
    require initial.len == 1
    for step in 1 .. 4:
      view.scrollY += 0.25
      let zones = builder.render(session, view, depth = depth)
      require zones.len == 1
      check abs(zones[0].pos.y.float64 -
        (initial[0].pos.y.float64 - step.float64 * 0.25)) < 0.001
      check zones[0].size.y == FlameRowHeight

  test "dragging at a large offset preserves fractional input":
    var builder = newBuilder(measureText)
    let session = testSession()
    let view = newPerfView()
    builder.prepare(session, view)
    let initial = builder.render(session, view)
    require initial.len == 1
    let mouse = initial[0].pos + vec2(5, 5)
    let zones = builder.render(session, view, UiInputSnapshot(
      mouse: mouse, mousePressed: {MouseLeft}, mouseDown: {MouseLeft},
      mouseDelta: vec2(0.25, 0)))
    require zones.len == 1
    check abs(zones[0].pos.x - 100.25) < 0.001
    check abs(zones[0].size.x - 20) < 0.001

  test "wheel zoom preserves the time under the mouse at a large offset":
    var builder = newBuilder(measureText)
    let session = testSession()
    let view = newPerfView()
    builder.prepare(session, view)
    let initial = builder.render(session, view)
    require initial.len == 1
    let mouse = initial[0].pos + vec2(5, 5)
    let zones = builder.render(session, view, UiInputSnapshot(
      mouse: mouse, wheel: vec2(0, 1)))
    require zones.len == 1
    check abs(view.scaleX - 1.1) < 1e-12
    check abs(zones[0].pos.x - 99.5) < 0.001
    check abs(zones[0].size.x - 22) < 0.001

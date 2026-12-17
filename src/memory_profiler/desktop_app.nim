import std/[os, strutils, dirs]
import nuigi
import nuigi/sdl3_app
when not defined(nimony):
  import nuigi/debug/profiler_ui
import nuigi/widgets
import nuigi/widgets/windows
import nuigi/layout/flex
import memory_profiler/[charts, chrome_trace_event_source,
  event_file_format, event_source, file_event_source, formatting,
  perf_charts, perf_event_source, perf_file_event_source, perf_file_format,
  perf_session, profile_session, profiling, session_discovery, app_icon]
when defined(emscripten):
  import memory_profiler/demo_data

include nuigi/util/compat2

const
  rescanIntervalSeconds = 1.0
  sidebarFooterHeight = 96'f32
  sessionsWindow = "Profile sessions"
  sessionWindow = "Session"
  memoryWindow = "Memory overview"
  tagsWindow = "Allocation tags"
  stacksWindow = "Allocation sites"
  growthWindow = "Growing allocation sites"
  frameTimesWindow = "Frame times"
  flameGraphWindow = "Flame graph"

type
  LoadedSession = object
    id: int
    path: string
    case kind: RecordingKind
    of rkMemory:
      session: ProfileSession
      view: SessionView
    of rkPerformance:
      perf: PerfSession
      perfView: PerfView

  AppState = object
    sessionsDirs: seq[string]
    discovered: seq[DiscoveredSession]
    loaded: seq[LoadedSession]
    selectedSessionId: int
    nextSessionId: int
    rescanElapsed: float64
    dropMessage: string

var
  app: Sdl3App
  appState: AppState

proc sourceStateLabel(state: ProfileSourceState): string =
  case state
  of pssUnconfigured: "Not configured"
  of pssLoading: "Loading"
  of pssRecording: "Recording"
  of pssComplete: "Complete"
  of pssError: "Error"

proc name(loaded: LoadedSession): string =
  case loaded.kind
  of rkMemory: loaded.session.name
  of rkPerformance: loaded.perf.name

proc sourceState(loaded: LoadedSession): ProfileSourceState =
  case loaded.kind
  of rkMemory: loaded.session.sourceState
  of rkPerformance: loaded.perf.sourceState

proc sourceDetail(loaded: LoadedSession): string =
  case loaded.kind
  of rkMemory: loaded.session.sourceDetail
  of rkPerformance: loaded.perf.sourceDetail

proc sourceTypeName(loaded: LoadedSession): string =
  case loaded.kind
  of rkMemory: loaded.session.source.sourceTypeName()
  of rkPerformance: loaded.perf.source.sourceTypeName()

proc closeSource(loaded: LoadedSession) =
  case loaded.kind
  of rkMemory: loaded.session.source.close()
  of rkPerformance: loaded.perf.source.close()

proc update(loaded: LoadedSession): bool =
  ## Polls the session's source and applies the new events.
  case loaded.kind
  of rkMemory: loaded.session.ingest(loaded.session.source.poll())
  of rkPerformance: loaded.perf.ingest(loaded.perf.source.poll())

proc defaultDockLayout(): DockLayout =
  ## Session list on the left and the selected session's header on top.
  ## Below it are the memory panels in a grid and the performance panels in
  ## a column; only the set matching the selected session is shown, and the
  ## hidden set takes no space.
  result = initDockLayout()
  result.dockWindow(sessionWindow)
  result.dockWindow(sessionsWindow, "", DockLeft, 0.24'f32)
  result.dockWindow(memoryWindow, sessionWindow, DockBottom, 0.86'f32)
  result.dockWindow(frameTimesWindow, memoryWindow, DockLeft, 0.5'f32)
  result.dockWindow(flameGraphWindow, frameTimesWindow, DockBottom, 0.62'f32)
  result.dockWindow(stacksWindow, memoryWindow, DockBottom, 0.44'f32)
  result.dockWindow(tagsWindow, memoryWindow, DockRight, 0.38'f32)
  result.dockWindow(growthWindow, stacksWindow, DockRight, 0.38'f32)

proc renderMemoryOverview(builder: var UiBuilder, session: ProfileSession) =
  prof("renderMemoryOverview")
  if builder.button("Set memory baseline"):
    session.setBaseline()
  builder.label("Live allocations: " & $session.allocations.len &
    "  |  Events: " & $session.totalEvents &
    "  |  Recording time: " &
    formatSeconds(session.currentTimeUs.float64 / 1_000_000.0))
  builder.label("Bars show the change from the baseline: red above, " &
    "blue below.")
  builder.renderSeriesChart(session, Series(kind: skEventRate), 50,
    "events-chart")
  builder.renderSeriesChart(session, Series(kind: skTotal), 100,
    "total-chart")
  builder.renderSeriesChart(session, Series(kind: skUntagged), 50,
    "untagged-chart")

proc renderTagHistory(builder: var UiBuilder, session: ProfileSession) =
  prof("renderTagHistory")
  let series = session.tagSeries()
  if series.len == 0:
    builder.label("No tags have been defined by this recording.")
  else:
    builder.label("Multi-tag allocations count toward each of their tags.")
  for entry in series:
    builder.renderSeriesChart(session, entry, 50,
      "tag-chart-" & $session.tagIds[entry.tagSlot])

template panelWindow(builder: var UiBuilder, title: string, body: untyped) =
  builder.window(title, 320, 120, 640, 420):
    builder.scrollBox():
      # Resolve fill widths top-down before deferred charts read their size;
      # deferred work runs in registration order.
      discard builder.fill().deferPostProcess()
      builder.layoutVertical(title & "-content"):
        discard builder.fillX().fitY().padding(10).gap(8).deferPostProcess()
        body

template chartWindow(builder: var UiBuilder, title: string, body: untyped) =
  ## A panel whose last child fills the remaining height instead of
  ## scrolling.
  builder.window(title, 320, 120, 640, 420):
    builder.layoutVertical(title & "-content"):
      discard builder.fill().padding(10).gap(8).deferPostProcess()
      body

proc renderSessionPanels(builder: var UiBuilder, loaded: LoadedSession) =
  prof("renderSessionPanels")
  if loaded.kind == rkPerformance:
    builder.chartWindow(frameTimesWindow):
      builder.renderFrameTimes(loaded.perf, loaded.perfView)
    builder.chartWindow(flameGraphWindow):
      builder.renderFlameGraph(loaded.perf, loaded.perfView)
    return

  let session = loaded.session
  builder.panelWindow(memoryWindow):
    builder.renderMemoryOverview(session)
  builder.panelWindow(tagsWindow):
    builder.renderTagHistory(session)
  builder.panelWindow(stacksWindow):
    builder.renderStackChart(session, loaded.view)
  builder.panelWindow(growthWindow):
    builder.label("Potential leaks: allocation sites whose live bytes " &
      "keep growing.")
    builder.renderGrowingStacks(session, loaded.view)

proc loadedIndex(state: AppState, path: string): int =
  for index, loaded in state.loaded:
    if loaded.path == path:
      return index
  -1

proc selectedIndex(state: AppState): int =
  for index, loaded in state.loaded:
    if loaded.id == state.selectedSessionId:
      return index
  -1

proc openSession(state: var AppState, entry: DiscoveredSession) =
  let existing = state.loadedIndex(entry.path)
  if existing >= 0:
    state.selectedSessionId = state.loaded[existing].id
    return
  inc state.nextSessionId
  let id = state.nextSessionId
  case entry.kind
  of rkMemory:
    let source = newFileEventSource(entry.path)
    state.loaded.add LoadedSession(id: id, path: entry.path, kind: rkMemory,
      session: newProfileSession(entry.name, source),
      view: newSessionView())
  of rkPerformance:
    var source: PerfEventSource
    if entry.format == rfChromeTrace:
      source = newChromeTraceEventSource(entry.path)
    else:
      source = newPerfFileEventSource(entry.path)
    state.loaded.add LoadedSession(id: id, path: entry.path,
      kind: rkPerformance,
      perf: newPerfSession(entry.name, source),
      perfView: newPerfView())
  state.selectedSessionId = id

proc rescan(state: var AppState): bool =
  prof("rescanSessions")
  let found = discoverSessions(state.sessionsDirs)
  result = found != state.discovered
  state.discovered = found

proc openDroppedFiles(state: var AppState, files: openArray[string]) =
  ## Adds dropped directories and opens dropped recording files.
  var ignored: seq[string] = @[]
  var addedDirectory = false
  for file in files:
    var path = file
    try:
      path = absolutePath(file).normalizedPath()
    except:
      debugLog("Cannot normalize dropped file path: " & file)
    if dirExists(path):
      addedDirectory = state.sessionsDirs.addSessionDirectory(path) or
        addedDirectory
      continue
    var opened = false
    let discoveredCount = state.discovered.len
    for index in 0 ..< discoveredCount:
      let entry {.cursor.} = state.discovered[index]
      var matches = false
      try:
        matches = sameFile(entry.path, path)
      except:
        debugLog("Cannot compare recording paths: " & entry.path & " and " & path)
      if matches:
        state.openSession(entry)
        opened = true
        break
    if opened:
      continue
    var entry = default(DiscoveredSession)
    if path.discoverSession(entry):
      state.openSession(entry)
    else:
      ignored.add path.extractFilename()
  if addedDirectory:
    discard state.rescan()
    state.rescanElapsed = 0
  state.dropMessage =
    if ignored.len == 0: ""
    else: "Not a " & eventFileExtension & ", " & perfFileExtension &
      ", or Chrome trace recording: " & ignored.join(", ")

proc acceptFileDrop(ui: var UiBuilder, state: var AppState) =
  ## Accepts files dragged from the OS anywhere over the windows.
  if not ui.isExternalDrag():
    return
  ui.withParent(ui.windows):
    if ui.beginDrop():
      let external = ui.externalDragData()
      if external == nil:
        discard ui.endDrop(false)
      elif ui.endDrop(true) and external.files.len > 0:
        state.openDroppedFiles(external.files)

proc unloadSession(state: var AppState, index: int) =
  state.loaded[index].closeSource()
  state.loaded.delete(index)
  if state.loaded.len > 0:
    state.selectedSessionId = state.loaded[min(index, state.loaded.len - 1)].id
  else:
    state.selectedSessionId = 0

proc renderSessionList(ui: var UiBuilder, state: var AppState) =
  prof("renderSessionList")
  ui.layoutHorizontal("sessions-list-header"):
    discard ui.fillX().fitY().gap(8).flexLayout()
      .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    ui.label("PROFILE SESSIONS")
    if ui.button("Refresh"):
      discard state.rescan()
      state.rescanElapsed = 0
  for directory in state.sessionsDirs:
    ui.label(directory)
  if state.dropMessage.len > 0:
    ui.label(state.dropMessage)
  if state.discovered.len == 0:
    ui.label("No " & eventFileExtension & " or " & perfFileExtension &
      " files found.")

  var listed: seq[string] = @[]
  let discoveredCount = state.discovered.len
  for discoveredIndex in 0 ..< discoveredCount:
    let entry {.cursor.} = state.discovered[discoveredIndex]
    listed.add entry.path
    let index = state.loadedIndex(entry.path)
    let selected = index >= 0 and
      state.loaded[index].id == state.selectedSessionId
    let marker = if selected: "> " elif index >= 0: "* " else: "  "
    if ui.button(marker & entry.name):
      state.openSession(entry)
    ui.label("    " & $entry.kind & "  |  " &
      (if entry.complete: "Complete" else: "Recording") & "  |  " &
      formatBytes(int(entry.size)))
    if state.sessionsDirs.len > 1:
      ui.label("    " & entry.path.parentDir)

  # Dropped recordings from other directories, and loaded sessions whose file
  # disappeared, stay available until unloaded.
  for loaded in state.loaded:
    if loaded.path notin listed:
      let marker = if loaded.id == state.selectedSessionId: "> " else: "* "
      let suffix = if fileExists(loaded.path): "" else: " (missing)"
      if ui.button(marker & loaded.name & suffix):
        state.selectedSessionId = loaded.id

proc renderUi(app: var Sdl3App, state: var AppState) =
  prof("memoryProfiler.renderUi")
  template ui: untyped = app.ui

  beginChartFrame()
  # Before the windows, so in-app drop targets built later decide their own
  # drops.
  ui.acceptFileDrop(state)
  ui.window(sessionsWindow, 20, 20, 320, 600):
    ui.node("session-list-scroll"):
      discard ui.anchors(0, 0, 1, 1)
        .offsets(0, 0, 0, -sidebarFooterHeight).finishAnchors()
      ui.scrollBox():
        discard ui.fill()
        ui.layoutVertical("sessions-list-content"):
          discard ui.fillX().fitY().padding(10).gap(8)
          ui.renderSessionList(state)
    ui.layoutVertical("session-list-footer"):
      discard ui.anchors(0, 1, 1, 1)
        .offsets(0, -sidebarFooterHeight, 0, 0).finishAnchors()
        .padding(10).gap(6).fillBackground().styleIndex(UiStyleIndexPanel)
      discard ui.checkbox("Nuigi settings", app.showSettingsWindow)
      when not defined(nimony):
        discard ui.checkbox("Nuigi profiler", gShowNuiProfiler)
      var showDebugPanel = ui.showDebugPanel
      if ui.checkbox("Debug panel", showDebugPanel):
        ui.showDebugPanel = showDebugPanel

  let selectedIndex = state.selectedIndex()
  var unload = false
  ui.window(sessionWindow, 360, 20, 640, 140):
    if selectedIndex >= 0:
      let session = state.loaded[selectedIndex]
      ui.layoutVertical("profile-session-header-content"):
        discard ui.fillX().fitY().padding(12).gap(4)
        ui.layoutHorizontal("profile-session-title-row"):
          discard ui.fillX().fitY().gap(12).flexLayout()
            .flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
          ui.label(session.name & "  |  " & $session.kind & "  |  " &
            sourceStateLabel(session.sourceState) & "  |  " &
            session.sourceTypeName())
          unload = ui.button("Unload")
        ui.label(if session.sourceDetail.len > 0: session.sourceDetail
          else: "Opening recording...")
    else:
      ui.layoutVertical("empty-profile-session-content"):
        discard ui.fillX().fitY().padding(24).gap(12)
        ui.label("Memory Profiler")
        ui.label("Select a memory or performance recording on the left " &
          "to load it, or drop a " & eventFileExtension & " or " &
          perfFileExtension & " file onto the window.")
        ui.label("Drop a directory to add it to the session list.")
        ui.label("Drag a panel's tab onto another panel's edge to split " &
          "it, or onto its center to add a tab.")
        ui.label("Hold shift while dragging to keep a panel floating.")

  if selectedIndex >= 0:
    ui.renderSessionPanels(state.loaded[selectedIndex])
    if unload:
      state.unloadSession(selectedIndex)

proc update(app: var Sdl3App, dt: float64) =
  assumeSyncBlock:
    prof("memoryProfiler.update")
    var changed = takeChartNeedsRender()
    appState.rescanElapsed += dt
    if appState.rescanElapsed >= rescanIntervalSeconds:
      appState.rescanElapsed = 0
      changed = appState.rescan() or changed
    for index in 0 ..< appState.loaded.len:
      let loaded {.cursor.} = appState.loaded[index]
      prof("updateSession")
      if loaded.update():
        changed = true
    if changed:
      app.requestRender()

proc renderUi(app: var Sdl3App) =
  assumeSyncBlock:
    renderUi(app, appState)

proc runDesktopApp*(sessionsDir = defaultSessionsDir()) =
  when defined(emscripten):
    var loopStarted = false
  assumeSyncBlock:
    appState = AppState(sessionsDirs: @[])
  try:
    onRaiseQuit(createDir(path(sessionsDir)))
    when defined(emscripten):
      # The browser has no recordings on disk, so ship generated demos.
      writeMemoryDemo(sessionsDir / "memory-demo" & eventFileExtension,
        false, 20.0)
      writePerfDemo(sessionsDir / "perf-demo" & perfFileExtension,
        false, 20.0)
    assumeSyncBlock:
      if not appState.sessionsDirs.addSessionDirectory(sessionsDir):
        quit "Cannot add sessions directory " & sessionsDir
      onRaiseQuit:
        discard appState.rescan()
    var config = defaultSdl3AppConfig("NProf", 1440, 900)
    config.backgroundColor = rgba(0.035'f32, 0.045'f32, 0.065'f32, 1)
    config.iconSize = appIconSize
    config.iconPixels = appIconPixels(appIconSize)
    assumeSyncBlock:
      app.init(config, renderUi, update)
      app.dockSpace = newDockSpace(defaultDockLayout())
    when defined(emscripten):
      loopStarted = true
    assumeSyncBlock:
      app.run()
  finally:
    template cleanup() =
      assumeSyncBlock:
        for index in 0 ..< appState.loaded.len:
          let loaded {.cursor.} = appState.loaded[index]
          loaded.closeSource()
        app.deinit()
    when defined(emscripten):
      if not loopStarted: cleanup()
    else:
      cleanup()

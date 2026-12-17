import std/os
when defined(nuigiPerfProfiler):
  import std/times
import nuigi/debug/profiler
import memory_profiler/[desktop_app, session_discovery]

include nuigi/util/compat2

when defined(windows) and not defined(nimony):
  # Nim's GUI error handler calls MessageBoxA.
  {.passL: "-luser32".}

when defined(nimony):
  {.passL: "-L../nuigi/build".}
  when defined(windows) and defined(llvm):
    {.passL: "-lkernel32 -luser32 -lgdi32 -lwinmm -limm32 -lole32" &
      " -loleaut32 -lversion -luuid -ladvapi32 -lsetupapi -lshell32" &
      " -lhid -lmincore -ldinput8".}

proc startSelfProfiling() =
  ## In `-d:perfProfiler` builds, records this app's own scopes to
  ## `<exe>-<date>-<time>-<pid>.perfprof` in the default sessions directory.
  when defined(nuigiPerfProfiler):
    let name = getAppFilename().extractFilename.changeFileExt("") & "-" &
      now().format("yyyyMMdd-HHmmss") & "-" & $getCurrentProcessId()
    let path = defaultSessionsDir() / name & ".perfprof"
    if startProfiling(path):
      stderr.writeLine "[perf profiler] Recording to ", path
    else:
      stderr.writeLine "[perf profiler] Cannot record to ", path

when isMainModule:
  var sessionsDir = defaultSessionsDir()
  if paramCount() >= 1:
    onRaiseQuit((sessionsDir = absolutePath(paramStr(1))))
  startSelfProfiling()
  try:
    runDesktopApp(sessionsDir)
  finally:
    stopProfiling()

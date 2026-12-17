## Writes a synthetic recording into the sessions directory for trying out
## the profiler UI. Build it into `bin\` with `nimble demo`.
##
##   demo-recorder [name] [--perf] [--live] [--seconds:N]
##
## Without `--live` a finished recording is written instantly. With `--live`
## events are appended in real time and the end marker is written after
## N seconds (default 30). With `--perf` a performance profile (`.perfprof`)
## is written instead of an allocation recording.

import std/[os, parseopt, strutils, times]
import memory_profiler/[demo_data, event_file_format, perf_file_format,
  session_discovery]

proc main() =
  var name = ""
  var live = false
  var perf = false
  var seconds = 30.0
  for kind, key, value in getopt():
    case kind
    of cmdArgument: name = key
    of cmdLongOption, cmdShortOption:
      case key
      of "live": live = true
      of "perf": perf = true
      of "seconds": seconds = parseFloat(value)
      else: quit("Unknown option: " & key)
    of cmdEnd: discard

  createDir(defaultSessionsDir())
  if name.len == 0:
    name = (if perf: "perf-demo-" else: "demo-") &
      now().format("yyyyMMdd-HHmmss")
  if perf:
    writePerfDemo(defaultSessionsDir() / name & perfFileExtension, live,
      seconds)
  else:
    writeMemoryDemo(defaultSessionsDir() / name & eventFileExtension, live,
      seconds)

main()

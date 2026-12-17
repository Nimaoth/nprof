## Finds `.memprof`, `.perfprof`, and Chrome trace recordings in a directory
## without loading them. Formats are detected from file content, not from
## file extensions.

import std/[algorithm, dirs, os, strutils, syncio, times]
from std/paths import `$`
import memory_profiler/[event_file_format, perf_file_format, profiling]

include nuigi/util/compat2

type
  RecordingKind* = enum
    rkMemory = "Memory"
    rkPerformance = "Performance"

  RecordingFormat* = enum
    rfMemprof
    rfPerfprof
    rfChromeTrace

  DiscoveredSession* = object
    kind*: RecordingKind
    format*: RecordingFormat
    path*: string
    name*: string
    size*: int64
    modified*: Time
    complete*: bool

proc kind*(format: RecordingFormat): RecordingKind =
  case format
  of rfMemprof: rkMemory
  of rfPerfprof, rfChromeTrace: rkPerformance

proc defaultSessionsDir*(): string =
  ## `sessions/` next to the repository root (the parent of `bin/`).
  getAppDir().parentDir / "sessions"

proc hasEndMarker*(path: string): bool {.canRaise.} =
  ## Checks whether the last record of the file is an `end` record.
  const tailSize = 64
  var file: File
  if not file.open(path, fmRead):
    return false
  defer: file.close()
  let size = getFileSize(path)
  if size == 0:
    return false
  let start = max(0'i64, size - tailSize)
  var tail = newString(int(size - start))
  file.setFilePos(start)
  tail.setLen(file.readBuffer(tail.readRawData(), tail.len))
  let trimmed = tail.strip(leading = false, chars = {'\n', '\r'})
  let lineStart = trimmed.rfind('\n') + 1
  trimmed.continuesWith("end\t", lineStart)

proc hasJsonEndMarker*(path: string): bool {.canRaise.} =
  ## A Chrome trace is complete once its JSON is closed: the file's last
  ## non-whitespace character is `}` or `]`.
  const tailSize = 64
  var file: File
  if not file.open(path, fmRead):
    return false
  defer: file.close()
  let size = getFileSize(path)
  if size == 0:
    return false
  let start = max(0'i64, size - tailSize)
  var tail = newString(int(size - start))
  file.setFilePos(start)
  tail.setLen(file.readBuffer(tail.readRawData(), tail.len))
  let trimmed = tail.strip(leading = false)
  trimmed.len > 0 and trimmed[^1] in {'}', ']'}

proc detectRecordingFormat*(path: string,
    format: var RecordingFormat): bool {.canRaise.} =
  ## Determines the format from the first bytes of the file; the file
  ## extension is not consulted. Recognizes the `memprof` and `perfprof`
  ## headers and JSON Chrome traces.
  var file: File
  if not file.open(path, fmRead):
    return false
  defer: file.close()
  var head = newString(64)
  head.setLen(file.readBuffer(head.readRawData(), head.len))
  var start = 0
  if head.continuesWith("\xEF\xBB\xBF", start):
    start = 3
  while start < head.len and head[start] in {' ', '\t', '\n', '\r'}:
    inc start
  if head.continuesWith(eventFileMagic & "\t", start):
    format = rfMemprof
    true
  elif head.continuesWith(perfFileMagic & "\t", start):
    format = rfPerfprof
    true
  elif start < head.len and head[start] in {'{', '['}:
    format = rfChromeTrace
    true
  else:
    false

proc isCompleteRecording(path: string,
    format: RecordingFormat): bool {.canRaise.} =
  case format
  of rfMemprof, rfPerfprof: hasEndMarker(path)
  of rfChromeTrace: hasJsonEndMarker(path)

proc discoverSession*(path: string, session: var DiscoveredSession): bool =
  ## Describes a single recording file. Returns false when `path` is not an
  ## existing file in a recognized recording format or inspection fails.
  var format = rfMemprof
  try:
    if not path.detectRecordingFormat(format):
      return false
    when defined(nimony):
      let size = getFileSize(path)
      let modified = initTime(0, getLastModificationTime(path))
      session = DiscoveredSession(kind: format.kind, format: format,
        path: path, name: path.extractFilename.changeFileExt(""),
        size: size, modified: modified,
        complete: isCompleteRecording(path, format))
    else:
      let info = getFileInfo(path)
      if info.kind notin {pcFile, pcLinkToFile}:
        return false
      session = DiscoveredSession(kind: format.kind, format: format,
        path: path, name: path.extractFilename.changeFileExt(""),
        size: info.size, modified: info.lastWriteTime,
        complete: isCompleteRecording(path, format))
    true
  except:
    debugLog("Cannot inspect recording: " & path)
    false

proc discoverSessions*(directory: string): seq[DiscoveredSession] =
  prof("discoverSessions")
  ## Newest recordings first.
  result = @[]
  if not dirExists(directory):
    return
  try:
    for kind, entryPath in walkDir(path(directory)):
      let entry = $entryPath
      var session = DiscoveredSession(kind: rkMemory, format: rfMemprof,
        path: "", name: "", size: 0, modified: initTime(0, 0),
        complete: false)
      if kind in {pcFile, pcLinkToFile} and entry.discoverSession(session):
        result.add session
  except:
    quit "Cannot scan sessions directory " & directory
  result.sort(proc(a, b: DiscoveredSession): int =
    cmp(b.modified, a.modified))

proc addSessionDirectory*(directories: var seq[string],
    directory: string): bool =
  ## Adds an existing directory once, including when it is reached by an alias.
  if not dirExists(directory):
    return false
  var normalized = directory
  try:
    normalized = absolutePath(directory).normalizedPath()
  except:
    debugLog("Cannot normalize sessions directory: " & directory)
    return false
  for existing in directories:
    if cmpPaths(existing, normalized) == 0:
      return false
    try:
      if sameFile(existing, normalized):
        return false
    except:
      debugLog("Cannot compare sessions directories: " & existing & " and " &
        normalized)
  directories.add normalized
  true

proc discoverSessions*(directories: openArray[string]): seq[DiscoveredSession] =
  ## Combines all watched directories, with the newest recordings first.
  result = @[]
  for directory in directories:
    result.add discoverSessions(directory)
  result.sort(proc(a, b: DiscoveredSession): int =
    cmp(b.modified, a.modified))

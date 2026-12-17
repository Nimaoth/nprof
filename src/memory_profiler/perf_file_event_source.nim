## Reads a `.perfprof` file incrementally, like `FileEventSource` does for
## `.memprof` files: each poll reads only the bytes added since the previous
## poll and keeps an incomplete trailing line buffered.

import std/[os, strutils, syncio]
import memory_profiler/[event_file_format, perf_event_source,
  perf_file_format, profiling]

include nuigi/util/compat2

const
  defaultPerfMaxBytesPerPoll* = 4 * 1024 * 1024

type
  PerfFileEventSource* = ref object of PerfEventSource
    path*: string
    file: File
    isOpen: bool
    offset: int64
    pending: string
    headerSeen: bool
    ended: bool
    endTimestampNs: uint64
    failed: bool
    failure: string
    lineNumber: int
    maxBytesPerPoll: int

proc newPerfFileEventSource*(path: string,
    maxBytesPerPoll = defaultPerfMaxBytesPerPoll): PerfFileEventSource =
  PerfFileEventSource(path: path, maxBytesPerPoll: max(1, maxBytesPerPoll))

proc openedFileSize(file: File): int64 {.canRaise.} =
  file.setFilePos(0, fspEnd)
  file.getFilePos()

proc readAt(file: File, offset: int64, buffer: pointer,
    size: int): int {.canRaise.} =
  file.setFilePos(offset)
  file.readBuffer(buffer, size)

proc fail(source: PerfFileEventSource, message: string) =
  source.failed = true
  source.failure = message
  if source.isOpen:
    source.file.close()
    source.isOpen = false

proc parseLines(source: PerfFileEventSource, batch: var PerfEventBatch) =
  prof("PerfFileEventSource.parseLines")
  var start = 0
  var event = PerfEvent()
  var value = 0'u64
  template data: untyped = source.pending
  while start < data.len and not source.ended and not source.failed:
    var newline = start
    while newline < data.len and data[newline] != '\n':
      inc newline
    if newline >= data.len:
      break
    var finish = newline
    if finish > start and data[finish - 1] == '\r':
      dec finish
    inc source.lineNumber
    if finish > start:
      case parsePerfLine(data, start, finish, event, value)
      of plkEvent:
        if not source.headerSeen:
          source.fail("Missing perfprof header")
        else:
          batch.events.add event
      of plkHeader:
        if source.headerSeen or source.lineNumber != 1:
          source.fail("Unexpected header on line " & $source.lineNumber)
        elif value != perfFileVersion:
          source.fail("Unsupported perfprof version " & $value)
        else:
          source.headerSeen = true
      of plkEnd:
        source.ended = true
        source.endTimestampNs = value
      of plkInvalid:
        source.fail("Malformed record on line " & $source.lineNumber)
    start = newline + 1
  source.pending = data[start .. ^1]

method poll*(source: PerfFileEventSource): PerfEventBatch =
  prof("PerfFileEventSource.poll")
  result = PerfEventBatch(state: pssLoading)
  if source.failed:
    return PerfEventBatch(state: pssError, detail: source.failure)
  if source.ended:
    return PerfEventBatch(state: pssComplete, detail: "Recording finished",
      endTimestampNs: source.endTimestampNs)

  if not source.isOpen:
    try:
      source.file = open(source.path, fmRead)
      source.isOpen = true
    except:
      source.fail("Cannot open " & source.path)
      return PerfEventBatch(state: pssError, detail: source.failure)

  var fileSize: int64
  try:
    when defined(nimony):
      fileSize = openedFileSize(source.file)
    else:
      fileSize = getFileSize(source.file)
  except:
    source.fail("Cannot read size of " & source.path)
    return PerfEventBatch(state: pssError, detail: source.failure)
  if fileSize < source.offset:
    source.fail("File was truncated or replaced while reading")
    return PerfEventBatch(state: pssError, detail: source.failure)

  let available = fileSize - source.offset
  let toRead = int(min(available, source.maxBytesPerPoll.int64))
  if toRead > 0:
    block:
      prof("PerfFileEventSource.read")
      let previousLen = source.pending.len
      source.pending.setLen(previousLen + toRead)
      # Seeking also clears the stream's EOF flag from the previous poll.
      var bytesRead = 0
      try:
        bytesRead = source.file.readAt(source.offset,
          source.pending.readRawData(previousLen), toRead)
      except:
        source.fail("Cannot read " & source.path)
        return PerfEventBatch(state: pssError, detail: source.failure)
      source.pending.setLen(previousLen + bytesRead)
      source.offset += bytesRead
    source.parseLines(result)

  if source.failed:
    result.state = pssError
    result.detail = source.failure
  elif source.ended:
    result.state = pssComplete
    result.detail = "Recording finished"
    result.endTimestampNs = source.endTimestampNs
    source.file.close()
    source.isOpen = false
  elif source.offset < fileSize:
    result.state = pssLoading
    result.detail = "Loaded " & $(source.offset * 100 div max(1, fileSize)) &
      "%"
  else:
    result.state = pssRecording
    result.detail = "Waiting for new events"

method sourceTypeName*(source: PerfFileEventSource): string =
  "File: " & source.path.extractFilename

method close*(source: PerfFileEventSource) =
  if source.isOpen:
    source.file.close()
    source.isOpen = false

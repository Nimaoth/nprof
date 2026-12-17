## Reads a `.memprof` event file incrementally. Works for finished recordings
## and for files another process is still appending to: each poll reads only
## the bytes added since the previous poll and keeps any incomplete trailing
## line buffered until the rest of it arrives.

import std/[os, strutils, syncio]
import memory_profiler/[event_source, event_file_format, profiling]

include nuigi/util/compat2

const
  defaultMaxBytesPerPoll* = 4 * 1024 * 1024

type
  FileEventSource* = ref object of ProfileEventSource
    path*: string
    file: File
    isOpen: bool
    offset: int64
    pending: string
    headerSeen: bool
    ended: bool
    failed: bool
    failure: string
    lineNumber: int
    maxBytesPerPoll: int

proc newFileEventSource*(path: string,
    maxBytesPerPoll = defaultMaxBytesPerPoll): FileEventSource =
  FileEventSource(path: path, maxBytesPerPoll: max(1, maxBytesPerPoll))

proc openedFileSize(file: File): int64 {.canRaise.} =
  file.setFilePos(0, fspEnd)
  file.getFilePos()

proc readAt(file: File, offset: int64, buffer: pointer,
    size: int): int {.canRaise.} =
  file.setFilePos(offset)
  file.readBuffer(buffer, size)

proc fail(source: FileEventSource, message: string) =
  source.failed = true
  source.failure = message
  if source.isOpen:
    source.file.close()
    source.isOpen = false

proc parseLines(source: FileEventSource, batch: var ProfileEventBatch) =
  prof("FileEventSource.parseLines")
  var start = 0
  var event = ProfileEvent()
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
      case parseEventLine(data, start, finish, event, value, batch.tagIds)
      of plkEvent:
        if not source.headerSeen:
          source.fail("Missing memprof header")
        else:
          batch.events.add event
      of plkHeader:
        if source.headerSeen or source.lineNumber != 1:
          source.fail("Unexpected header on line " & $source.lineNumber)
        elif value != eventFileVersion:
          source.fail("Unsupported memprof version " & $value)
        else:
          source.headerSeen = true
      of plkEnd:
        source.ended = true
      of plkInvalid:
        source.fail("Malformed record on line " & $source.lineNumber)
    start = newline + 1
  source.pending = data[start .. ^1]

method poll*(source: FileEventSource): ProfileEventBatch =
  prof("FileEventSource.poll")
  result = ProfileEventBatch(state: pssLoading)
  if source.failed:
    return ProfileEventBatch(state: pssError, detail: source.failure)
  if source.ended:
    return ProfileEventBatch(state: pssComplete,
      detail: "Recording finished")

  if not source.isOpen:
    try:
      source.file = open(source.path, fmRead)
      source.isOpen = true
    except:
      source.fail("Cannot open " & source.path)
      return ProfileEventBatch(state: pssError, detail: source.failure)

  var fileSize: int64
  try:
    when defined(nimony):
      fileSize = openedFileSize(source.file)
    else:
      fileSize = getFileSize(source.file)
  except:
    source.fail("Cannot read size of " & source.path)
    return ProfileEventBatch(state: pssError, detail: source.failure)
  if fileSize < source.offset:
    source.fail("File was truncated or replaced while reading")
    return ProfileEventBatch(state: pssError, detail: source.failure)

  let available = fileSize - source.offset
  let toRead = int(min(available, source.maxBytesPerPoll.int64))
  if toRead > 0:
    block:
      prof("FileEventSource.read")
      let previousLen = source.pending.len
      source.pending.setLen(previousLen + toRead)
      # Seeking also clears the stream's EOF flag from the previous poll.
      var bytesRead = 0
      try:
        bytesRead = source.file.readAt(source.offset,
          source.pending.readRawData(previousLen), toRead)
      except:
        source.fail("Cannot read " & source.path)
        return ProfileEventBatch(state: pssError, detail: source.failure)
      source.pending.setLen(previousLen + bytesRead)
      source.offset += bytesRead
    source.parseLines(result)

  if source.failed:
    result.state = pssError
    result.detail = source.failure
  elif source.ended:
    result.state = pssComplete
    result.detail = "Recording finished"
    source.file.close()
    source.isOpen = false
  elif source.offset < fileSize:
    result.state = pssLoading
    result.detail = "Loaded " & $(source.offset * 100 div max(1, fileSize)) &
      "%"
  else:
    result.state = pssRecording
    result.detail = "Waiting for new events"

method sourceTypeName*(source: FileEventSource): string =
  "File: " & source.path.extractFilename

method close*(source: FileEventSource) =
  if source.isOpen:
    source.file.close()
    source.isOpen = false

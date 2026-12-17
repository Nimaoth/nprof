## Line-based, tab-separated performance-profile file format.
##
## One record per line, fields separated by a single tab:
##
##   perfprof  1                               header (first line)
##   n  <nameId>  <name>                       scope name definition
##   b  <ns>  <thread>  <nameId>               scope begins
##   e  <ns>  <thread>                         innermost open scope ends
##   f  <ns>                                   frame begins
##   end  <ns>                                 recording finished
##
## All numbers are decimal. Timestamps are nanoseconds since the recording
## started. Name text escapes backslash, tab, newline, and carriage return
## like `.memprof` files.
## Scope events are ordered per thread, not globally. Frame markers may
## arrive after scopes whose timestamps belong to those frames.

import std/syncio
import memory_profiler/[event_file_format, perf_event_source]

export ParsedLineKind, addEndLine

const
  perfFileMagic* = "perfprof"
  perfFileVersion* = 1'u64
  perfFileExtension* = ".perfprof"

type
  PerfFileWriter* = object
    file: File
    buffer: string
    flushThreshold: int
    isOpen: bool

proc addPerfHeaderLine*(output: var string) =
  output.add perfFileMagic
  output.add '\t'
  output.addDecimal(perfFileVersion)
  output.add '\n'

proc addNameLine*(output: var string, nameId: uint64,
    name: openArray[char]) =
  output.add "n\t"
  output.addDecimal(nameId)
  output.add '\t'
  output.addEscaped(name)
  output.add '\n'

proc addBeginLine*(output: var string, timestampNs, threadId,
    nameId: uint64) =
  output.add "b\t"
  output.addDecimal(timestampNs)
  output.add '\t'
  output.addDecimal(threadId)
  output.add '\t'
  output.addDecimal(nameId)
  output.add '\n'

proc addEndScopeLine*(output: var string, timestampNs, threadId: uint64) =
  output.add "e\t"
  output.addDecimal(timestampNs)
  output.add '\t'
  output.addDecimal(threadId)
  output.add '\n'

proc addFrameLine*(output: var string, timestampNs: uint64) =
  output.add "f\t"
  output.addDecimal(timestampNs)
  output.add '\n'

proc parsePerfLine*(line: string, start, finish: int, event: var PerfEvent,
    value: var uint64): ParsedLineKind =
  ## Parses `line[start ..< finish]` (without the newline). For headers,
  ## `value` receives the version; for end records, the timestamp.
  if finish <= start:
    return plkInvalid
  var pos = start + 1
  if pos < finish and line[pos] == '\t':
    var ok = true
    template decField(target: untyped) =
      ok = ok and skipTab(line, pos, finish)
      var parsed = 0'u64
      ok = ok and readDecimal(line, pos, finish, parsed)
      target = parsed
    event.text.setLen(0)
    event.threadId = 0
    event.nameId = 0
    event.timestampNs = 0
    case line[start]
    of 'b':
      event.kind = pfkBegin
      decField event.timestampNs
      decField event.threadId
      decField event.nameId
    of 'e':
      event.kind = pfkEnd
      decField event.timestampNs
      decField event.threadId
    of 'f':
      event.kind = pfkFrame
      decField event.timestampNs
    of 'n':
      event.kind = pfkDefineName
      decField event.nameId
      ok = ok and skipTab(line, pos, finish)
      if ok:
        readUnescaped(line, pos, finish, event.text)
        pos = finish
    else:
      return plkInvalid
    return if ok and pos == finish: plkEvent else: plkInvalid

  const endPrefix = "end\t"
  const headerPrefix = perfFileMagic & "\t"
  template hasPrefix(prefix: string): bool =
    finish - start >= prefix.len and
      line.toOpenArray(start, start + prefix.len - 1) == prefix
  if hasPrefix(endPrefix):
    pos = start + endPrefix.len
    if readDecimal(line, pos, finish, value) and pos == finish:
      return plkEnd
  elif hasPrefix(headerPrefix):
    pos = start + headerPrefix.len
    if readDecimal(line, pos, finish, value) and pos == finish:
      return plkHeader
  plkInvalid

proc open*(writer: var PerfFileWriter, path: string,
    flushThreshold = 64 * 1024) =
  ## Creates or truncates `path` and writes the header. Other processes may
  ## read the file while it is being written.
  writer.file = open(path, fmWrite)
  writer.isOpen = true
  writer.flushThreshold = flushThreshold
  writer.buffer = newStringOfCap(flushThreshold + 4096)
  writer.buffer.addPerfHeaderLine()
  writer.file.write(writer.buffer)
  writer.file.flushFile()
  writer.buffer.setLen(0)

proc flush*(writer: var PerfFileWriter) =
  if not writer.isOpen:
    return
  if writer.buffer.len > 0:
    writer.file.write(writer.buffer)
    writer.buffer.setLen(0)
  writer.file.flushFile()

proc maybeFlush(writer: var PerfFileWriter) =
  if writer.buffer.len >= writer.flushThreshold:
    writer.flush()

proc defineName*(writer: var PerfFileWriter, nameId: uint64,
    name: openArray[char]) =
  writer.buffer.addNameLine(nameId, name)
  writer.maybeFlush()

proc beginScope*(writer: var PerfFileWriter, timestampNs, threadId,
    nameId: uint64) =
  writer.buffer.addBeginLine(timestampNs, threadId, nameId)
  writer.maybeFlush()

proc endScope*(writer: var PerfFileWriter, timestampNs, threadId: uint64) =
  writer.buffer.addEndScopeLine(timestampNs, threadId)
  writer.maybeFlush()

proc frame*(writer: var PerfFileWriter, timestampNs: uint64) =
  writer.buffer.addFrameLine(timestampNs)
  writer.maybeFlush()

proc finish*(writer: var PerfFileWriter, timestampNs: uint64) =
  ## Writes the end marker and closes the file, marking the recording done.
  if not writer.isOpen:
    return
  writer.buffer.addEndLine(timestampNs)
  writer.flush()
  writer.file.close()
  writer.isOpen = false

proc close*(writer: var PerfFileWriter) =
  ## Closes without an end marker; readers treat the file as incomplete.
  if not writer.isOpen:
    return
  writer.flush()
  writer.file.close()
  writer.isOpen = false

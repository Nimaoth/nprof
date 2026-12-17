## Line-based, tab-separated allocation-event file format.
##
## One record per line, fields separated by a single tab:
##
##   memprof  1                                        header (first line)
##   t  <tagId>  <name>                                tag definition
##   s  <stackId>  <text>                              stack definition
##   a  <us>  <thread>  <ptr>  <size>  <tagIds>  <stackId>
##   r  <us>  <thread>  <oldPtr>  <newPtr>  <size>  <tagIds>  <stackId>
##   f  <us>  <thread>  <ptr>
##   end  <us>                                         recording finished
##
## Pointers are lowercase hexadecimal without a prefix; all other numbers are
## decimal. Timestamps are microseconds since the recording started. Text
## fields escape backslash, tab, newline, and carriage return as `\\`, `\t`,
## `\n`, and `\r`. `<tagIds>` is a comma-separated list of tag IDs such as
## `1,4,7`; `0` means untagged. Stack ID 0 means unknown.

import std/syncio
import memory_profiler/event_source

const
  eventFileMagic* = "memprof"
  eventFileVersion* = 1'u64
  eventFileExtension* = ".memprof"

type
  ParsedLineKind* = enum
    plkEvent
    plkHeader
    plkEnd
    plkInvalid

  EventFileWriter* = object
    file: File
    buffer: string
    flushThreshold: int
    isOpen: bool

proc addEscaped*(output: var string, text: openArray[char]) =
  for character in text:
    case character
    of '\\': output.add "\\\\"
    of '\t': output.add "\\t"
    of '\n': output.add "\\n"
    of '\r': output.add "\\r"
    else: output.add character

proc addHex(output: var string, value: uint64) =
  const digits = "0123456789abcdef"
  if value == 0:
    output.add '0'
    return
  var shift = 60
  while shift > 0 and ((value shr shift) and 0xf'u64) == 0:
    shift -= 4
  while shift >= 0:
    output.add digits[int((value shr shift) and 0xf'u64)]
    shift -= 4

proc addDecimal*(output: var string, value: uint64) =
  if value == 0:
    output.add '0'
    return
  var digits = default(array[20, char])
  var count = 0
  var remaining = value
  while remaining > 0:
    digits[count] = char(ord('0') + int(remaining mod 10))
    remaining = remaining div 10
    inc count
  for index in countdown(count - 1, 0):
    output.add digits[index]

proc addHeaderLine*(output: var string) =
  output.add eventFileMagic
  output.add '\t'
  output.addDecimal(eventFileVersion)
  output.add '\n'

proc addTagLine*(output: var string, tagId: uint64, name: openArray[char]) =
  output.add "t\t"
  output.addDecimal(tagId)
  output.add '\t'
  output.addEscaped(name)
  output.add '\n'

proc addStackLine*(output: var string, stackId: uint64,
    text: openArray[char]) =
  output.add "s\t"
  output.addDecimal(stackId)
  output.add '\t'
  output.addEscaped(text)
  output.add '\n'

proc addTagList*(output: var string, tagIds: openArray[uint64]) =
  ## Writes `tagIds` comma-separated, or `0` when there are none.
  if tagIds.len == 0:
    output.add '0'
    return
  for index, tagId in tagIds:
    if index > 0:
      output.add ','
    output.addDecimal(tagId)

proc addAllocateLine*(output: var string, timestampUs, threadId,
    pointer: uint64, size: int, tagIds: openArray[uint64],
    stackId: uint64) =
  output.add "a\t"
  output.addDecimal(timestampUs)
  output.add '\t'
  output.addDecimal(threadId)
  output.add '\t'
  output.addHex(pointer)
  output.add '\t'
  output.addDecimal(uint64(max(0, size)))
  output.add '\t'
  output.addTagList(tagIds)
  output.add '\t'
  output.addDecimal(stackId)
  output.add '\n'

proc addReallocateLine*(output: var string, timestampUs, threadId,
    oldPointer, newPointer: uint64, size: int, tagIds: openArray[uint64],
    stackId: uint64) =
  output.add "r\t"
  output.addDecimal(timestampUs)
  output.add '\t'
  output.addDecimal(threadId)
  output.add '\t'
  output.addHex(oldPointer)
  output.add '\t'
  output.addHex(newPointer)
  output.add '\t'
  output.addDecimal(uint64(max(0, size)))
  output.add '\t'
  output.addTagList(tagIds)
  output.add '\t'
  output.addDecimal(stackId)
  output.add '\n'

proc addFreeLine*(output: var string, timestampUs, threadId,
    pointer: uint64) =
  output.add "f\t"
  output.addDecimal(timestampUs)
  output.add '\t'
  output.addDecimal(threadId)
  output.add '\t'
  output.addHex(pointer)
  output.add '\n'

proc addEndLine*(output: var string, timestampUs: uint64) =
  output.add "end\t"
  output.addDecimal(timestampUs)
  output.add '\n'

proc readDecimal*(line: string, pos: var int, finish: int,
    value: var uint64): bool =
  let start = pos
  value = 0
  while pos < finish and line[pos] in {'0'..'9'}:
    value = value * 10 + uint64(ord(line[pos]) - ord('0'))
    inc pos
  pos > start

proc readHex(line: string, pos: var int, finish: int,
    value: var uint64): bool =
  let start = pos
  value = 0
  while pos < finish:
    let digit = case line[pos]
      of '0'..'9': ord(line[pos]) - ord('0')
      of 'a'..'f': ord(line[pos]) - ord('a') + 10
      of 'A'..'F': ord(line[pos]) - ord('A') + 10
      else: -1
    if digit < 0:
      return pos > start
    value = (value shl 4) or uint64(digit)
    inc pos
  pos > start

proc skipTab*(line: string, pos: var int, finish: int): bool =
  if pos < finish and line[pos] == '\t':
    inc pos
    true
  else:
    false

proc readUnescaped*(line: string, pos, finish: int, output: var string) =
  output.setLen(0)
  var index = pos
  while index < finish:
    let character = line[index]
    if character == '\\' and index + 1 < finish:
      inc index
      case line[index]
      of 't': output.add '\t'
      of 'n': output.add '\n'
      of 'r': output.add '\r'
      else: output.add line[index]
    else:
      output.add character
    inc index

proc readTagList(line: string, pos: var int, finish: int,
    tagIds: var seq[uint64]): bool =
  ## Reads comma-separated tag IDs, skipping the untagged ID 0.
  var tagId = 0'u64
  while true:
    if not readDecimal(line, pos, finish, tagId):
      return false
    if tagId != 0:
      tagIds.add tagId
    if pos < finish and line[pos] == ',':
      inc pos
    else:
      return true

proc parseEventLine*(line: string, start, finish: int,
    event: var ProfileEvent, value: var uint64,
    tagIds: var seq[uint64]): ParsedLineKind =
  ## Parses `line[start ..< finish]` (without the newline). For headers,
  ## `value` receives the version; for end records, the timestamp.
  ## Allocation tags are appended to `tagIds`, and the event's `tagStart`
  ## and `tagCount` refer to them.
  let tagMark = tagIds.len
  var pos = start + 1
  if finish <= start:
    return plkInvalid
  if pos < finish and line[pos] == '\t':
    var ok = true
    template decField(target: untyped) =
      ok = ok and skipTab(line, pos, finish)
      var parsed = 0'u64
      ok = ok and readDecimal(line, pos, finish, parsed)
      target = parsed
    template hexField(target: untyped) =
      ok = ok and skipTab(line, pos, finish)
      var parsed = 0'u64
      ok = ok and readHex(line, pos, finish, parsed)
      target = parsed
    template tagListField() =
      ok = ok and skipTab(line, pos, finish)
      ok = ok and readTagList(line, pos, finish, tagIds)
    event.text.setLen(0)
    event.tagStart = tagMark
    event.tagCount = 0
    case line[start]
    of 'a':
      event.kind = pekAllocate
      var size: uint64
      decField event.timestampUs
      decField event.threadId
      hexField event.pointer
      decField size
      tagListField()
      decField event.stackId
      event.newPointer = 0
      event.size = int(size)
    of 'r':
      event.kind = pekReallocate
      var size: uint64
      decField event.timestampUs
      decField event.threadId
      hexField event.pointer
      hexField event.newPointer
      decField size
      tagListField()
      decField event.stackId
      event.size = int(size)
    of 'f':
      event.kind = pekFree
      decField event.timestampUs
      decField event.threadId
      hexField event.pointer
      event.newPointer = 0
      event.size = 0
    of 't', 's':
      event.kind = if line[start] == 't': pekDefineTag else: pekDefineStack
      var id: uint64
      decField id
      ok = ok and skipTab(line, pos, finish)
      if ok:
        readUnescaped(line, pos, finish, event.text)
        pos = finish
      if event.kind == pekDefineTag: event.tagId = id
      else: event.stackId = id
    else:
      return plkInvalid
    if ok and pos == finish:
      event.tagCount = tagIds.len - tagMark
      return plkEvent
    tagIds.setLen(tagMark)
    return plkInvalid

  const endPrefix = "end\t"
  const headerPrefix = eventFileMagic & "\t"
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

proc open*(writer: var EventFileWriter, path: string,
    flushThreshold = 64 * 1024) =
  ## Creates or truncates `path` and writes the header. Other processes may
  ## read the file while it is being written.
  writer.file = open(path, fmWrite)
  writer.isOpen = true
  writer.flushThreshold = flushThreshold
  writer.buffer = newStringOfCap(flushThreshold + 4096)
  writer.buffer.addHeaderLine()
  writer.file.write(writer.buffer)
  writer.file.flushFile()
  writer.buffer.setLen(0)

proc flush*(writer: var EventFileWriter) =
  if not writer.isOpen:
    return
  if writer.buffer.len > 0:
    writer.file.write(writer.buffer)
    writer.buffer.setLen(0)
  writer.file.flushFile()

proc maybeFlush(writer: var EventFileWriter) =
  if writer.buffer.len >= writer.flushThreshold:
    writer.flush()

proc defineTag*(writer: var EventFileWriter, tagId: uint64,
    name: openArray[char]) =
  writer.buffer.addTagLine(tagId, name)
  writer.maybeFlush()

proc defineStack*(writer: var EventFileWriter, stackId: uint64,
    text: openArray[char]) =
  writer.buffer.addStackLine(stackId, text)
  writer.maybeFlush()

proc allocate*(writer: var EventFileWriter, timestampUs, threadId,
    pointer: uint64, size: int, tagIds: openArray[uint64] = [],
    stackId = 0'u64) =
  writer.buffer.addAllocateLine(timestampUs, threadId, pointer, size, tagIds,
    stackId)
  writer.maybeFlush()

proc reallocate*(writer: var EventFileWriter, timestampUs, threadId,
    oldPointer, newPointer: uint64, size: int,
    tagIds: openArray[uint64] = [], stackId = 0'u64) =
  writer.buffer.addReallocateLine(timestampUs, threadId, oldPointer,
    newPointer, size, tagIds, stackId)
  writer.maybeFlush()

proc free*(writer: var EventFileWriter, timestampUs, threadId,
    pointer: uint64) =
  writer.buffer.addFreeLine(timestampUs, threadId, pointer)
  writer.maybeFlush()

proc finish*(writer: var EventFileWriter, timestampUs: uint64) =
  ## Writes the end marker and closes the file, marking the recording done.
  if not writer.isOpen:
    return
  writer.buffer.addEndLine(timestampUs)
  writer.flush()
  writer.file.close()
  writer.isOpen = false

proc close*(writer: var EventFileWriter) =
  ## Closes without an end marker; readers treat the file as incomplete.
  if not writer.isOpen:
    return
  writer.flush()
  writer.file.close()
  writer.isOpen = false

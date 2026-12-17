## Scoped-event performance profiler that records `.perfprof` files for the
## Memory Profiler application.
##
## This file is self-contained and depends only on the Nim standard library,
## so it can be copied into any project. Compile with `-d:perfProfiler` and
## `--threads:on` (the Nim 2 default) to enable it. Without the define every
## public proc and template is a no-op, so call sites need no conditional
## code.
##
## Usage:
##
## ```nim
## discard startProfiling("sessions/my-app.perfprof")
## while running:
##   profilerBeginFrame()
##   prof("update")
##   update()
## stopProfiling()
## ```
##
## `prof(tag)` records a scope named `tag` from the call until the end of the
## enclosing block. Scopes may be recorded from any thread. Events are
## collected in memory and appended to the file by a background thread, so
## the profiler can show the recording live. `stopProfiling` writes the end
## marker; it also runs automatically at program exit.
## Events use thread-local buffers, published at 64 KiB, on the first event
## after the flush interval, at frame boundaries, and at thread exit.
## Publishing is measured by the `perfProfiler.flush` scope.
##
## Performance profile format
##
## A performance recording is a separate UTF-8 text file with the extension
## `.perfprof`. It uses the same line, field, number, and text-escaping rules
## as `.memprof`:
##
## | Record | Fields | Meaning |
## | --- | --- | --- |
## | `perfprof` | `version` | Header; must be the first line. Version is `1`. |
## | `n` | `nameId name` | Defines a scope name. |
## | `b` | `ns thread nameId` | Begins a scope on a thread. |
## | `e` | `ns thread` | Ends the innermost open scope on that thread. |
## | `f` | `ns` | Starts a new frame. |
## | `end` | `ns` | Recording finished; nothing follows. |
##
## - `ns` is nanoseconds since the recording started.
## - Scopes on one thread must nest properly. An `e` record without an open
##   scope on its thread is ignored.
## - Scope events retain timestamp order per thread, but batches from
##   different threads and frame markers may arrive out of timestamp order.
## - Scope name IDs are chosen by the writer, and names must be defined before
##   the first `b` record that uses them.
## - A frame lasts until the next `f` record, or until `end`. Until then the
##   last frame is incomplete and is not included in the frame-time plot.
##
## Example (`→` is a tab):
##
## ```text
## perfprof→1
## n→1→frame
## n→2→update
## n→3→render
## f→0
## b→100000→1→1
## b→200000→1→2
## e→4200000→1
## b→4300000→1→3
## e→9000000→1
## e→9100000→1
## f→16666667
## end→16666667
## ```


const
  perfProfilerEnabled* = defined(perfProfiler)
  perfProfileExtension* = ".perfprof"

when perfProfilerEnabled:
  import std/[atomics, exitprocs, locks, monotimes, os, tables, typedthreads]

  type
    SharedBlock = object
      next: ptr SharedBlock
      len: int
      nameId: uint64
      data: UncheckedArray[char]

    ThreadBuffer = object
      next: ptr ThreadBuffer
      active: Atomic[bool]
      pending: string
      names: Table[string, uint64]
      threadId: uint64
      generation: uint64
      startTicks: int64
      lastFlushTicks: int64
      flushIntervalTicks: int64

    WriterState = object
      lock: Lock
      first: ptr SharedBlock
      last: ptr SharedBlock
      names: ptr SharedBlock
      nextNameId: uint64
      buffers: ptr ThreadBuffer
      file: File
      startTicks: int64
      running: bool
      flushIntervalMs: int

  var
    state: WriterState
    recording: Atomic[bool]
    generation: Atomic[uint64]
    writerThread: Thread[void]
    nextThreadId: Atomic[uint64]
    exitProcAdded = false
    profThreadId {.threadvar.}: uint64
    localBuffer {.threadvar.}: ptr ThreadBuffer

  const
    bufferCapacity = 64 * 1024
    flushNameId = 1'u64

  initLock(state.lock)

  # Published data outlives its producer thread. Nim's default allocator is
  # thread-local even for allocShared under ARC/ORC, so use the C shared heap.
  proc sharedAlloc(size: csize_t): pointer
    {.importc: "malloc", header: "<stdlib.h>".}
  proc sharedFree(data: pointer)
    {.importc: "free", header: "<stdlib.h>".}

  proc newSharedBlock(text: string): ptr SharedBlock =
    result = cast[ptr SharedBlock](sharedAlloc(
      csize_t(sizeof(SharedBlock) + text.len)))
    if result == nil:
      raise newException(OutOfMemDefect, "Cannot allocate profiler batch")
    result.next = nil
    result.len = text.len
    result.nameId = 0
    if text.len > 0:
      copyMem(addr result.data[0], unsafeAddr text[0], text.len)

  proc publish(text: string) =
    let chunk = newSharedBlock(text)
    if state.last == nil:
      state.first = chunk
    else:
      state.last.next = chunk
    state.last = chunk

  proc addDecimal(output: var string, value: uint64) =
    if value == 0:
      output.add '0'
      return
    var digits: array[20, char]
    var count = 0
    var remaining = value
    while remaining > 0:
      digits[count] = char(ord('0') + int(remaining mod 10))
      remaining = remaining div 10
      inc count
    for index in countdown(count - 1, 0):
      output.add digits[index]

  proc addEscaped(output: var string, text: openArray[char]) =
    for character in text:
      case character
      of '\\': output.add "\\\\"
      of '\t': output.add "\\t"
      of '\n': output.add "\\n"
      of '\r': output.add "\\r"
      else: output.add character

  proc currentThreadId(): uint64 =
    if profThreadId == 0:
      profThreadId = nextThreadId.fetchAdd(1) + 1
    profThreadId

  proc elapsedNs(ticks: int64): uint64 =
    ## Must be called with the lock held.
    uint64(max(0'i64, ticks - state.startTicks))

  proc addBegin(output: var string, ns, thread, nameId: uint64) =
    output.add "b\t"
    output.addDecimal(ns)
    output.add '\t'
    output.addDecimal(thread)
    output.add '\t'
    output.addDecimal(nameId)
    output.add '\n'

  proc addEnd(output: var string, ns, thread: uint64) =
    output.add "e\t"
    output.addDecimal(ns)
    output.add '\t'
    output.addDecimal(thread)
    output.add '\n'

  proc addFlush(ticks: int64, thread: uint64) =
    var event: string
    event.addBegin(elapsedNs(ticks), thread, flushNameId)
    event.addEnd(elapsedNs(getMonoTime().ticks), thread)
    publish(event)

  proc flushBuffer(buffer: ptr ThreadBuffer) =
    if buffer.pending.len == 0:
      return
    let ticks = getMonoTime().ticks
    withLock state.lock:
      publish(buffer.pending)
      buffer.pending.setLen(0)
      addFlush(ticks, buffer.threadId)
    buffer.lastFlushTicks = getMonoTime().ticks

  proc releaseThreadBuffer() {.gcsafe, raises: [].} =
    {.gcsafe.}:
      let buffer = localBuffer
      let ticks = getMonoTime().ticks
      withLock state.lock:
        if buffer.pending.len > 0:
          publish(buffer.pending)
          buffer.pending.setLen(0)
          addFlush(ticks, buffer.threadId)
        var link = addr state.buffers
        while link[] != buffer:
          link = addr link[].next
        link[] = buffer.next
      reset(buffer[])
      deallocShared(buffer)
      localBuffer = nil

  proc enterBuffer(): ptr ThreadBuffer =
    if not recording.load():
      return nil
    let currentGeneration = generation.load()
    if localBuffer == nil:
      withLock state.lock:
        if not recording.load() or generation.load() != currentGeneration:
          return nil
        localBuffer = cast[ptr ThreadBuffer](allocShared0(sizeof(ThreadBuffer)))
        localBuffer.threadId = currentThreadId()
        localBuffer.next = state.buffers
        state.buffers = localBuffer
        onThreadDestruction(releaseThreadBuffer)
    let buffer = localBuffer
    # Stop disables new writers, then waits for these per-thread flags before
    # draining partial buffers. Buffers stay registered until thread exit.
    buffer.active.store(true)
    if not recording.load() or generation.load() != currentGeneration:
      buffer.active.store(false)
      return nil
    if buffer.generation != currentGeneration:
      buffer.pending.setLen(0)
      buffer.names.clear()
      buffer.generation = currentGeneration
      buffer.startTicks = state.startTicks
      buffer.lastFlushTicks = state.startTicks
      buffer.flushIntervalTicks = int64(state.flushIntervalMs) * 1_000_000
    buffer

  proc leaveBuffer(buffer: ptr ThreadBuffer, ticks: int64,
      forceFlush = false) =
    if forceFlush or buffer.pending.len >= bufferCapacity or
        ticks - buffer.lastFlushTicks >= buffer.flushIntervalTicks:
      flushBuffer(buffer)

  proc writerLoop() {.thread.} =
    {.gcsafe.}:
      var chunk = newStringOfCap(64 * 1024)
      while true:
        var stop = false
        var chunks: ptr SharedBlock
        withLock state.lock:
          chunks = state.first
          state.first = nil
          state.last = nil
          stop = not state.running
        while chunks != nil:
          let next = chunks.next
          let offset = chunk.len
          chunk.setLen(offset + chunks.len)
          if chunks.len > 0:
            copyMem(addr chunk[offset], addr chunks.data[0], chunks.len)
          sharedFree(chunks)
          chunks = next
        if chunk.len > 0:
          state.file.write(chunk)
          state.file.flushFile()
          chunk.setLen(0)
        if stop:
          break
        sleep(state.flushIntervalMs)

proc profNow*(): uint64 =
  ## Monotonic timestamp in nanoseconds, or 0 when profiling is compiled out.
  when perfProfilerEnabled:
    uint64(getMonoTime().ticks)
  else:
    0

proc isProfiling*(): bool =
  when perfProfilerEnabled:
    recording.load(moRelaxed)
  else:
    false

proc stopProfiling*() {.gcsafe.} =
  ## Writes the end marker, flushes all events, and closes the file.
  when perfProfilerEnabled:
    {.gcsafe.}:
      withLock state.lock:
        if not state.running:
          return
        recording.store(false)
      while true:
        var drained = false
        let ticks = getMonoTime().ticks
        withLock state.lock:
          var active = false
          var buffer = state.buffers
          while buffer != nil:
            if buffer.active.load():
              active = true
              break
            buffer = buffer.next
          if not active:
            var hadPending = false
            buffer = state.buffers
            while buffer != nil:
              if buffer.pending.len > 0:
                publish(buffer.pending)
                buffer.pending.setLen(0)
                hadPending = true
              buffer = buffer.next
            if hadPending:
              addFlush(ticks, currentThreadId())
            drained = true
        if drained:
          break
        sleep(0)
      withLock state.lock:
        var event = "end\t"
        event.addDecimal(elapsedNs(getMonoTime().ticks))
        event.add '\n'
        publish(event)
        state.running = false
      joinThread(writerThread)
      state.file.close()
      while state.names != nil:
        let next = state.names.next
        sharedFree(state.names)
        state.names = next

proc startProfiling*(path: string, flushIntervalMs = 50): bool =
  ## Creates or truncates `path` and starts recording into it. Returns false
  ## if a recording is already running, the file cannot be created, or
  ## profiling is compiled out. Readers may open the file while it is being
  ## written.
  when perfProfilerEnabled:
    {.gcsafe.}:
      withLock state.lock:
        if state.running:
          return false
      let directory = path.parentDir
      try:
        if directory.len > 0:
          createDir(directory)
        state.file = open(path, fmWrite)
      except OSError, IOError:
        return false
      withLock state.lock:
        publish("perfprof\t1\nn\t1\tperfProfiler.flush\n")
        state.nextNameId = flushNameId
        state.startTicks = getMonoTime().ticks
        state.flushIntervalMs = max(1, flushIntervalMs)
        state.running = true
        discard generation.fetchAdd(1)
        recording.store(true)
      createThread(writerThread, writerLoop)
      if not exitProcAdded:
        exitProcAdded = true
        addExitProc(proc() = stopProfiling())
      true
  else:
    false

proc profBegin*(tag: string): bool {.gcsafe.} =
  ## Begins a scope on the current thread. Returns whether it was recorded;
  ## only then must it be closed with `profEnd`. Prefer `prof`.
  when perfProfilerEnabled:
    {.gcsafe.}:
      let buffer = enterBuffer()
      if buffer == nil:
        return false
      defer: buffer.active.store(false)
      let ticks = getMonoTime().ticks
      var nameId = buffer.names.getOrDefault(tag)
      if nameId == 0:
        withLock state.lock:
          if tag == "perfProfiler.flush":
            nameId = flushNameId
          else:
            var name = state.names
            while name != nil:
              if name.len == tag.len and (tag.len == 0 or
                  equalMem(addr name.data[0], unsafeAddr tag[0], tag.len)):
                nameId = name.nameId
                break
              name = name.next
          if nameId == 0:
            inc state.nextNameId
            nameId = state.nextNameId
            let name = newSharedBlock(tag)
            name.nameId = nameId
            name.next = state.names
            state.names = name
            var event = "n\t"
            event.addDecimal(nameId)
            event.add '\t'
            event.addEscaped(tag)
            event.add '\n'
            publish(event)
        buffer.names[tag] = nameId
      buffer.pending.addBegin(uint64(max(0'i64, ticks - buffer.startTicks)),
        buffer.threadId, nameId)
      leaveBuffer(buffer, ticks)
      true
  else:
    false

proc profEnd*() {.gcsafe.} =
  ## Ends the innermost scope begun by `profBegin` on the current thread.
  when perfProfilerEnabled:
    {.gcsafe.}:
      let buffer = enterBuffer()
      if buffer == nil:
        return
      defer: buffer.active.store(false)
      let ticks = getMonoTime().ticks
      buffer.pending.addEnd(uint64(max(0'i64, ticks - buffer.startTicks)),
        buffer.threadId)
      leaveBuffer(buffer, ticks)

proc profilerBeginFrame*() {.gcsafe.} =
  ## Marks the start of a new frame. Call once per frame, before the frame's
  ## scopes; a frame lasts until the next call or until profiling stops.
  when perfProfilerEnabled:
    {.gcsafe.}:
      let buffer = enterBuffer()
      if buffer == nil:
        return
      defer: buffer.active.store(false)
      let ticks = getMonoTime().ticks
      buffer.pending.add "f\t"
      buffer.pending.addDecimal(uint64(max(0'i64, ticks - buffer.startTicks)))
      buffer.pending.add '\n'
      leaveBuffer(buffer, ticks, forceFlush = true)

when perfProfilerEnabled:
  template prof*(tag: string) =
    ## Records a scope named `tag` until the end of the enclosing block.
    let profRecorded = profBegin(tag)
    defer:
      if profRecorded:
        profEnd()
else:
  template prof*(tag: string) =
    discard

template profd*(tag: string) =
  ## Same as `prof`; kept for compatibility with Nuigi's profiler, where it
  ## accepts tags that are not compile-time constants.
  prof(tag)

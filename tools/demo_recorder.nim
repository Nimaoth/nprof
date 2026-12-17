## Writes a synthetic recording into the sessions directory for trying out
## the profiler UI. Build it into `bin\` with `nimble demo`.
##
##   demo-recorder [name] [--perf] [--live] [--seconds:N]
##
## Without `--live` a finished recording is written instantly. With `--live`
## events are appended in real time and the end marker is written after
## N seconds (default 30). With `--perf` a performance profile (`.perfprof`)
## is written instead of an allocation recording.
##
## Each tag behaves differently so every chart has something to show:
## Audio oscillates, Text grows steadily, Images shrinks after a startup
## burst, and the remaining tags stay roughly flat. Every fourth allocation
## site is additionally tagged Scripting to exercise multi-tag allocations.
##
## Performance profiles simulate a 60 FPS main thread with nested update and
## render scopes, occasional hitches, and a worker thread running jobs.

import std/[math, os, parseopt, random, strutils, times]
import memory_profiler/[event_file_format, perf_file_format,
  session_discovery]

type
  DemoTag = enum
    dtUi = "UI"
    dtAudio = "Audio"
    dtText = "Text"
    dtNetwork = "Network"
    dtImages = "Images"
    dtScripting = "Scripting"

const
  stackCount = 48
  eventsPerMillisecond = 5
  callers = ["app.run", "app.update", "app.handleEvent"]
  middles = ["ui.render", "audio.capture", "text.shape", "net.poll",
    "imageCache.load", "script.eval", "layout.compute", "theme.apply"]
  leaves = ["seq.grow", "table.rehash", "string.add", "newRef",
    "buffer.resize", "arena.alloc"]

proc freeProbability(tag: DemoTag, seconds: float64): float64 =
  case tag
  of dtAudio: 0.5 + 0.25 * sin(seconds * 2 * PI / 8)
  of dtText: 0.35
  of dtImages: (if seconds < 3: 0.1 else: 0.62)
  else: 0.5

proc allocationSize(rng: var Rand, tag: DemoTag): int =
  case tag
  of dtImages: 4096 + rng.rand(60 * 1024)
  of dtAudio: 1024 + rng.rand(8192)
  else: 16 + rng.rand(2048)

type
  PerfScope = enum
    psFrame = "frame"
    psInput = "input"
    psUpdate = "update"
    psPhysics = "physics"
    psAi = "ai"
    psScripts = "scripts"
    psRender = "render"
    psLayout = "layout"
    psDraw = "draw"
    psText = "drawText"
    psShaderCompile = "shaderCompile"
    psPresent = "present"
    psJob = "job"
    psDecode = "decodeImage"
    psCompress = "compress"

proc children(scope: PerfScope, hitch: bool): seq[PerfScope] =
  case scope
  of psFrame: @[psInput, psUpdate, psRender, psPresent]
  of psUpdate: @[psPhysics, psAi, psScripts]
  of psRender:
    if hitch: @[psLayout, psShaderCompile, psDraw] else: @[psLayout, psDraw]
  of psDraw: @[psText, psText, psText]
  of psJob: @[psDecode, psCompress]
  else: @[]

proc emitScope(writer: var PerfFileWriter, rng: var Rand, thread: uint64,
    scope: PerfScope, startNs, durationNs: uint64, hitch: bool) =
  ## Writes `scope` and splits most of its time randomly among its children.
  writer.beginScope(startNs, thread, uint64(ord(scope) + 1))
  let children = scope.children(hitch)
  if children.len > 0:
    var weights: seq[float64]
    var total = 0.0
    for child in children:
      let weight =
        if child == psShaderCompile: 30.0 else: 0.5 + rng.rand(1.0)
      weights.add weight
      total += weight
    let budget = durationNs.float64 * 0.85
    var timestampNs = startNs + durationNs div 40
    for index, child in children:
      let childNs = uint64(budget * weights[index] / total)
      writer.emitScope(rng, thread, child, timestampNs, childNs, hitch)
      timestampNs += childNs + durationNs div 200
  writer.endScope(startNs + durationNs, thread)

proc writePerfDemo(name: string, live: bool, seconds: float64) =
  let path = defaultSessionsDir() / name & perfFileExtension
  var writer: PerfFileWriter
  writer.open(path)
  for scope in PerfScope:
    writer.defineName(uint64(ord(scope) + 1), $scope)

  const frameNs = 16_666_667'u64
  const mainThread = 1'u64
  const workerThread = 2'u64
  var rng = initRand(4321)
  let totalNs = uint64(seconds * 1_000_000_000)
  let started = epochTime()
  var frameStartNs = 0'u64
  var frameNumber = 0
  while frameStartNs < totalNs:
    let hitch = frameNumber mod 180 == 179
    let busyNs = uint64(frameNs.float64 *
      (0.55 + 0.25 * sin(frameNumber.float64 / 40) + rng.rand(0.15)))
    let workNs = if hitch: busyNs * 3 else: busyNs
    let frameDurationNs = max(frameNs, workNs + workNs div 10)
    writer.frame(frameStartNs)
    writer.emitScope(rng, mainThread, psFrame, frameStartNs, workNs, hitch)
    if frameNumber mod 3 == 0:
      writer.emitScope(rng, workerThread, psJob,
        frameStartNs + uint64(rng.rand(frameNs.int div 2)),
        uint64(frameNs.float64 * (0.3 + rng.rand(1.0))), false)
    frameStartNs += frameDurationNs
    inc frameNumber
    if live and frameNumber mod 3 == 0:
      writer.flush()
      let wait = started + frameStartNs.float64 / 1_000_000_000.0 -
        epochTime()
      if wait > 0:
        sleep(int(wait * 1000))
  writer.finish(frameStartNs)
  echo "Wrote ", path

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
    writePerfDemo(name, live, seconds)
    return
  let path = defaultSessionsDir() / name & eventFileExtension
  var writer: EventFileWriter
  writer.open(path)
  for tag in DemoTag:
    writer.defineTag(uint64(ord(tag) + 1), $tag)

  var rng = initRand(1234)
  var stackTags: array[stackCount, DemoTag]
  var stackTagIds: array[stackCount, seq[uint64]]
  var stackWeights: array[stackCount, float64]
  var totalWeight = 0.0
  for index in 0 ..< stackCount:
    stackTags[index] = DemoTag(index mod (ord(high(DemoTag)) + 1))
    stackTagIds[index] = @[uint64(ord(stackTags[index]) + 1)]
    if index mod 4 == 1 and stackTags[index] != dtScripting:
      stackTagIds[index].add uint64(ord(dtScripting) + 1)
    stackWeights[index] = 1.0 / float64(index + 1)
    totalWeight += stackWeights[index]
    writer.defineStack(uint64(index + 1), callers[index mod callers.len] &
      "\n" & middles[(index div 3) mod middles.len] & "\n" &
      leaves[index mod leaves.len])

  proc pickStack(rng: var Rand): int =
    var remaining = rng.rand(totalWeight)
    for index in 0 ..< stackCount:
      remaining -= stackWeights[index]
      if remaining <= 0:
        return index
    stackCount - 1

  var livePointers: array[DemoTag, seq[uint64]]
  var nextPointer = 0x10000'u64
  let totalUs = uint64(seconds * 1_000_000)
  let started = epochTime()
  var timestampUs = 0'u64
  while timestampUs < totalUs:
    let elapsed = timestampUs.float64 / 1_000_000.0
    for _ in 0 ..< eventsPerMillisecond:
      let stack = rng.pickStack()
      let tag = stackTags[stack]
      let thread = uint64(1 + stack mod 3)
      let pointers = livePointers[tag].addr
      if pointers[].len > 0 and rng.rand(1.0) < freeProbability(tag, elapsed):
        let index = rng.rand(pointers[].high)
        writer.free(timestampUs, thread, pointers[][index])
        pointers[].del(index)
      elif pointers[].len > 0 and rng.rand(1.0) < 0.05:
        let index = rng.rand(pointers[].high)
        writer.reallocate(timestampUs, thread, pointers[][index], nextPointer,
          rng.allocationSize(tag), stackTagIds[stack], uint64(stack + 1))
        pointers[][index] = nextPointer
        nextPointer += 0x10000
      else:
        writer.allocate(timestampUs, thread, nextPointer,
          rng.allocationSize(tag), stackTagIds[stack], uint64(stack + 1))
        pointers[].add nextPointer
        nextPointer += 0x10000
    timestampUs += 1000
    if live and timestampUs mod 50_000 == 0:
      writer.flush()
      let wait = started + timestampUs.float64 / 1_000_000.0 - epochTime()
      if wait > 0:
        sleep(int(wait * 1000))
  writer.finish(timestampUs)
  echo "Wrote ", path

main()

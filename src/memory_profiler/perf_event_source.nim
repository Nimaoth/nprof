## Input interface for performance profiles. Like `ProfileEventSource` for
## allocation events, a source is polled once per update and returns the
## events that arrived since the previous poll.
##
## Scope events must retain timestamp order and proper nesting on each
## thread, including across polls. Different threads and frame markers may
## arrive out of timestamp order; consumers must not assume global ordering.

import memory_profiler/event_source

include nuigi/util/compat2

export ProfileSourceState

type
  PerfEventKind* = enum
    pfkDefineName
    pfkDefineThreadName
    pfkBegin
    pfkEnd
    pfkFrame

  PerfEvent* = object
    ## Scopes reference their name by ID. `pfkDefineName` binds `nameId` to
    ## `text` and is sent before the first scope that uses that ID.
    ## `pfkDefineThreadName` binds `threadId` to `text`; it may arrive at
    ## any point and overrides the default thread label.
    kind*: PerfEventKind
    timestampNs*: uint64
    threadId*: uint64
    nameId*: uint64
    text*: string

  PerfEventBatch* = object
    events*: seq[PerfEvent]
    state*: ProfileSourceState
    detail*: string
    endTimestampNs*: uint64
      ## Timestamp of the end record once `state` is `pssComplete`.

  PerfEventSource* = ref object of RootObj

  UnconfiguredPerfEventSource* = ref object of PerfEventSource

proc addBatch*(batch: var PerfEventBatch, other: PerfEventBatch) =
  for index in 0 ..< other.events.len:
    let event {.cursor.} = other.events[index]
    batch.events.add event

method poll*(source: PerfEventSource): PerfEventBatch {.base.} =
  PerfEventBatch(state: pssUnconfigured,
    detail: "No performance-event source has been configured.")

method sourceTypeName*(source: PerfEventSource): string {.base.} =
  "Unconfigured source"

method close*(source: PerfEventSource) {.base.} =
  discard

proc newUnconfiguredPerfEventSource*(): PerfEventSource =
  UnconfiguredPerfEventSource()

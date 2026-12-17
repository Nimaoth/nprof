include nuigi/util/compat2

type
  ProfileEventKind* = enum
    pekAllocate
    pekReallocate
    pekFree
    pekDefineTag
    pekDefineStack

  ProfileEvent* = object
    ## Allocation events reference tags and stacks by ID. Definition events
    ## (`pekDefineTag`, `pekDefineStack`) bind an ID to `text` and are sent
    ## before the first allocation that uses that ID.
    kind*: ProfileEventKind
    timestampUs*: uint64
    threadId*: uint64
    pointer*: uint64
    newPointer*: uint64
    size*: int
    tagId*: uint64
      ## The tag being defined by a `pekDefineTag` event.
    tagStart*: int
      ## Allocation tags are `ProfileEventBatch.tagIds[tagStart ..<
      ## tagStart + tagCount]`. Sharing one buffer per batch avoids an
      ## allocation per event. No tags means untagged.
    tagCount*: int
    stackId*: uint64
    text*: string

  ProfileSourceState* = enum
    pssUnconfigured
    pssLoading
    pssRecording
    pssComplete
    pssError

  ProfileEventBatch* = object
    events*: seq[ProfileEvent]
    tagIds*: seq[uint64]
    state*: ProfileSourceState
    detail*: string

  ProfileEventSource* = ref object of RootObj

  UnconfiguredEventSource* = ref object of ProfileEventSource

proc addEvent*(batch: var ProfileEventBatch, event: ProfileEvent,
    tags: openArray[uint64] = []) =
  ## Appends `event`, storing `tags` in the batch's shared tag buffer.
  var stored = event
  stored.tagStart = batch.tagIds.len
  stored.tagCount = tags.len
  for tagId in tags:
    batch.tagIds.add tagId
  batch.events.add stored

proc addBatch*(batch: var ProfileEventBatch, other: ProfileEventBatch) =
  ## Appends all events of `other`, rebasing their tag ranges.
  let offset = batch.tagIds.len
  for tagId in other.tagIds:
    batch.tagIds.add tagId
  for event in other.events:
    var stored = event
    stored.tagStart += offset
    batch.events.add stored

template eventTags*(batch: ProfileEventBatch,
    event: ProfileEvent): untyped =
  batch.tagIds.toOpenArray(event.tagStart,
    event.tagStart + event.tagCount - 1)

method poll*(source: ProfileEventSource): ProfileEventBatch {.base.} =
  ProfileEventBatch(state: pssUnconfigured,
    detail: "No allocation-event source has been configured.")

method sourceTypeName*(source: ProfileEventSource): string {.base.} =
  "Unconfigured source"

method close*(source: ProfileEventSource) {.base.} =
  discard

proc newUnconfiguredEventSource*(): ProfileEventSource =
  UnconfiguredEventSource()

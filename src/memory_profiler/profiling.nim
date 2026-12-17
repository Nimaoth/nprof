## Scoped profiling hooks for Nuigi's profiler.
##
## `prof("name")` records the rest of the enclosing scope. Builds with
## `-d:nuigiProfiler` record into Nuigi's profiler; other builds, such as the
## unit tests, which do not have Nuigi on their path, compile it away.

when defined(nuigiProfiler):
  import nuigi/debug/profiler
  export profiler.prof
else:
  template prof*(tag: string) =
    discard

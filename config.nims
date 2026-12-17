switch("d", "release")

when defined(perfProfiler):
  # Profile this app itself: Nuigi's `prof` scopes are written to a
  # `.perfprof` file by the client library in `lib/`.
  switch("define", "nuigiPerfProfiler")
  switch("path", thisDir() & "/lib")

switch("debugger", "native")
 # --stacktrace:on --linetrace:on

when defined(wasm):
  include "wasm.config.nims"

import std/[os, osproc, strutils]

const
  nuigiSrc = "../nuigi/src"
  nuigiFreeType = "../nuigi/vendor/nimfreetype"
  nuigiHarfBuzz = "../nuigi/vendor/harfbuzzy/src"
  appExe = "bin/nprof.exe"
  nimonyCExe = "bin/nprof-nimony.exe"
  nimonyNExe = "bin/nprof-nimony-n.exe"
  nimonyLExe = "bin/nprof-nimony-llvm.exe"
  perfProfiledExe = "bin/nprof-perf.exe"

var passthroughArgs = ""
var accessKit = false

proc runCommand(command: string) =
  echo "> ", command
  let process = startProcess(command,
    options = {poParentStreams, poUsePath, poEvalCommand})
  let exitCode = process.waitForExit()
  process.close()
  if exitCode != 0:
    quit(exitCode)

proc runExecutable(executable: string) =
  let process = startProcess(executable, options = {poParentStreams, poUsePath})
  let exitCode = process.waitForExit()
  process.close()
  if exitCode != 0:
    quit(exitCode)

proc compileIconResource(): string =
  runCommand("llvm-rc /nologo /fo bin/nprof.res assets/nprof.rc")
  " --passL:bin/nprof.res"

proc prepareAppAssets() =
  createDir("bin/assets")
  for shader in ["basic.vert.dxil", "basic.frag.dxil"]:
    copyFile("../nuigi/assets/" & shader, "bin/assets/" & shader)

proc prepareAccessKit(toolchain = "msvc"): string =
  if not accessKit:
    return ""
  when not defined(windows):
    quit "--access-kit is currently only supported on Windows."
  let libraryDir = "../nuigi/vendor/accesskit-c/lib/windows/x86_64/" &
    toolchain & "/shared"
  copyFile(libraryDir / "accesskit.dll", "bin/accesskit.dll")
  result = " -d:nuiAccessKit --passL:-L" & libraryDir

proc buildApp(extraFlags = "", executable = appExe) =
  prepareAppAssets()
  let accessKitFlags = prepareAccessKit()
  let iconFlag = compileIconResource()
  runCommand("nim c --cc:clang --path:src --path:" & nuigiSrc &
    " --path:" & nuigiFreeType &
    " --path:" & nuigiHarfBuzz &
    " --threads:on -d:sdl3 -d:freetypeStatic -d:nuiNoHarfbuzz -d:nuiDebug" &
    " -d:nuigiProfiler" & accessKitFlags & extraFlags & " " &
    passthroughArgs & iconFlag &
    " --passL:-L../nuigi/build --out:" & executable & " src/main.nim")

proc buildNimonyApp(command, executable, nimcache: string) =
  prepareAppAssets()
  let accessKitFlags = prepareAccessKit(
    if command == "l": "msvc" else: "mingw")
  let backendFlags = if command == "l": " -d:llvm" else: ""
  let freetypeLink = when defined(windows):
      " --passL:-L../nuigi/build/freetype_nimony_static"
    else: ""
  runCommand("nimony " & command & " -o:" & executable &
    " --nimcache:" & nimcache &
    " --path:src --path:" & nuigiSrc &
    " --path:" & nuigiFreeType &
    " --path:" & nuigiHarfBuzz &
    " -d:sdl3 -d:freetypeStatic -d:nuiNoHarfbuzz -d:nuiDebug" &
    backendFlags & freetypeLink & accessKitFlags & " " & passthroughArgs &
    " src/main.nim")

proc buildNimonyC() =
  buildNimonyApp("c", nimonyCExe, "build/nimcache-nimony")

proc buildNimonyN() =
  buildNimonyApp("n", nimonyNExe, "build/nimcache-nimony-n")

proc buildNimonyL() =
  buildNimonyApp("l", nimonyLExe, "build/nimcache-nimony-llvm")

proc buildWasm() =
  const sdlLibrary = "../nuigi/build/sdl3_wasm/libSDL3.a"
  if not fileExists(sdlLibrary):
    quit "Missing " & sdlLibrary &
      ". Build SDL3 with Emscripten in the Nuigi checkout first."
  createDir("build")
  var command = "nim c -d:wasm -d:sdl3 -d:freetypeStatic -d:nuiNoHarfbuzz" &
    " --path:src --path:" & nuigiSrc &
    " --path:" & nuigiFreeType & " --path:" & nuigiHarfBuzz &
    " --passL:-L../nuigi/build/sdl3_wasm --passL:-lSDL3"
  when defined(windows):
    var sdk = getEnv("EMSDK")
    if sdk.len == 0:
      for candidate in ["emsdk", "../emsdk", "C:\\dev\\emsdk", "C:\\emsdk"]:
        if fileExists(candidate / "emsdk_env.bat"):
          sdk = candidate
          break
    if sdk.len > 0:
      let envScript = sdk / "emsdk_env.bat"
      if not fileExists(envScript):
        quit "Missing Emscripten environment script: " & envScript
      command = "set \"EMSDK_QUIET=1\" && call " &
        quoteShell(envScript) & " && " & command
    elif findExe("emcc.bat").len == 0:
      quit "Emscripten not found. Set EMSDK or activate emsdk_env.bat first."
  else:
    if findExe("emcc").len == 0:
      quit "Emscripten not found. Activate emsdk_env.sh first."
  command.add " " & passthroughArgs & " src/main.nim"
  when defined(windows):
    command = quoteShell(getEnv("COMSPEC", "cmd.exe")) &
      " /d /s /c \"" & command & "\""
  runCommand(command)
  writeFile("build/nprof.html",
    readFile("../nuigi/assets/nuigi-demo.html")
      .replace("nuigi-demo", "nprof"))
  copyFile("assets/nprof.ico", "build/favicon.ico")

proc runWasm() =
  buildWasm()
  let python = findExe("python")
  if python.len == 0:
    quit "Python not found. Install Python and add it to PATH."
  const serverScript = """
import functools
import http.server
import webbrowser

handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory="build")
with http.server.ThreadingHTTPServer(("127.0.0.1", 8000), handler) as server:
    url = "http://127.0.0.1:8000/nprof.html"
    print("Serving " + url + " (Ctrl+C to stop)", flush=True)
    if not webbrowser.open(url):
        print("Could not open the default browser; open the URL manually.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
"""
  runCommand(quoteShell(python) & " -u -c " & quoteShell(serverScript))

proc runNimonyC() =
  runExecutable(nimonyCExe)

proc runNimonyN() =
  runExecutable(nimonyNExe)

proc runNimonyL() =
  runExecutable(nimonyLExe)

proc runTests() =
  createDir("bin")
  for name in ["test_profile_session", "test_event_file", "test_perf",
      "test_chrome_trace", "test_app_icon"]:
    runCommand("nim c -r --hints:off --path:src --path:" & nuigiSrc &
      " " & passthroughArgs & " --out:bin/" & name &
      ".exe tests/" & name & ".nim")
  runCommand("nim c -r --hints:off --cc:clang --path:src --path:" & nuigiSrc &
    " --path:" & nuigiFreeType & " --path:" & nuigiHarfBuzz &
    " --threads:on -d:sdl3 -d:freetypeStatic -d:nuiNoHarfbuzz" &
    " --passL:-L../nuigi/build " & passthroughArgs &
    " --out:bin/test_desktop_drop.exe tests/test_desktop_drop.nim")
  runCommand("nim c -r --hints:off --path:src --path:lib --path:" & nuigiSrc &
    " -d:perfProfiler " & passthroughArgs &
    " --out:bin/test_perf_profiler.exe tests/test_perf_profiler.nim")
  runCommand("nim c -r --hints:off --path:src --path:" & nuigiSrc &
    " --path:" & nuigiFreeType & " --path:" & nuigiHarfBuzz &
    " -d:nuiNoHarfbuzz " & passthroughArgs &
    " --out:bin/test_perf_charts.exe tests/test_perf_charts.nim")

proc runDemo() =
  createDir("bin")
  runCommand("nim c -d:release --hints:off --path:src --path:" & nuigiSrc &
    " " & passthroughArgs &
    " --out:bin/demo-recorder.exe tools/demo_recorder.nim")

proc main() =
  createDir("bin")
  if paramCount() == 0:
    echo "Usage: nim c -r build.nim <command> [--access-kit] [compiler arguments]"
    echo "Commands: nim2, nimony-c, nimony-n, nimony-l, wasm,"
    echo "          run-nim2, run-nimony-c, run-nimony-n, run-nimony-l, run-wasm,"
    echo "          perf-profiled, run-perf-profiled, test, demo, icon"
    echo "Options: --access-kit enables AccessKit for Windows desktop builds."
    quit(1)

  if paramCount() > 1:
    var compilerArgs: seq[string]
    for arg in commandLineParams()[1 .. ^1]:
      if arg == "--access-kit":
        accessKit = true
      else:
        compilerArgs.add(arg)
    passthroughArgs = compilerArgs.join(" ")

  if accessKit and paramStr(1) in ["wasm", "run-wasm", "all"]:
    quit "--access-kit requires a Windows desktop build command; WebAssembly is not supported."

  case paramStr(1)
  of "nim2":
    buildApp()
  of "nimony-c":
    buildNimonyC()
  of "nimony-n":
    buildNimonyN()
  of "nimony-l":
    buildNimonyL()
  of "wasm":
    buildWasm()
  of "run-wasm":
    runWasm()
  of "run-nim2":
    runExecutable(appExe)
  of "run-nimony-c":
    runNimonyC()
  of "run-nimony-n":
    runNimonyN()
  of "run-nimony-l":
    runNimonyL()
  of "perf-profiled":
    buildApp(" -d:perfProfiler", perfProfiledExe)
  of "run-perf-profiled":
    runExecutable(perfProfiledExe)
  of "test":
    runTests()
  of "demo":
    runDemo()
  of "icon":
    createDir("bin")
    runCommand("nim c -r --hints:off --path:src " & passthroughArgs &
      " -o:bin/make-icon.exe" &
      " src/memory_profiler/app_icon.nim")
  of "all":
    buildApp()
    buildNimonyC()
    buildNimonyN()
    buildNimonyL()
    buildWasm()
  else:
    echo "Unknown command: ", paramStr(1)
    quit(1)

main()

switch("os", "linux")
switch("cpu", "wasm32")
switch("cc", "clang")

when defined(windows):
  switch("clang.exe", "emcc.bat")
  switch("clang.linkerexe", "emcc.bat")
  switch("clang.cpp.exe", "emcc.bat")
  switch("clang.cpp.linkerexe", "emcc.bat")
else:
  switch("clang.exe", "emcc")
  switch("clang.linkerexe", "emcc")
  switch("clang.cpp.exe", "emcc")
  switch("clang.cpp.linkerexe", "emcc")

switch("mm", "arc")
switch("exceptions", "goto")
switch("define", "noSignalHandler")
switch("threads", "off")
switch("define", "emscripten")
switch("nimcache", "build/nimcache-wasm")
switch("out", "build/nprof.js")
switch("passL", "-sSTANDALONE_WASM=0 -sERROR_ON_UNDEFINED_SYMBOLS=0" &
  " -g -gsource-map" &
  " -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=134217728" &
  " -sMAXIMUM_MEMORY=4294967296")

import std/unittest
import memory_profiler/app_icon

suite "desktop app icon":
  test "icon pixels have a transparent corner and allocation bars":
    let pixels = appIconPixels(appIconSize)
    check pixels.len == appIconSize * appIconSize * 4
    check pixels[3] == 0
    var hasAccent = false
    for offset in countup(0, pixels.len - 4, 4):
      if pixels[offset + 1] > 180 and pixels[offset + 2] > 140:
        hasAccent = true
    check hasAccent

  test "committed .ico matches the generator and includes all sizes":
    let ico = encodeIco(appIconFileSizes)
    check ico[0 .. 5] == "\0\0\1\0" & char(appIconFileSizes.len) & "\0"
    check ico.len == readFile(appIconPath).len
    check readFile(appIconPath) == ico

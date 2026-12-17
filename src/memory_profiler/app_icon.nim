## Memory Profiler icon: a rising allocation chart on a dark rounded square.
## The same pixels are used by the window and to generate the embedded exe icon.
import std/[assertions, math]

const
  appIconSize* = 32
  appIconFileSizes* = [16, 20, 24, 32, 40, 48, 64, 256]
  appIconPath* = "assets/memory-profiler.ico"

func appIconPixels*(size: int): seq[uint8] =
  ## Straight-alpha RGBA32 pixels, top row first.
  result = newSeq[uint8](size * size * 4)
  const barHeights = [0.34'f32, 0.52'f32, 0.72'f32, 0.94'f32]
  let scale = size.float32
  for y in 0 ..< size:
    for x in 0 ..< size:
      let u = (x.float32 + 0.5'f32) / scale
      let v = (y.float32 + 0.5'f32) / scale
      let corner = hypot(max(abs(u - 0.5'f32) - 0.3'f32, 0),
        max(abs(v - 0.5'f32) - 0.3'f32, 0))
      let alpha = clamp((0.2'f32 - corner) * scale + 0.5'f32, 0, 1)
      var color = [0.06'f32, 0.08'f32, 0.12'f32]
      let bar = int((u - 0.16'f32) / 0.18'f32)
      if u >= 0.16'f32 and bar in 0 ..< barHeights.len and
          (u - 0.16'f32) - bar.float32 * 0.18'f32 < 0.12'f32 and
          v >= 0.75'f32 - barHeights[bar] * 0.55'f32 and v < 0.75'f32:
        color = [0.25'f32, 0.82'f32, 0.72'f32]
      let offset = (y * size + x) * 4
      for channel in 0..2:
        result[offset + channel] = uint8(color[channel] * 255)
      result[offset + 3] = uint8(alpha * 255)

func addLe(data: var string, value: uint32, bytes: int) =
  for i in 0 ..< bytes:
    data.add char((value shr (8 * i)) and 0xff)

func encodeIco*(sizes: openArray[int]): string =
  ## Builds a Windows .ico with one 32-bit BGRA DIB image per size (1-256).
  result = ""
  var images: seq[string] = @[]
  for size in sizes:
    assert size in 1..256, "ICO image sizes must be 1-256"
    let pixels = appIconPixels(size)
    var image = ""
    image.addLe(40, 4)
    image.addLe(size.uint32, 4)
    image.addLe(uint32(size * 2), 4)
    image.addLe(1, 2)
    image.addLe(32, 2)
    image.addLe(0, 4)
    image.addLe(uint32(size * size * 4), 4)
    for _ in 0 ..< 4:
      image.addLe(0, 4)
    for row in countdown(size - 1, 0):
      for x in 0 ..< size:
        let offset = (row * size + x) * 4
        for channel in [2, 1, 0, 3]:
          image.add char(pixels[offset + channel])
    let maskStride = ((size + 31) div 32) * 4
    image.add newString(maskStride * size)
    images.add image
  result.addLe(0, 2)
  result.addLe(1, 2)
  result.addLe(sizes.len.uint32, 2)
  var offset = 6 + 16 * sizes.len
  for i, size in sizes:
    result.add char(if size == 256: 0 else: size)
    result.add char(if size == 256: 0 else: size)
    result.addLe(0, 2)
    result.addLe(1, 2)
    result.addLe(32, 2)
    result.addLe(images[i].len.uint32, 4)
    result.addLe(offset.uint32, 4)
    offset += images[i].len
  for image in images:
    result.add image

when isMainModule:
  import std/os
  let path = if paramCount() > 0: paramStr(1) else: appIconPath
  createDir(path.parentDir)
  writeFile(path, encodeIco(appIconFileSizes))
  echo "Wrote ", path

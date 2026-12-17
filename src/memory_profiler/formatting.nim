import std/strutils

proc formatBytes*(bytes: int): string =
  let value = max(0.0, bytes.float64)
  if value >= 1024.0 * 1024.0 * 1024.0:
    formatFloat(value / (1024.0 * 1024.0 * 1024.0), ffDecimal, 2) & " GB"
  elif value >= 1024.0 * 1024.0:
    formatFloat(value / (1024.0 * 1024.0), ffDecimal, 2) & " MB"
  elif value >= 1024.0:
    formatFloat(value / 1024.0, ffDecimal, 1) & " KB"
  else:
    $max(0, bytes) & " B"

proc formatSignedBytes*(bytes: int): string =
  let sign = if bytes < 0: "-" else: "+"
  sign & formatBytes(abs(bytes))

proc formatSeconds*(seconds: float64): string =
  formatFloat(seconds, ffDecimal, 1) & " s"

proc formatRate*(perSecond: float64): string =
  formatFloat(perSecond, ffDecimal, 1) & "/s"

proc formatSignedRate*(perSecond: float64): string =
  (if perSecond < 0: "-" else: "+") & formatRate(abs(perSecond))

proc formatSignedCount*(count: int): string =
  (if count < 0: "-" else: "+") & $abs(count)

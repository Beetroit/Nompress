import std/os
when defined(windows):
  import std/strutils

type
  FfmpegPaths* = object
    ffmpeg*: string
    ffprobe*: string
    svtAv1EncApp*: string
    vship*: string
    found*: bool

proc exeSuffix(): string {.inline.} =
  when defined(windows): ".exe" else: ""

proc findAdjacent(baseName: string): string =
  let appDir = getAppDir()
  let binName = baseName & exeSuffix()
  for candidate in [
    appDir / binName,
    appDir / "bin" / binName,
    appDir / "tools" / binName,
    appDir / "ffmpeg" / binName,
    appDir / "ffmpeg" / "bin" / binName,
  ]:
    if fileExists(candidate):
      return candidate
  return ""

when defined(windows):
  proc findInWinget(exeName: string): string =
    let localApp = getEnv("LOCALAPPDATA")
    if localApp.len == 0:
      return ""
    let wingetDir = localApp / "Microsoft" / "WinGet" / "Packages"
    if not dirExists(wingetDir):
      return ""
    for kind, pkgDir in walkDir(wingetDir):
      if kind == pcDir and "FFmpeg" in pkgDir:
        for path in walkDirRec(pkgDir):
          if path.toLowerAscii().endsWith("\\" & exeName.toLowerAscii()):
            return path
    return ""

proc locateOptionalTool(names: openArray[string]): string =
  for n in names:
    let adj = findAdjacent(n)
    if adj.len > 0:
      return adj
    let p = findExe(n)
    if p.len > 0:
      return p
  return ""

proc locateFfmpeg*(): FfmpegPaths =
  # Prefer portable bundled binaries next to vidtool first (zero-install sharing)
  result.ffmpeg = findAdjacent("ffmpeg")
  result.ffprobe = findAdjacent("ffprobe")

  if result.ffmpeg.len == 0:
    result.ffmpeg = findExe("ffmpeg")
  if result.ffprobe.len == 0:
    result.ffprobe = findExe("ffprobe")

  when defined(windows):
    # Prefer the real binary over WinGet Links shims (shims can stall redirected pipes)
    if result.ffmpeg.len == 0 or ("\\WinGet\\Links\\" in result.ffmpeg):
      let realFfmpeg = findInWinget("ffmpeg.exe")
      if realFfmpeg.len > 0:
        result.ffmpeg = realFfmpeg

    if result.ffprobe.len == 0 or ("\\WinGet\\Links\\" in result.ffprobe):
      let realFfprobe = findInWinget("ffprobe.exe")
      if realFfprobe.len > 0:
        result.ffprobe = realFfprobe

    if result.ffmpeg.len == 0:
      for candidate in [
        r"C:\ffmpeg\bin\ffmpeg.exe",
        getEnv("ProgramFiles") / "ffmpeg" / "bin" / "ffmpeg.exe",
      ]:
        if fileExists(candidate):
          result.ffmpeg = candidate
          break
  else:
    if result.ffmpeg.len == 0:
      for candidate in [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
        "/snap/bin/ffmpeg",
      ]:
        if fileExists(candidate):
          result.ffmpeg = candidate
          break

  if result.ffprobe.len == 0 and result.ffmpeg.len > 0:
    let sibling = result.ffmpeg.parentDir() / ("ffprobe" & exeSuffix())
    if fileExists(sibling):
      result.ffprobe = sibling

  # Optional power-user drop-ins (SVT-AV1-PSYEX / SVT-AV1-HDR / GPU Vship SSIMULACRA2)
  result.svtAv1EncApp = locateOptionalTool([
    "SvtAv1EncApp-psyex", "SvtAv1EncApp-hdr", "SvtAv1EncApp-psy", "SvtAv1EncApp"
  ])
  result.vship = locateOptionalTool(["FFVship", "ffvship", "vship"])

  result.found = result.ffmpeg.len > 0 and result.ffprobe.len > 0

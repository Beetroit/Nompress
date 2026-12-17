import std/[os, strutils]

type
  FfmpegPaths* = object
    ffmpeg*: string
    ffprobe*: string
    found*: bool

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

proc locateFfmpeg*(): FfmpegPaths =
  result.ffmpeg = findExe("ffmpeg")
  result.ffprobe = findExe("ffprobe")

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

  if result.ffprobe.len == 0 and result.ffmpeg.len > 0:
    let sibling = result.ffmpeg.parentDir() / "ffprobe.exe"
    if fileExists(sibling):
      result.ffprobe = sibling

  result.found = result.ffmpeg.len > 0 and result.ffprobe.len > 0

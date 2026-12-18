import std/[os, osproc, streams, json, strutils]
import types, ffmpeg_locate

proc parseFraction(s: string): float =
  let parts = s.split('/')
  if parts.len == 2:
    try:
      let num = parseFloat(parts[0])
      let den = parseFloat(parts[1])
      if den > 0.0:
        return num / den
    except ValueError:
      return 0.0
  try:
    return parseFloat(s)
  except ValueError:
    return 0.0

proc parseInt64Safe(node: JsonNode, key: string, defaultVal = 0'i64): int64 =
  if node.kind == JObject and node.hasKey(key):
    let v = node[key]
    case v.kind
    of JInt: return v.getBiggestInt()
    of JString:
      try: return parseBiggestInt(v.getStr())
      except ValueError: return defaultVal
    else: return defaultVal
  return defaultVal

proc parseFloatSafe(node: JsonNode, key: string, defaultVal = 0.0): float =
  if node.kind == JObject and node.hasKey(key):
    let v = node[key]
    case v.kind
    of JFloat: return v.getFloat()
    of JInt: return float(v.getBiggestInt())
    of JString:
      try: return parseFloat(v.getStr())
      except ValueError: return defaultVal
    else: return defaultVal
  return defaultVal

proc inferBitDepth(pixFmt: string, rawBits: int): int =
  if rawBits >= 8:
    return rawBits
  let p = pixFmt.toLowerAscii()
  if "12" in p: return 12
  if "10" in p or "p010" in p or "p210" in p: return 10
  return 8

proc probeFfmpegCaps*(paths: FfmpegPaths): FfmpegCaps =
  result.svtAv1EncApp = paths.svtAv1EncApp
  result.vshipPath = paths.vship

  proc runOut(args: seq[string]): string =
    try:
      let p = startProcess(paths.ffmpeg, args = args, options = {poStdErrToStdOut})
      var lines: seq[string] = @[]
      var line = ""
      while p.outputStream().readLine(line):
        lines.add(line)
      discard p.waitForExit()
      p.close()
      return lines.join("\n")
    except OSError:
      return ""

  let filters = runOut(@["-nostdin", "-hide_banner", "-filters"])
  result.hasXpsnr = " xpsnr " in filters
  result.hasVmaf = " libvmaf " in filters
  result.hasScdet = " scdet " in filters
  result.hasMpdecimate = " mpdecimate " in filters
  result.hasZscale = " zscale " in filters

  let encoders = runOut(@["-nostdin", "-hide_banner", "-encoders"])
  result.hasOpus = " libopus " in encoders
  result.hasAacMf = " aac_mf " in encoders
  result.hasAacAt = " aac_at " in encoders

proc probeVideo*(ffprobePath, videoPath: string): tuple[ok: bool, info: VideoInfo, err: string] =
  if not fileExists(videoPath):
    return (false, VideoInfo(), "File not found: " & videoPath)

  var info = VideoInfo(path: videoPath, bitDepth: 8)
  try:
    info.fileSizeBytes = getFileSize(videoPath)
  except OSError as e:
    return (false, VideoInfo(), "Cannot read file size: " & e.msg)

  let args = @[
    "-v", "quiet",
    "-print_format", "json",
    "-show_format",
    "-show_streams",
    videoPath
  ]

  let p = startProcess(
    ffprobePath,
    args = args,
    options = {poStdErrToStdOut}
  )
  var lines: seq[string] = @[]
  var line = ""
  let strm = p.outputStream()
  while strm.readLine(line):
    lines.add(line)
  let exitCode = p.waitForExit()
  p.close()
  let output = lines.join("\n")

  if exitCode != 0:
    return (false, VideoInfo(), "ffprobe failed (exit " & $exitCode & "): " & output.strip())

  var root: JsonNode
  try:
    root = parseJson(output)
  except JsonParsingError as e:
    return (false, VideoInfo(), "Failed to parse ffprobe JSON: " & e.msg)

  if root.hasKey("format"):
    let fmt = root["format"]
    info.durationSec = parseFloatSafe(fmt, "duration", 0.0)
    info.containerBitrateBps = parseInt64Safe(fmt, "bit_rate", 0'i64)
    let sz = parseInt64Safe(fmt, "size", 0'i64)
    if sz > 0:
      info.fileSizeBytes = sz

  var foundVideo = false
  if root.hasKey("streams") and root["streams"].kind == JArray:
    for stream in root["streams"]:
      let codecType = stream.getOrDefault("codec_type").getStr("")
      if codecType == "video" and not foundVideo:
        # Skip attached cover art pictures (mjpeg/png disposition)
        let disp = stream.getOrDefault("disposition")
        if disp != nil and disp.kind == JObject and parseInt64Safe(disp, "attached_pic", 0) == 1:
          continue
        foundVideo = true
        info.videoCodec = stream.getOrDefault("codec_name").getStr("unknown")
        info.videoPixFmt = stream.getOrDefault("pix_fmt").getStr("")
        let rawBits = int(parseInt64Safe(stream, "bits_per_raw_sample", 0))
        info.bitDepth = inferBitDepth(info.videoPixFmt, rawBits)
        info.colorSpace = stream.getOrDefault("color_space").getStr("")
        info.colorPrimaries = stream.getOrDefault("color_primaries").getStr("")
        info.colorTransfer = stream.getOrDefault("color_transfer").getStr("")
        info.colorRange = stream.getOrDefault("color_range").getStr("")
        info.isHdr = info.colorTransfer in ["smpte2084", "arib-std-b67"] or
                     info.colorPrimaries == "bt2020"
        info.width = int(parseInt64Safe(stream, "width", 0))
        info.height = int(parseInt64Safe(stream, "height", 0))
        info.videoBitrateBps = parseInt64Safe(stream, "bit_rate", 0'i64)
        let avgFps = parseFraction(stream.getOrDefault("avg_frame_rate").getStr("0"))
        let rFps = parseFraction(stream.getOrDefault("r_frame_rate").getStr("0"))
        info.fps = if avgFps > 0.0 and avgFps < 1000.0: avgFps else: rFps
        var vDur = parseFloatSafe(stream, "duration", 0.0)
        if vDur <= 0.0 and info.fps > 0.0:
          let nbFrames = parseInt64Safe(stream, "nb_frames", 0'i64)
          if nbFrames > 0:
            vDur = float(nbFrames) / info.fps
        info.videoDurationSec = vDur
        if info.durationSec <= 0.0:
          info.durationSec = vDur

        # Check rotation in tags or side_data_list
        if stream.hasKey("tags") and stream["tags"].kind == JObject:
          info.rotation = int(parseInt64Safe(stream["tags"], "rotate", 0))
        if info.rotation == 0 and stream.hasKey("side_data_list") and stream["side_data_list"].kind == JArray:
          for sd in stream["side_data_list"]:
            if sd.kind == JObject and sd.hasKey("rotation"):
              info.rotation = int(parseInt64Safe(sd, "rotation", 0))
              break
      elif codecType == "audio" and not info.hasAudio:
        info.hasAudio = true
        info.audioCodec = stream.getOrDefault("codec_name").getStr("unknown")
        info.audioBitrateBps = parseInt64Safe(stream, "bit_rate", 0'i64)
        info.audioDurationSec = parseFloatSafe(stream, "duration", 0.0)
      elif codecType == "subtitle":
        info.hasSubtitles = true

  if not foundVideo:
    return (false, VideoInfo(), "No video stream found in file.")

  if info.videoDurationSec <= 0.0:
    info.videoDurationSec = info.durationSec
  info.durationSec = max(info.durationSec, max(info.videoDurationSec, info.audioDurationSec))

  # Estimate video bitrate from file size & duration if stream header omitted it
  if info.videoBitrateBps <= 0 and info.durationSec > 0.0:
    let totalBps = int64(float(info.fileSizeBytes) * 8.0 / info.durationSec)
    if info.containerBitrateBps <= 0:
      info.containerBitrateBps = totalBps
    let audioBps = if info.hasAudio: (if info.audioBitrateBps > 0: info.audioBitrateBps else: 128_000'i64) else: 0'i64
    info.videoBitrateBps = max(100_000'i64, totalBps - audioBps)

  return (true, info, "")

import std/[os, osproc, streams, strutils, times, atomics]
import types, estimator, win32_api

type
  CancelFlag* = ptr Atomic[bool]

var gActiveFfmpegPid: Atomic[int]

proc killActiveEncodeProcess*() {.gcsafe.} =
  let pid = gActiveFfmpegPid.exchange(0)
  if pid > 0:
    let hProc = OpenProcess(PROCESS_TERMINATE, 0, DWORD(pid))
    if hProc != nil:
      discard TerminateProcess(hProc, 1)
      discard CloseHandle(hProc)

proc nvencPresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "p1"
  of spFast:     "p2"
  of spBalanced: "p4"
  of spQuality:  "p6"

proc x264PresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "ultrafast"
  of spFast:     "superfast"
  of spBalanced: "veryfast"
  of spQuality:  "medium"

proc qsvPresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "veryfast"
  of spFast:     "faster"
  of spBalanced: "fast"
  of spQuality:  "medium"

proc amfQualityArg(p: SpeedPreset): string =
  case p
  of spFastest, spFast: "speed"
  of spBalanced:        "balanced"
  of spQuality:         "quality"

proc buildScaleDims(info: VideoInfo, scale: ScaleOption): tuple[needed: bool, w: int, h: int] =
  case scale
  of soOriginal:
    return (false, info.width, info.height)
  of so1080p:
    if info.width <= 1920 and info.height <= 1080:
      return (false, info.width, info.height)
    let ratio = min(1920.0 / float(info.width), 1080.0 / float(info.height))
    var w = int(float(info.width) * ratio) and not 1
    var h = int(float(info.height) * ratio) and not 1
    return (true, max(2, w), max(2, h))
  of so720p:
    if info.width <= 1280 and info.height <= 720:
      return (false, info.width, info.height)
    let ratio = min(1280.0 / float(info.width), 720.0 / float(info.height))
    var w = int(float(info.width) * ratio) and not 1
    var h = int(float(info.height) * ratio) and not 1
    return (true, max(2, w), max(2, h))
  of soHalf:
    var w = (info.width div 2) and not 1
    var h = (info.height div 2) and not 1
    return (true, max(2, w), max(2, h))

proc buildFfmpegArgs*(info: VideoInfo, settings: EncodeSettings, useCudaOutputFormat = true): seq[string] =
  var args: seq[string] = @["-nostdin", "-hide_banner", "-loglevel", "error"]
  if settings.overwrite:
    args.add("-y")
  else:
    args.add("-n")

  let scaleInfo = buildScaleDims(info, settings.scale)
  let useCuda = settings.encoder.supportsCudaPipeline

  if useCuda:
    args.add(["-hwaccel", "cuda"])
    if useCudaOutputFormat:
      args.add(["-hwaccel_output_format", "cuda"])

  args.add(["-i", settings.inputPath])

  # Video filter (scaling)
  if scaleInfo.needed:
    if useCuda and useCudaOutputFormat:
      args.add(["-vf", "scale_cuda=" & $scaleInfo.w & ":" & $scaleInfo.h])
    else:
      args.add(["-vf", "scale=" & $scaleInfo.w & ":" & $scaleInfo.h])

  # Video codec & speed preset
  args.add(["-c:v", settings.encoder.codecName])
  let est = computeSizeEstimate(info, settings)

  case settings.encoder.backend
  of ebNvencH264, ebNvencHevc:
    args.add(["-preset", nvencPresetArg(settings.preset)])
    if settings.mode == cmQualityCq:
      args.add(["-rc", "vbr", "-cq", $clamp(settings.qualityValue, 1, 51), "-b:v", "0"])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-rc", "vbr", "-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.4)) & "k", "-bufsize", $(kbps * 2) & "k"])

  of ebQsvH264, ebQsvHevc:
    args.add(["-preset", qsvPresetArg(settings.preset)])
    if settings.mode == cmQualityCq:
      args.add(["-global_quality", $clamp(settings.qualityValue, 1, 51)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.4)) & "k"])

  of ebAmfH264, ebAmfHevc:
    args.add(["-quality", amfQualityArg(settings.preset)])
    if settings.mode == cmQualityCq:
      let qp = $clamp(settings.qualityValue, 1, 51)
      args.add(["-rc", "cqp", "-qp_i", qp, "-qp_p", qp])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-rc", "vbr_latency", "-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.4)) & "k"])

  of ebCpuX264, ebCpuX265:
    args.add(["-preset", x264PresetArg(settings.preset)])
    if settings.mode == cmQualityCq:
      args.add(["-crf", $clamp(settings.qualityValue, 0, 51)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.4)) & "k", "-bufsize", $(kbps * 2) & "k"])

  # Pixel format compatibility for CPU/non-CUDA output
  if not (useCuda and useCudaOutputFormat):
    args.add(["-pix_fmt", "yuv420p"])

  # Audio handling
  if not info.hasAudio or settings.audioMode == amNoAudio:
    args.add("-an")
  else:
    case settings.audioMode
    of amCopy:
      args.add(["-c:a", "copy"])
    of amAac128:
      args.add(["-c:a", "aac", "-b:a", "128k"])
    of amAac96:
      args.add(["-c:a", "aac", "-b:a", "96k"])
    of amNoAudio:
      args.add("-an")

  args.add(["-movflags", "+faststart", "-progress", "pipe:1", "-nostats", settings.outputPath])
  return args

proc runEncode*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  cancelFlag: CancelFlag,
  onProgress: proc(p: EncodeProgress) {.closure, gcsafe.}
): EncodeResult =
  let startTime = epochTime()
  let args = buildFfmpegArgs(info, settings, useCudaOutputFormat = true)

  let p = startProcess(
    ffmpegPath,
    args = args,
    options = {poStdErrToStdOut}
  )
  gActiveFfmpegPid.store(p.processID())

  var prog = EncodeProgress(totalDurationSec: info.durationSec)
  var lastSpeedSum = 0.0
  var speedCount = 0
  var errLines: seq[string] = @[]

  let strm = p.outputStream()
  var line = ""
  while strm.readLine(line):
    if cancelFlag != nil and cancelFlag[].load():
      p.terminate()
      discard p.waitForExit()
      p.close()
      prog.cancelled = true
      onProgress(prog)
      return EncodeResult(
        success: false,
        cancelled: true,
        outputPath: settings.outputPath,
        elapsedSec: epochTime() - startTime,
        errorMsg: "Cancelled by user."
      )

    let eqIdx = line.find('=')
    if eqIdx > 0:
      let key = line[0 ..< eqIdx].strip()
      let val = line[eqIdx + 1 .. ^1].strip()
      case key
      of "out_time_us":
        try:
          let us = parseBiggestInt(val)
          if us >= 0:
            prog.outTimeSec = float(us) / 1_000_000.0
            if info.durationSec > 0.0:
              prog.pct = clamp((prog.outTimeSec / info.durationSec) * 100.0, 0.0, 100.0)
        except ValueError:
          discard
      of "fps":
        try: prog.fps = parseFloat(val)
        except ValueError: discard
      of "speed":
        var s = val
        if s.endsWith("x"): s = s[0 ..< ^1]
        try:
          let sp = parseFloat(s)
          if sp > 0.0:
            prog.speedX = sp
            lastSpeedSum += sp
            inc speedCount
        except ValueError:
          discard
      of "total_size":
        try: prog.currentSizeBytes = parseBiggestInt(val)
        except ValueError: discard
      of "progress":
        if prog.speedX > 0.0 and info.durationSec > prog.outTimeSec:
          prog.etaSec = (info.durationSec - prog.outTimeSec) / prog.speedX
        if val == "end":
          prog.pct = 100.0
          prog.finished = true
        onProgress(prog)
      else:
        discard
    else:
      if line.strip().len > 0:
        errLines.add(line.strip())

  let exitCode = p.waitForExit()
  gActiveFfmpegPid.store(0)
  p.close()
  let elapsed = epochTime() - startTime

  if cancelFlag != nil and cancelFlag[].load():
    return EncodeResult(
      success: false,
      cancelled: true,
      outputPath: settings.outputPath,
      elapsedSec: elapsed,
      errorMsg: "Cancelled by user."
    )

  if exitCode != 0:
    let errText = if errLines.len > 0: errLines.join("\n") else: "FFmpeg exited with code " & $exitCode
    return EncodeResult(
      success: false,
      cancelled: false,
      outputPath: settings.outputPath,
      elapsedSec: elapsed,
      errorMsg: errText
    )

  var outSize = 0'i64
  if fileExists(settings.outputPath):
    outSize = getFileSize(settings.outputPath)

  return EncodeResult(
    success: true,
    cancelled: false,
    outputPath: settings.outputPath,
    outputSizeBytes: outSize,
    elapsedSec: elapsed,
    avgSpeedX: if speedCount > 0: lastSpeedSum / float(speedCount) else: 0.0,
    errorMsg: ""
  )

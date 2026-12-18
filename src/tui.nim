import std/[os, strutils, strformat, math, atomics]
import types, ffmpeg_locate, probe, estimator, encoder

proc promptLine(msg: string, defaultVal = ""): string =
  if defaultVal.len > 0:
    stdout.write(&"{msg} [{defaultVal}]: ")
  else:
    stdout.write(&"{msg}: ")
  stdout.flushFile()
  let line = stdin.readLine().strip()
  if line.len == 0:
    return defaultVal
  return line

proc promptChoice(title: string, options: seq[string], defaultIdx = 0): int =
  echo ""
  echo title
  for i, opt in options:
    let marker = if i == defaultIdx: "*" else: " "
    echo &"  {marker}[{i + 1}] {opt}"
  while true:
    let raw = promptLine("Select number", $(defaultIdx + 1))
    try:
      let n = parseInt(raw)
      if n >= 1 and n <= options.len:
        return n - 1
    except ValueError:
      discard
    echo "  Invalid choice, try again."

proc printVideoSummary*(info: VideoInfo) =
  echo ""
  echo "=== Video Info ==="
  echo &"  File:       {info.path}"
  echo &"  Size:       {formatBytes(info.fileSizeBytes)}"
  echo &"  Duration:   {formatDuration(info.durationSec)}"
  let hdrTag = if info.isHdr: " [HDR " & info.colorTransfer & "]" else: ""
  echo &"  Resolution: {info.width}x{info.height} @ {info.fps:.2f} fps ({info.bitDepth}-bit{hdrTag})"
  echo &"  Video:      {info.videoCodec} ({formatBitrate(info.videoBitrateBps)})"
  if info.hasAudio:
    echo &"  Audio:      {info.audioCodec} ({formatBitrate(info.audioBitrateBps)})"
  else:
    echo "  Audio:      none"

proc renderProgressBar(p: EncodeProgress) =
  let width = 26
  let filled = clamp(int(p.pct / 100.0 * float(width)), 0, width)
  let bar = "#".repeat(filled) & "-".repeat(width - filled)
  let fpsInt = int(round(p.fps))
  let detail = if p.statusDetail.len > 0: " | " & p.statusDetail else: ""
  stdout.write(&"\r[{bar}] {p.pct:5.1f}% | {fpsInt:4d} fps | {p.speedX:5.2f}x | ETA {formatDuration(p.etaSec)} | {formatBytes(p.currentSizeBytes)}{detail}      ")
  stdout.flushFile()

proc formatEstimateLine*(origBytes: int64, est: SizeEstimate): string =
  if est.isSampled:
    let extra = if est.sampledCq > 0: &", CQ {est.sampledCq}" else: ""
    return &"~{formatBytes(est.estimatedBytes)} ({est.savingsPct:.1f}% smaller, sampled{extra})"
  elif est.minEstimatedBytes > 0 and est.minEstimatedBytes < int64(float(est.maxEstimatedBytes) * 0.85):
    let loSav = int(round((1.0 - float(est.maxEstimatedBytes) / float(max(1'i64, origBytes))) * 100.0))
    let hiSav = int(round((1.0 - float(est.minEstimatedBytes) / float(max(1'i64, origBytes))) * 100.0))
    return &"{formatBytes(est.minEstimatedBytes)} - {formatBytes(est.maxEstimatedBytes)} ({loSav}%-{hiSav}% smaller)"
  else:
    let prefix = if est.isExact: "" else: "~"
    return &"{prefix}{formatBytes(est.estimatedBytes)} ({est.savingsPct:.1f}% smaller)"

proc executeWithProgress*(paths: FfmpegPaths, info: VideoInfo, settings: EncodeSettings): int =
  var cancelFlag: Atomic[bool]
  cancelFlag.store(false)

  setControlCHook(proc() {.noconv.} =
    killActiveEncodeProcess()
    quit(130)
  )

  let est = computeSizeEstimate(info, settings)
  echo ""
  echo &"Profile:          {$settings.profile}"
  echo &"Current Size:     {formatBytes(info.fileSizeBytes)}"
  echo &"Estimated Output: {formatEstimateLine(info.fileSizeBytes, est)}"
  echo &"Encoder:          {settings.encoder.displayName} [{settings.encoder.deviceLabel}]"
  echo &"Output File:      {settings.outputPath}"
  let warn = tradeoffWarnings(settings)
  if warn.len > 0:
    echo &"Note:             {warn}"
  echo ""

  let res = runEncode(
    paths.ffmpeg,
    info,
    settings,
    addr cancelFlag,
    proc(p: EncodeProgress) =
      renderProgressBar(p),
    ffprobePath = paths.ffprobe
  )
  echo ""

  if res.success:
    let actualSavings = if info.fileSizeBytes > 0:
      (1.0 - float(res.outputSizeBytes) / float(info.fileSizeBytes)) * 100.0
    else: 0.0
    echo &"Done in {res.elapsedSec:.1f}s (avg {res.avgSpeedX:.2f}x)!"
    echo &"Final Size: {formatBytes(res.outputSizeBytes)} ({actualSavings:.1f}% smaller) -> {res.outputPath}"
    var details: seq[string] = @[]
    if res.chosenCq > 0: details.add("CQ " & $res.chosenCq)
    if res.caeUsed: details.add("Per-Scene CAE")
    details.add("Content: " & $res.detectedContent)
    if res.verifiedScore > 0.0:
      details.add(&"Verified {metricShortName(res.verifiedMetric)}: {res.verifiedScore:.2f}")
    echo "Scorecard:  " & details.join(" | ")
    if res.bloatWarning.len > 0:
      echo "NOTE:       " & res.bloatWarning
    return 0
  else:
    stderr.writeLine("Error: " & res.errorMsg)
    return 1

proc runInteractiveTui*(paths: FfmpegPaths, caps: FfmpegCaps, encoders: seq[EncoderDevice], initialFile = ""): int =
  echo "==================================================="
  echo "  VidTool v2 - Cross-Platform Video Optimizer (TUI)"
  echo "==================================================="
  if caps.svtAv1EncApp.len > 0:
    echo "  Drop-in detected: " & extractFilename(caps.svtAv1EncApp)
  if caps.vshipPath.len > 0:
    echo "  Drop-in detected: " & extractFilename(caps.vshipPath) & " (GPU SSIMULACRA2)"

  var inputPath = initialFile
  while inputPath.len == 0 or not fileExists(inputPath):
    inputPath = promptLine("Enter path to input video").strip(chars = {'"', '\''})
    if not fileExists(inputPath):
      echo "  File not found: " & inputPath

  let probeRes = probeVideo(paths.ffprobe, inputPath)
  if not probeRes.ok:
    stderr.writeLine("Failed to probe video: " & probeRes.err)
    return 1

  let info = probeRes.info
  printVideoSummary(info)

  var profOptions: seq[string] = @[]
  for p in SmartProfile: profOptions.add($p)
  let profIdx = promptChoice("Select Smart Profile:", profOptions, 0)
  let chosenProf = SmartProfile(profIdx)

  var settings = EncodeSettings(
    inputPath: inputPath,
    outputPath: defaultOutputPath(inputPath),
    encoder: encoders[0],
    mode: cmAutoPerceptual,
    perceptualTarget: 41.5,
    metric: qmXpsnr,
    reductionPct: 70.0,
    qualityValue: 26,
    targetBitrateKbps: 5000,
    targetSizeMb: 25.0,
    scale: soOriginal,
    fpsOption: foOriginal,
    preset: spQuality,
    audioMode: amCopy,
    contentType: ctAuto,
    bitDepth: bdAuto,
    enableCae: false,
    enableDedup: false,
    verifyQuality: true,
    noBloatGuard: true,
    overwrite: true,
    ffmpegCaps: caps
  )
  applySmartProfile(chosenProf, encoders, settings)

  if chosenProf == profCustom:
    var encOptions: seq[string] = @[]
    for e in encoders:
      encOptions.add(&"{e.displayName} [{e.deviceLabel}]")
    let encIdx = promptChoice("Select Hardware / Encoder:", encOptions, 0)
    settings.encoder = encoders[encIdx]

    var modeOptions: seq[string] = @[]
    for m in CompressionMode: modeOptions.add($m)
    let modeIdx = promptChoice("Select Compression Mode:", modeOptions, 0)
    settings.mode = CompressionMode(modeIdx)

    case settings.mode
    of cmAutoPerceptual:
      var metricOpts = @[$qmXpsnr]
      if caps.hasVmaf: metricOpts.add($qmVmaf)
      if caps.vshipPath.len > 0: metricOpts.add($qmSsimu2)
      let mIdx = promptChoice("Perceptual Metric:", metricOpts, 0)
      settings.metric = if mIdx == 0: qmXpsnr elif mIdx == 1 and caps.hasVmaf: qmVmaf else: qmSsimu2
      let defTgt = defaultTargetForMetric(settings.metric)
      let raw = promptLine(&"Target {metricShortName(settings.metric)} score", &"{defTgt:.1f}")
      try:
        let (lo, hi) = metricRange(settings.metric)
        settings.perceptualTarget = clamp(parseFloat(raw), lo, hi)
      except ValueError: discard
      let caeRaw = promptLine("Enable Per-Scene Adaptive CAE? (y/n)", "n").toLowerAscii()
      settings.enableCae = caeRaw in ["y", "yes"]
    of cmReductionPct:
      let raw = promptLine("Target reduction % (e.g. 70 = 70% smaller)", "70")
      try: settings.reductionPct = clamp(parseFloat(raw), 1.0, 98.0)
      except ValueError: discard
    of cmQualityCq:
      let raw = promptLine("Constant Quality CQ/CRF (lower=better)", "26")
      try: settings.qualityValue = clamp(parseInt(raw), 10, 58)
      except ValueError: discard
    of cmTargetBitrate:
      let raw = promptLine("Target video bitrate in kbps", "5000")
      try: settings.targetBitrateKbps = clamp(parseInt(raw), 80, 100_000)
      except ValueError: discard
    of cmTargetSizeMb:
      let defMb = max(5, int(float(info.fileSizeBytes) / (1024.0 * 1024.0) * 0.30))
      let raw = promptLine("Target output size in MB", $defMb)
      try: settings.targetSizeMb = max(1.0, parseFloat(raw))
      except ValueError: discard

    let scaleIdx = promptChoice("Resolution Scale:", @[$soOriginal, $so1080p, $so720p, $soHalf], 0)
    settings.scale = ScaleOption(scaleIdx)

    let fpsIdx = promptChoice("Frame Rate:", @[$foOriginal, $fo24, $fo15, $fo10], 0)
    settings.fpsOption = FpsOption(fpsIdx)

    var pOpts: seq[string] = @[]
    for sp in SpeedPreset: pOpts.add($sp)
    let presetIdx = promptChoice("Speed / Compression Preset:", pOpts, 3)
    settings.preset = SpeedPreset(presetIdx)

    var cOpts: seq[string] = @[]
    for ct in ContentType: cOpts.add($ct)
    settings.contentType = ContentType(promptChoice("Content Type:", cOpts, 0))

    var bdOpts: seq[string] = @[]
    for bd in BitDepthOption: bdOpts.add($bd)
    settings.bitDepth = BitDepthOption(promptChoice("Bit Depth:", bdOpts, 0))

    let dedupRaw = promptLine("Enable VFR Duplicate Frame Crusher (best for screen recordings)? (y/n)", "n").toLowerAscii()
    settings.enableDedup = dedupRaw in ["y", "yes"]

    if info.hasAudio:
      var aOpts: seq[string] = @[]
      for am in AudioMode: aOpts.add($am)
      settings.audioMode = AudioMode(promptChoice("Audio Mode:", aOpts, 0))
    else:
      settings.audioMode = amNoAudio

  let effBackend = if settings.encoder.workerBackends.len > 0: settings.encoder.workerBackends[0] else: settings.encoder.backend
  let ext = preferredExtFor(effBackend, settings.audioMode)
  settings.outputPath = defaultOutputPath(inputPath, "_compressed", ext)
  settings.outputPath = promptLine("Output path", settings.outputPath).strip(chars = {'"', '\''})

  var est = computeSizeEstimate(info, settings)
  while true:
    echo ""
    echo "=== Summary ==="
    echo &"  Profile:          {$settings.profile}"
    echo &"  Encoder:          {settings.encoder.displayName}"
    echo &"  Current Size:     {formatBytes(info.fileSizeBytes)}"
    echo &"  Estimated Output: {formatEstimateLine(info.fileSizeBytes, est)}"
    echo &"  Notes:            {est.note}"
    let confirm = promptLine("Start compression? (y=yes / s=sample+probe / n=abort)", "y").toLowerAscii()
    if confirm in ["s", "sample"]:
      echo "  Running perceptual / 3-slice sample..."
      let (ok, sEst, sErr) = runSampleEstimate(paths.ffmpeg, info, settings)
      if ok: est = sEst
      else: echo "  Sample failed: " & sErr
    elif confirm in ["y", "yes"]:
      break
    else:
      echo "Aborted."
      return 0

  return executeWithProgress(paths, info, settings)

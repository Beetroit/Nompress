import std/[os, strutils, strformat, atomics]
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

proc printVideoSummary(info: VideoInfo) =
  echo ""
  echo "=== Video Info ==="
  echo &"  File:       {info.path}"
  echo &"  Size:       {formatBytes(info.fileSizeBytes)}"
  echo &"  Duration:   {formatDuration(info.durationSec)}"
  echo &"  Resolution: {info.width}x{info.height} @ {info.fps:.2f} fps"
  echo &"  Video:      {info.videoCodec} ({formatBitrate(info.videoBitrateBps)})"
  if info.hasAudio:
    echo &"  Audio:      {info.audioCodec} ({formatBitrate(info.audioBitrateBps)})"
  else:
    echo "  Audio:      none"

proc renderProgressBar(p: EncodeProgress) =
  let width = 28
  let filled = clamp(int(p.pct / 100.0 * float(width)), 0, width)
  let bar = "#".repeat(filled) & "-".repeat(width - filled)
  stdout.write(&"\r[{bar}] {p.pct:5.1f}% | {p.fps:4.0f} fps | {p.speedX:5.2f}x | ETA {formatDuration(p.etaSec)} | {formatBytes(p.currentSizeBytes)}   ")
  stdout.flushFile()

proc executeWithProgress*(ffmpegPath: string, info: VideoInfo, settings: EncodeSettings): int =
  var cancelFlag: Atomic[bool]
  cancelFlag.store(false)

  setControlCHook(proc() {.noconv.} =
    killActiveEncodeProcess()
    quit(130)
  )

  let est = computeSizeEstimate(info, settings)
  let prefix = if est.isExact: "" else: "~"
  echo ""
  echo &"Current Size:     {formatBytes(info.fileSizeBytes)}"
  echo &"Estimated Output: {prefix}{formatBytes(est.estimatedBytes)} ({est.savingsPct:.1f}% smaller)"
  echo &"Encoder:          {settings.encoder.displayName} [{settings.encoder.deviceLabel}]"
  echo &"Output File:      {settings.outputPath}"
  echo ""

  let res = runEncode(
    ffmpegPath,
    info,
    settings,
    addr cancelFlag,
    proc(p: EncodeProgress) =
      renderProgressBar(p)
  )
  echo ""

  if res.success:
    let actualSavings = if info.fileSizeBytes > 0:
      (1.0 - float(res.outputSizeBytes) / float(info.fileSizeBytes)) * 100.0
    else: 0.0
    echo &"Done in {res.elapsedSec:.1f}s (avg {res.avgSpeedX:.2f}x)!"
    echo &"Final Size: {formatBytes(res.outputSizeBytes)} ({actualSavings:.1f}% smaller) -> {res.outputPath}"
    return 0
  else:
    stderr.writeLine("Error: " & res.errorMsg)
    return 1

proc runInteractiveTui*(paths: FfmpegPaths, encoders: seq[EncoderDevice], initialFile = ""): int =
  echo "========================================"
  echo "  VidTool - GPU Video Compressor (TUI)"
  echo "========================================"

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

  var encOptions: seq[string] = @[]
  for e in encoders:
    encOptions.add(&"{e.displayName} [{e.deviceLabel}]")
  let encIdx = promptChoice("Select Hardware / Encoder:", encOptions, 0)

  let modeOptions = @[
    $cmReductionPct,
    $cmQualityCq,
    $cmTargetBitrate,
    $cmTargetSizeMb
  ]
  let modeIdx = promptChoice("Select Compression Mode:", modeOptions, 0)

  var settings = EncodeSettings(
    inputPath: inputPath,
    outputPath: defaultOutputPath(inputPath),
    encoder: encoders[encIdx],
    mode: CompressionMode(modeIdx),
    reductionPct: 70.0,
    qualityValue: 26,
    targetBitrateKbps: 5000,
    targetSizeMb: 500.0,
    scale: soOriginal,
    preset: spFastest,
    audioMode: amCopy,
    overwrite: true
  )

  case settings.mode
  of cmReductionPct:
    let raw = promptLine("Target reduction % (e.g. 70 = 70% smaller)", "70")
    try: settings.reductionPct = clamp(parseFloat(raw), 1.0, 98.0)
    except ValueError: discard
  of cmQualityCq:
    let raw = promptLine("Constant Quality CQ/CRF (16=high, 26=balanced, 32=small)", "26")
    try: settings.qualityValue = clamp(parseInt(raw), 12, 48)
    except ValueError: discard
  of cmTargetBitrate:
    let raw = promptLine("Target video bitrate in kbps", "5000")
    try: settings.targetBitrateKbps = clamp(parseInt(raw), 100, 100_000)
    except ValueError: discard
  of cmTargetSizeMb:
    let defMb = max(10, int(float(info.fileSizeBytes) / (1024.0 * 1024.0) * 0.30))
    let raw = promptLine("Target output size in MB", $defMb)
    try: settings.targetSizeMb = max(1.0, parseFloat(raw))
    except ValueError: discard

  let scaleIdx = promptChoice("Resolution Scale:", @[
    $soOriginal, $so1080p, $so720p, $soHalf
  ], 0)
  settings.scale = ScaleOption(scaleIdx)

  let presetIdx = promptChoice("Speed Preset:", @[
    $spFastest, $spFast, $spBalanced, $spQuality
  ], 0)
  settings.preset = SpeedPreset(presetIdx)

  if info.hasAudio:
    let audioIdx = promptChoice("Audio Mode:", @[
      $amCopy, $amAac128, $amAac96, $amNoAudio
    ], 0)
    settings.audioMode = AudioMode(audioIdx)
  else:
    settings.audioMode = amNoAudio

  settings.outputPath = promptLine("Output path", settings.outputPath).strip(chars = {'"', '\''})

  let est = computeSizeEstimate(info, settings)
  let prefix = if est.isExact: "" else: "~"
  echo ""
  echo "=== Summary ==="
  echo &"  Current Size:     {formatBytes(info.fileSizeBytes)}"
  echo &"  Estimated Output: {prefix}{formatBytes(est.estimatedBytes)} ({est.savingsPct:.1f}% smaller)"
  echo &"  Notes:            {est.note}"
  let confirm = promptLine("Start compression? (y/n)", "y").toLowerAscii()
  if confirm notin ["y", "yes"]:
    echo "Aborted."
    return 0

  return executeWithProgress(paths.ffmpeg, info, settings)

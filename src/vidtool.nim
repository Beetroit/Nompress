import std/[os, strutils, strformat]
import types, ffmpeg_locate, probe, hardware, estimator, win32_api, win32_gui, tui

proc printHelp() =
  echo """
VidTool - Fast Local GPU Video Compressor (Windows GUI + TUI/CLI)

Usage:
  vidtool                         Launch native Windows GUI
  vidtool <video>                 Launch GUI pre-loaded with <video>
  vidtool --tui [video]           Launch interactive terminal UI (TUI)
  vidtool <video> [CLI options]   Compress directly via CLI

CLI Options:
  -o, --out <path>       Output file path (default: <input>_compressed.mp4)
  -e, --encoder <codec>  Encoder: h264_nvenc, hevc_nvenc, h264_qsv, h264_amf, libx264, libx265
  -r, --reduce <pct>     Target size reduction % (e.g. 70 = 70% smaller)
  -q, --cq <val>         Constant quality CQ/CRF (e.g. 26)
  -b, --bitrate <kbps>   Target video bitrate in kbps (e.g. 5000)
  -s, --size <mb>        Target output size in MB
  --scale <opt>          original | 1080p | 720p | half (default: original)
  --preset <opt>         fastest | fast | balanced | quality (default: fastest)
  --audio <opt>          copy | aac128 | aac96 | none (default: copy)
  --dry-run              Show current size & estimated output size without encoding
  -y, --overwrite        Overwrite output file if it exists (default: true)
  --gui                  Force GUI mode
  --tui                  Force interactive TUI mode
  -h, --help             Show this help
"""

proc hideConsoleIfStandalone() =
  # If launched by double-clicking in Explorer, only our process owns the console; hide it.
  var pids: array[4, DWORD]
  let count = GetConsoleProcessList(addr pids[0], 4)
  if count <= 1:
    let hCon = GetConsoleWindow()
    if hCon != nil:
      discard ShowWindow(hCon, SW_HIDE)

proc main(): int =
  if getEnv("VIDTOOL_DEBUG") == "1": stderr.writeLine("[debug] main start"); stderr.flushFile()
  var forceGui = false
  var forceTui = false
  var dryRun = false
  var hasCliEncodeFlag = false
  var inputFile = ""
  var outputFile = ""
  var encoderArg = ""
  var mode = cmReductionPct
  var reductionPct = 70.0
  var qualityVal = 26
  var bitrateKbps = 5000
  var targetSizeMb = 500.0
  var scaleOpt = soOriginal
  var presetOpt = spFastest
  var audioOpt = amCopy
  var overwrite = true

  let argv = commandLineParams()
  var i = 0
  while i < argv.len:
    let arg = argv[i]
    if arg.startsWith("-"):
      var k = arg
      var val = ""
      var hasInlineVal = false
      let eqIdx = arg.find('=')
      let colonIdx = arg.find(':')
      let sepIdx = if eqIdx >= 0: eqIdx elif colonIdx >= 0: colonIdx else: -1
      if sepIdx > 0:
        k = arg[0 ..< sepIdx]
        val = arg[sepIdx + 1 .. ^1]
        hasInlineVal = true
      k = k.strip(leading = true, trailing = false, chars = {'-'}).toLowerAscii()

      proc nextVal(): string =
        if hasInlineVal: return val
        if i + 1 < argv.len:
          inc i
          return argv[i]
        return ""

      case k
      of "h", "help":
        printHelp()
        return 0
      of "gui": forceGui = true
      of "tui": forceTui = true
      of "dry-run":
        dryRun = true
        hasCliEncodeFlag = true
      of "y", "overwrite":
        overwrite = true
      of "o", "out":
        outputFile = nextVal()
        hasCliEncodeFlag = true
      of "e", "encoder":
        encoderArg = nextVal().toLowerAscii()
        hasCliEncodeFlag = true
      of "r", "reduce":
        mode = cmReductionPct
        reductionPct = parseFloat(nextVal())
        hasCliEncodeFlag = true
      of "q", "cq", "crf":
        mode = cmQualityCq
        qualityVal = parseInt(nextVal())
        hasCliEncodeFlag = true
      of "b", "bitrate":
        mode = cmTargetBitrate
        bitrateKbps = parseInt(nextVal())
        hasCliEncodeFlag = true
      of "s", "size":
        mode = cmTargetSizeMb
        targetSizeMb = parseFloat(nextVal())
        hasCliEncodeFlag = true
      of "scale":
        hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "1080p": scaleOpt = so1080p
        of "720p":  scaleOpt = so720p
        of "half", "50%": scaleOpt = soHalf
        else: scaleOpt = soOriginal
      of "preset":
        hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "fastest", "p1": presetOpt = spFastest
        of "fast", "p2":    presetOpt = spFast
        of "balanced", "p4": presetOpt = spBalanced
        of "quality", "p6": presetOpt = spQuality
        else: presetOpt = spFastest
      of "audio":
        hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "copy":   audioOpt = amCopy
        of "aac128": audioOpt = amAac128
        of "aac96":  audioOpt = amAac96
        of "none":   audioOpt = amNoAudio
        else: audioOpt = amCopy
      else:
        stderr.writeLine("Unknown option: " & arg)
        return 1
    else:
      if inputFile.len == 0:
        inputFile = arg
    inc i

  if getEnv("VIDTOOL_DEBUG") == "1": stderr.writeLine("[debug] optparse done, input=", inputFile); stderr.flushFile()
  let paths = locateFfmpeg()
  if getEnv("VIDTOOL_DEBUG") == "1": stderr.writeLine("[debug] locateFfmpeg done: ", paths.ffmpeg); stderr.flushFile()
  if not paths.found:
    let msg = "FFmpeg / FFprobe not found on PATH or in WinGet packages."
    if not forceTui and not hasCliEncodeFlag:
      discard MessageBoxW(nil, newWideCString(msg), newWideCString("VidTool Error"), MB_OK or MB_ICONERROR)
    else:
      stderr.writeLine(msg)
    return 1

  let encoders = detectEncoders(paths.ffmpeg)
  if encoders.len == 0:
    let msg = "No working video encoders found in FFmpeg."
    if not forceTui and not hasCliEncodeFlag:
      discard MessageBoxW(nil, newWideCString(msg), newWideCString("VidTool Error"), MB_OK or MB_ICONERROR)
    else:
      stderr.writeLine(msg)
    return 1

  if forceTui:
    return runInteractiveTui(paths, encoders, inputFile)

  if hasCliEncodeFlag:
    if inputFile.len == 0:
      stderr.writeLine("Error: input video path is required in CLI mode.")
      return 1
    let probeRes = probeVideo(paths.ffprobe, inputFile)
    if not probeRes.ok:
      stderr.writeLine("Error: " & probeRes.err)
      return 1

    var chosenEnc = encoders[0]
    if encoderArg.len > 0:
      var matched = false
      for e in encoders:
        if e.codecName.toLowerAscii() == encoderArg:
          chosenEnc = e
          matched = true
          break
      if not matched:
        stderr.writeLine("Requested encoder not available: " & encoderArg)
        return 1

    let settings = EncodeSettings(
      inputPath: inputFile,
      outputPath: if outputFile.len > 0: outputFile else: defaultOutputPath(inputFile),
      encoder: chosenEnc,
      mode: mode,
      reductionPct: clamp(reductionPct, 1.0, 98.0),
      qualityValue: clamp(qualityVal, 12, 48),
      targetBitrateKbps: max(100, bitrateKbps),
      targetSizeMb: max(1.0, targetSizeMb),
      scale: scaleOpt,
      preset: presetOpt,
      audioMode: audioOpt,
      overwrite: overwrite
    )

    if dryRun:
      let est = computeSizeEstimate(probeRes.info, settings)
      let prefix = if est.isExact: "" else: "~"
      echo &"Input:            {probeRes.info.path}"
      echo &"Current Size:     {formatBytes(probeRes.info.fileSizeBytes)}"
      echo &"Duration:         {formatDuration(probeRes.info.durationSec)} ({probeRes.info.width}x{probeRes.info.height} @ {probeRes.info.fps:.2f} fps)"
      echo &"Encoder:          {chosenEnc.displayName} [{chosenEnc.deviceLabel}]"
      echo &"Estimated Output: {prefix}{formatBytes(est.estimatedBytes)} ({est.savingsPct:.1f}% smaller)"
      echo &"Details:          {est.note}"
      return 0

    return executeWithProgress(paths.ffmpeg, probeRes.info, settings)

  # Default: Native Windows GUI
  if not forceGui:
    hideConsoleIfStandalone()
  runWindowsGui(paths, encoders, inputFile)
  return 0

quit(main())

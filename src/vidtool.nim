import std/[os, strutils, strformat]
import types, ffmpeg_locate, probe, hardware, estimator, encoder, tui, web_gui
when defined(windows):
  import win32_api, win32_gui

proc printHelp() =
  echo """
VidTool v2 - Perceptual GPU+CPU Video Optimizer (Windows GUI + Web UI + TUI + CLI)

Usage:
  vidtool                         Launch GUI (Win32 on Windows, Web UI on macOS/Linux)
  vidtool <video>                 Launch GUI pre-loaded with <video>
  vidtool --web [video]           Launch cross-platform local browser GUI (all OSes)
  vidtool --tui [video]           Launch interactive terminal UI (all OSes)
  vidtool <video> [CLI options]   Optimize directly via CLI

Smart Profiles (--profile):
  optimal       Auto Optimal: Best 10-bit HW/SW codec + Perceptual Auto-Pilot (default)
  speed         Max Speed: All-hardware parallel H.264 blast
  archival      Archival Ceiling: Parallel 10-bit SVT-AV1 + Per-Scene CAE + Opus
  screen        Screen Recording Crusher: VFR duplicate-frame dedup + AV1 SCM
  discord       Discord 10 MB target (calibrated CQ + AAC 96k)
  share25       Share 25 MB target (calibrated CQ + AAC 96k)

CLI Options:
  -o, --out <path>          Output file path (auto .mp4 / .mkv)
  -p, --profile <name>      optimal | speed | archival | screen | discord | share25
  -e, --encoder <codec>     auto_optimal, auto_max, turbo_svtav1, turbo_vvenc,
                            turbo_nvenc_av1, turbo_nvenc_hevc, turbo_nvenc,
                            av1_nvenc, hevc_nvenc, h264_nvenc, av1_qsv, hevc_qsv,
                            av1_amf, hevc_amf, hevc_videotoolbox, av1_vaapi,
                            libsvtav1, svtav1_ext, libvvenc, libx265, libx264
  --perceptual <score>      Auto Perceptual Target (XPSNR 34-48 | VMAF 80-98 | SSIMU2 55-92)
  --metric <name>           xpsnr | vmaf | ssimu2 (default: xpsnr)
  --cae                     Enable Per-Scene Adaptive CQ (Av1an-style)
  -r, --reduce <pct>        Target size reduction % (e.g. 70 = 70% smaller)
  -q, --cq <val>            Constant quality CQ/CRF (lower = higher quality)
  -b, --bitrate <kbps>      Target video bitrate in kbps
  -s, --size <mb>           Target output size in MB
  --scale <opt>             original | 1080p | 720p | half
  --fps <opt>               original | 24 | 15 | 10
  --preset <opt>            fastest | fast | balanced | quality | archival
  --content <opt>           auto | live | screen | anime
  --10bit / --8bit          Force 10-bit or 8-bit encoding (default: auto)
  --dedup                   Enable VFR duplicate-frame crusher (mpdecimate)
  --audio <opt>             copy | opus96 | opus64 | aac128 | aac96 | none
  --verify / --no-verify    Post-encode perceptual quality scorecard (default: on)
  --dry-run                 Show current size & estimated output without encoding
  --sample                  Run perceptual probe + 3s playable preview clip (~2-5s)
  --preview                 Alias for --sample (prints saved preview clip path)
  --list-encoders           Print detected hardware capabilities & encoders
  --recalibrate             Force re-benchmark of local GPUs & CPU capabilities
  -y, --overwrite           Overwrite output file if it exists (default: true)
  --web                     Launch local browser UI (add --port <N>, --no-open)
  --gui                     Force Win32 GUI mode (Windows)
  --tui                     Force interactive TUI mode
  -h, --help                Show this help
"""

when defined(windows):
  proc hideConsoleIfStandalone() =
    var pids: array[4, DWORD]
    let count = GetConsoleProcessList(addr pids[0], 4)
    if count <= 1:
      let hCon = GetConsoleWindow()
      if hCon != nil:
        discard ShowWindow(hCon, SW_HIDE)

proc showFatal(msg: string, isHeadless: bool) =
  when defined(windows):
    if not isHeadless:
      discard MessageBoxW(nil, newWideCString(msg), newWideCString("VidTool Error"), MB_OK or MB_ICONERROR)
      return
  stderr.writeLine(msg)

proc main(): int =
  let dbg = getEnv("VIDTOOL_DEBUG") == "1"
  if dbg: stderr.writeLine("[debug] main start"); stderr.flushFile()

  var forceGui = false
  var forceTui = false
  var forceWeb = false
  var webPort = 0
  var webOpen = true
  var listEncoders = false
  var dryRun = false
  var runSample = false
  var forceRecalibrate = false
  var hasCliEncodeFlag = false

  var inputFile = ""
  var outputFile = ""
  var profileArg = "optimal"
  var encoderArg = ""
  var modeSet = false
  var mode = cmAutoPerceptual
  var metricSet = false
  var metric = qmXpsnr
  var perceptualSet = false
  var perceptualVal = 41.5
  var reductionPct = 70.0
  var qualityVal = 26
  var bitrateKbps = 5000
  var targetSizeMb = 25.0
  var scaleOpt = soOriginal
  var fpsOpt = foOriginal
  var presetSet = false
  var presetOpt = spQuality
  var audioSet = false
  var audioOpt = amCopy
  var contentSet = false
  var contentOpt = ctAuto
  var bitDepthSet = false
  var bitDepthOpt = bdAuto
  var caeSet = false
  var enableCae = false
  var dedupSet = false
  var enableDedup = false
  var verifySet = false
  var verifyQuality = true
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
      if eqIdx > 0:
        k = arg[0 ..< eqIdx]
        val = arg[eqIdx + 1 .. ^1]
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
        printHelp(); return 0
      of "gui": forceGui = true
      of "tui": forceTui = true
      of "web": forceWeb = true
      of "port": webPort = parseInt(nextVal())
      of "no-open": webOpen = false
      of "list-encoders": listEncoders = true
      of "dry-run": dryRun = true; hasCliEncodeFlag = true
      of "sample", "preview": runSample = true; dryRun = true; hasCliEncodeFlag = true
      of "recalibrate": forceRecalibrate = true
      of "y", "overwrite": overwrite = true
      of "o", "out": outputFile = nextVal(); hasCliEncodeFlag = true
      of "p", "profile": profileArg = nextVal().toLowerAscii(); hasCliEncodeFlag = true
      of "e", "encoder": encoderArg = nextVal().toLowerAscii(); hasCliEncodeFlag = true
      of "perceptual":
        mode = cmAutoPerceptual; modeSet = true
        perceptualVal = parseFloat(nextVal()); perceptualSet = true
        hasCliEncodeFlag = true
      of "metric":
        metricSet = true; hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "vmaf": metric = qmVmaf
        of "ssimu2", "ssimulacra2", "vship": metric = qmSsimu2
        else: metric = qmXpsnr
      of "cae": enableCae = true; caeSet = true; hasCliEncodeFlag = true
      of "no-cae": enableCae = false; caeSet = true; hasCliEncodeFlag = true
      of "dedup": enableDedup = true; dedupSet = true; hasCliEncodeFlag = true
      of "10bit": bitDepthOpt = bd10Bit; bitDepthSet = true; hasCliEncodeFlag = true
      of "8bit": bitDepthOpt = bd8Bit; bitDepthSet = true; hasCliEncodeFlag = true
      of "verify": verifyQuality = true; verifySet = true; hasCliEncodeFlag = true
      of "no-verify": verifyQuality = false; verifySet = true; hasCliEncodeFlag = true
      of "r", "reduce":
        mode = cmReductionPct; modeSet = true
        reductionPct = parseFloat(nextVal()); hasCliEncodeFlag = true
      of "q", "cq", "crf":
        mode = cmQualityCq; modeSet = true
        qualityVal = parseInt(nextVal()); hasCliEncodeFlag = true
      of "b", "bitrate":
        mode = cmTargetBitrate; modeSet = true
        bitrateKbps = parseInt(nextVal()); hasCliEncodeFlag = true
      of "s", "size":
        mode = cmTargetSizeMb; modeSet = true
        targetSizeMb = parseFloat(nextVal()); hasCliEncodeFlag = true
      of "scale":
        hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "1080p": scaleOpt = so1080p
        of "720p":  scaleOpt = so720p
        of "half", "50%": scaleOpt = soHalf
        else: scaleOpt = soOriginal
      of "fps":
        hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "24": fpsOpt = fo24
        of "15": fpsOpt = fo15
        of "10": fpsOpt = fo10
        else: fpsOpt = foOriginal
      of "preset":
        presetSet = true; hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "fastest", "p1": presetOpt = spFastest
        of "fast", "p2", "p3": presetOpt = spFast
        of "balanced", "p4", "p5": presetOpt = spBalanced
        of "quality", "p6": presetOpt = spQuality
        of "archival", "p7", "max": presetOpt = spArchival
        else: presetOpt = spQuality
      of "content":
        contentSet = true; hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "live", "film": contentOpt = ctLiveAction
        of "screen", "ui": contentOpt = ctScreen
        of "anime", "animation", "2d": contentOpt = ctAnimation
        else: contentOpt = ctAuto
      of "audio":
        audioSet = true; hasCliEncodeFlag = true
        case nextVal().toLowerAscii()
        of "copy":   audioOpt = amCopy
        of "opus96", "opus": audioOpt = amOpus96
        of "opus64": audioOpt = amOpus64
        of "aac128", "aac": audioOpt = amAac128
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

  let isHeadless = forceTui or forceWeb or hasCliEncodeFlag or listEncoders
  let paths = locateFfmpeg()
  if not paths.found:
    showFatal("FFmpeg / FFprobe not found on PATH or adjacent to VidTool.", isHeadless)
    return 1

  let caps = probeFfmpegCaps(paths)
  let encoders = detectEncoders(paths, forceRecalibrate)
  if encoders.len == 0:
    showFatal("No working video encoders found in FFmpeg.", isHeadless)
    return 1

  if listEncoders:
    echo "=== VidTool v2 Detected Hardware & Capabilities ==="
    echo &"FFmpeg:  {paths.ffmpeg}"
    echo &"Metrics: XPSNR={caps.hasXpsnr} | VMAF={caps.hasVmaf} | Vship={caps.vshipPath.len > 0}"
    echo &"Filters: scdet={caps.hasScdet} | mpdecimate={caps.hasMpdecimate} | zscale={caps.hasZscale}"
    echo &"Audio:   libopus={caps.hasOpus} | aac_mf={caps.hasAacMf} | aac_at={caps.hasAacAt}"
    if caps.svtAv1EncApp.len > 0:
      echo &"Drop-In: {caps.svtAv1EncApp}"
    echo ""
    echo "Available Encoders:"
    for idx, e in encoders:
      echo &"  [{idx:2d}] {e.codecName:<18} | {e.displayName}  [{e.deviceLabel}]"
    return 0

  if forceTui:
    return runInteractiveTui(paths, caps, encoders, inputFile)

  if forceWeb:
    return runWebGui(paths, caps, encoders, inputFile, port = webPort, openBrowser = webOpen)

  if hasCliEncodeFlag:
    if inputFile.len == 0:
      stderr.writeLine("Error: input video path is required in CLI mode.")
      return 1
    let probeRes = probeVideo(paths.ffprobe, inputFile)
    if not probeRes.ok:
      stderr.writeLine("Error: " & probeRes.err)
      return 1

    let chosenProfile = case profileArg
      of "speed", "max_speed", "fast": profMaxSpeed
      of "archival", "archive", "max": profArchival
      of "screen", "scr", "tutorial": profScreenCrusher
      of "discord", "10mb": profDiscord10Mb
      of "share25", "25mb": profShare25Mb
      of "custom": profCustom
      else: profAutoOptimal

    var settings = EncodeSettings(
      inputPath: inputFile,
      encoder: encoders[0],
      scale: scaleOpt,
      fpsOption: fpsOpt,
      overwrite: overwrite,
      ffmpegCaps: caps
    )
    applySmartProfile(chosenProfile, encoders, settings)

    if encoderArg.len > 0:
      var matched = false
      for e in encoders:
        if e.codecName.toLowerAscii() == encoderArg:
          settings.encoder = e; matched = true; break
      if not matched:
        stderr.writeLine("Requested encoder not available: " & encoderArg)
        return 1

    if modeSet: settings.mode = mode
    if metricSet: settings.metric = metric
    if perceptualSet: settings.perceptualTarget = perceptualVal
    elif metricSet: settings.perceptualTarget = defaultTargetForMetric(settings.metric)
    if modeSet and mode == cmReductionPct: settings.reductionPct = clamp(reductionPct, 1.0, 98.0)
    if modeSet and mode == cmQualityCq: settings.qualityValue = clamp(qualityVal, 10, 58)
    if modeSet and mode == cmTargetBitrate: settings.targetBitrateKbps = max(80, bitrateKbps)
    if modeSet and mode == cmTargetSizeMb: settings.targetSizeMb = max(1.0, targetSizeMb)
    if presetSet: settings.preset = presetOpt
    if audioSet: settings.audioMode = audioOpt
    if contentSet: settings.contentType = contentOpt
    if bitDepthSet: settings.bitDepth = bitDepthOpt
    if caeSet: settings.enableCae = enableCae
    if dedupSet: settings.enableDedup = enableDedup
    if verifySet: settings.verifyQuality = verifyQuality

    let effB = if settings.encoder.workerBackends.len > 0: settings.encoder.workerBackends[0] else: settings.encoder.backend
    settings.outputPath = if outputFile.len > 0: outputFile else: defaultOutputPath(inputFile, "_compressed", preferredExtFor(effB, settings.audioMode))

    if dryRun:
      var est = computeSizeEstimate(probeRes.info, settings)
      if runSample:
        let (ok, sEst, sErr) = runSampleEstimate(paths.ffmpeg, probeRes.info, settings)
        if ok: est = sEst
        else: stderr.writeLine("Sample warning: " & sErr)
      echo &"Input:            {probeRes.info.path}"
      echo &"Current Size:     {formatBytes(probeRes.info.fileSizeBytes)}"
      echo &"Duration:         {formatDuration(probeRes.info.durationSec)} ({probeRes.info.width}x{probeRes.info.height} @ {probeRes.info.fps:.2f} fps, {probeRes.info.bitDepth}-bit)"
      echo &"Profile:          {$settings.profile}"
      echo &"Encoder:          {settings.encoder.displayName} [{settings.encoder.deviceLabel}]"
      echo &"Estimated Output: {formatEstimateLine(probeRes.info.fileSizeBytes, est)}"
      echo &"Details:          {est.note}"
      if est.previewPath.len > 0:
        echo &"Preview Clip:     {est.previewPath}"
      return 0

    return executeWithProgress(paths, probeRes.info, settings)

  # Default interactive launch
  when defined(windows):
    if not forceGui:
      hideConsoleIfStandalone()
    runWindowsGui(paths, caps, encoders, inputFile)
    return 0
  else:
    return runWebGui(paths, caps, encoders, inputFile, port = webPort, openBrowser = webOpen)

quit(main())

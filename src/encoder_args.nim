import std/[os, osproc, streams, strutils, strformat, locks, atomics]
import types, estimator
when defined(windows):
  import win32_api
else:
  import std/posix

type
  CancelFlag* = ptr Atomic[bool]

var gPidLock: Lock
initLock(gPidLock)
var gActivePids: array[64, int]

proc registerPid*(pid: int) {.gcsafe.} =
  withLock gPidLock:
    for i in 0 ..< gActivePids.len:
      if gActivePids[i] == 0:
        gActivePids[i] = pid
        return

proc unregisterPid*(pid: int) {.gcsafe.} =
  withLock gPidLock:
    for i in 0 ..< gActivePids.len:
      if gActivePids[i] == pid:
        gActivePids[i] = 0

proc killActiveEncodeProcess*() {.gcsafe.} =
  var pidsToKill: array[64, int]
  var n = 0
  withLock gPidLock:
    for i in 0 ..< gActivePids.len:
      if gActivePids[i] > 0:
        pidsToKill[n] = gActivePids[i]
        inc n
        gActivePids[i] = 0
  for i in 0 ..< n:
    when defined(windows):
      let hProc = OpenProcess(PROCESS_TERMINATE, 0, DWORD(pidsToKill[i]))
      if hProc != nil:
        discard TerminateProcess(hProc, 1)
        discard CloseHandle(hProc)
    else:
      discard posix.kill(Pid(pidsToKill[i]), SIGKILL)

proc sameFilePath*(a, b: string): bool {.gcsafe.} =
  if a.len == 0 or b.len == 0:
    return false
  try:
    when defined(windows):
      return expandFilename(a).toLowerAscii() == expandFilename(b).toLowerAscii()
    else:
      return expandFilename(a) == expandFilename(b)
  except OSError:
    when defined(windows):
      return a.strip().toLowerAscii() == b.strip().toLowerAscii()
    else:
      return a.strip() == b.strip()

proc codecNameForBackend*(b: EncoderBackend): string {.gcsafe.} =
  case b
  of ebNvencAv1:       "av1_nvenc"
  of ebNvencHevc:      "hevc_nvenc"
  of ebNvencH264:      "h264_nvenc"
  of ebQsvAv1:         "av1_qsv"
  of ebQsvHevc:        "hevc_qsv"
  of ebQsvH264:        "h264_qsv"
  of ebAmfAv1:         "av1_amf"
  of ebAmfHevc:        "hevc_amf"
  of ebAmfH264:        "h264_amf"
  of ebVtHevc:         "hevc_videotoolbox"
  of ebVtH264:         "h264_videotoolbox"
  of ebVaapiAv1:       "av1_vaapi"
  of ebVaapiHevc:      "hevc_vaapi"
  of ebVaapiH264:      "h264_vaapi"
  of ebCpuSvtAv1:      "libsvtav1"
  of ebCpuSvtAv1Ext:   "SvtAv1EncApp"
  of ebCpuVvenc:       "libvvenc"
  of ebCpuX265:        "libx265"
  of ebCpuX264:        "libx264"
  of ebAutoOptimal:    "auto_optimal"
  of ebAutoMax, ebTurboNvenc, ebTurboAll, ebTurboGpu: "h264_nvenc"
  of ebTurboNvencHevc, ebTurboHevcGpu: "hevc_nvenc"
  of ebTurboNvencAv1, ebTurboAv1Gpu:   "av1_nvenc"
  of ebTurboSvtAv1:    "libsvtav1"
  of ebTurboVvenc:     "libvvenc"

proc nvencPresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "p1"
  of spFast:     "p2"
  of spBalanced: "p3"
  of spQuality:  "p4"
  of spArchival: "p7"

proc x264PresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "ultrafast"
  of spFast:     "superfast"
  of spBalanced: "fast"
  of spQuality:  "medium"
  of spArchival: "slow"

proc svtPresetArg*(p: SpeedPreset): int =
  case p
  of spFastest:  9
  of spFast:     7
  of spBalanced: 5
  of spQuality:  4
  of spArchival: 3

proc vvencPresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "faster"
  of spFast:     "faster"
  of spBalanced: "fast"
  of spQuality:  "medium"
  of spArchival: "slow"

proc qsvPresetArg(p: SpeedPreset): string =
  case p
  of spFastest:  "veryfast"
  of spFast:     "faster"
  of spBalanced: "medium"
  of spQuality:  "slow"
  of spArchival: "veryslow"

proc amfQualityArg(p: SpeedPreset): string =
  case p
  of spFastest, spFast: "speed"
  of spBalanced:        "balanced"
  of spQuality, spArchival: "quality"

proc shouldUse10Bit*(info: VideoInfo, settings: EncodeSettings, backend: EncoderBackend, caps: EncoderCaps): bool {.gcsafe.} =
  if not is10BitCapableCodec(backend):
    return false
  if isVvcBackend(backend):
    return true # libvvenc requires 10-bit
  case settings.bitDepth
  of bd8Bit:
    return false
  of bd10Bit:
    return caps.supports10Bit or isCpuBackend(backend)
  of bdAuto:
    if info.isHdr or info.bitDepth >= 10:
      return caps.supports10Bit or isCpuBackend(backend)
    # Always use 10-bit for CPU encoders, Archival preset, or AV1 NVENC (zero-copy -highbitdepth 1).
    # Keep 8-bit zero-copy CUDA/D3D11/QSV on 8-bit SDR sources for hevc_*/h264_* to avoid slow PCIe CPU copy.
    if isCpuBackend(backend) or settings.preset == spArchival or
       (backend == ebNvencAv1 and caps.supports10Bit):
      return caps.supports10Bit or isCpuBackend(backend)
    return false

proc buildScaleDims*(info: VideoInfo, scale: ScaleOption): tuple[needed: bool, w: int, h: int] {.gcsafe.} =
  case scale
  of soOriginal:
    return (false, info.width, info.height)
  of so1080p:
    if info.width <= 1920 and info.height <= 1080:
      return (false, info.width, info.height)
    let ratio = min(1920.0 / float(info.width), 1080.0 / float(info.height))
    let w = int(float(info.width) * ratio) and not 1
    let h = int(float(info.height) * ratio) and not 1
    return (true, max(2, w), max(2, h))
  of so720p:
    if info.width <= 1280 and info.height <= 720:
      return (false, info.width, info.height)
    let ratio = min(1280.0 / float(info.width), 720.0 / float(info.height))
    let w = int(float(info.width) * ratio) and not 1
    let h = int(float(info.height) * ratio) and not 1
    return (true, max(2, w), max(2, h))
  of soHalf:
    let w = (info.width div 2) and not 1
    let h = (info.height div 2) and not 1
    return (true, max(2, w), max(2, h))

proc addAudioArgs*(args: var seq[string], info: VideoInfo, settings: EncodeSettings) {.gcsafe.} =
  if not info.hasAudio or settings.audioMode == amNoAudio:
    args.add("-an")
    return
  case settings.audioMode
  of amCopy:
    args.add(["-c:a", "copy"])
  of amOpus96:
    if settings.ffmpegCaps.hasOpus:
      args.add(["-c:a", "libopus", "-b:a", "96k", "-vbr", "on"])
    else:
      args.add(["-c:a", "aac", "-b:a", "128k"])
  of amOpus64:
    if settings.ffmpegCaps.hasOpus:
      args.add(["-c:a", "libopus", "-b:a", "64k", "-vbr", "on"])
    else:
      args.add(["-c:a", "aac", "-b:a", "96k"])
  of amAac128:
    if settings.ffmpegCaps.hasAacAt:
      args.add(["-c:a", "aac_at", "-b:a", "128k"])
    elif settings.ffmpegCaps.hasAacMf:
      args.add(["-c:a", "aac_mf", "-b:a", "128k"])
    else:
      args.add(["-c:a", "aac", "-b:a", "128k"])
  of amAac96:
    if settings.ffmpegCaps.hasAacAt:
      args.add(["-c:a", "aac_at", "-b:a", "96k"])
    elif settings.ffmpegCaps.hasAacMf:
      args.add(["-c:a", "aac_mf", "-b:a", "96k"])
    else:
      args.add(["-c:a", "aac", "-b:a", "96k"])
  of amNoAudio:
    args.add("-an")

proc addColorMetadataArgs(args: var seq[string], info: VideoInfo) =
  if info.colorPrimaries.len > 0 and info.colorPrimaries != "unknown":
    args.add(["-color_primaries", info.colorPrimaries])
  if info.colorTransfer.len > 0 and info.colorTransfer != "unknown":
    args.add(["-color_trc", info.colorTransfer])
  if info.colorSpace.len > 0 and info.colorSpace != "unknown":
    args.add(["-colorspace", info.colorSpace])
  if info.colorRange.len > 0 and info.colorRange != "unknown":
    args.add(["-color_range", info.colorRange])

proc buildSvtAv1Params(settings: EncodeSettings, resolvedContent: ContentType, isChunk: bool, lpLevel: int): string =
  var parts: seq[string] = @["tune=0", "enable-qm=1", "qm-min=0", "enable-variance-boost=1"]
  if lpLevel > 0:
    parts.add("lp=" & $lpLevel)
  if isChunk:
    parts.add("keyint=240")
  else:
    parts.add("keyint=240")

  case resolvedContent
  of ctScreen:
    parts.add("scm=2")
    parts.add("variance-boost-strength=2")
    parts.add("film-grain=0")
  of ctAnimation:
    parts.add("variance-boost-strength=3")
    parts.add("film-grain=0")
  of ctLiveAction:
    parts.add("variance-boost-strength=2")
    if settings.preset in [spQuality, spArchival]:
      parts.add("film-grain=6")
  of ctAuto:
    parts.add("variance-boost-strength=2")
  return parts.join(":")

proc buildFfmpegArgs*(
  info: VideoInfo,
  settings: EncodeSettings,
  backendOverride: EncoderBackend,
  capsOverride: EncoderCaps,
  outPath: string,
  startSec = -1.0,
  durSec = -1.0,
  isChunk = false,
  isHeterogeneousChunk = false,
  cpuThreadsCap = 0,
  cqOverride = -1,
  resolvedContent = ctAuto,
  forSample = false
): seq[string] {.gcsafe.} =
  var args: seq[string] = @["-nostdin", "-hide_banner", "-loglevel", "error"]
  if settings.overwrite or isChunk or forSample:
    args.add("-y")
  else:
    args.add("-n")

  let scaleInfo = buildScaleDims(info, settings.scale)
  let use10Bit = shouldUse10Bit(info, settings, backendOverride, capsOverride)
  let isNvenc = backendOverride in [ebNvencAv1, ebNvencHevc, ebNvencH264]
  let isAmf = backendOverride in [ebAmfAv1, ebAmfHevc, ebAmfH264]
  let isQsv = backendOverride in [ebQsvAv1, ebQsvHevc, ebQsvH264]
  let isVaapi = backendOverride in [ebVaapiAv1, ebVaapiHevc, ebVaapiH264]
  let isVt = backendOverride in [ebVtHevc, ebVtH264]

  let supportedCodec = info.videoCodec in ["h264", "hevc", "av1", "vp9", "mpeg2video"]
  let supportedPix = info.videoPixFmt in ["yuv420p", "nv12", "yuvj420p", "yuv420p10le", "p010le", ""]
  let needsCpuFilter = scaleInfo.needed or settings.enableDedup or (targetFpsValue(settings.fpsOption) > 0)
  let needBitDepthUpgrade = use10Bit and info.bitDepth < 10

  # CUDA zero-copy works when no CPU filter AND either bit depth matches OR av1_nvenc uses -highbitdepth 1
  let canCudaDecode = isNvenc and supportedCodec and supportedPix
  let canCudaZeroCopy = canCudaDecode and not needsCpuFilter and
                        (not needBitDepthUpgrade or backendOverride == ebNvencAv1)
  let canD3d11Amd = isAmf and settings.encoder.amdAdapterIdx >= 0 and supportedCodec and
                    supportedPix and not needsCpuFilter and not needBitDepthUpgrade
  let canQsvDecode = isQsv and supportedCodec and supportedPix and not needsCpuFilter and not needBitDepthUpgrade
  let keepOnGpu = canCudaZeroCopy or canD3d11Amd or canQsvDecode

  if isVaapi and settings.encoder.vaapiDevice.len > 0:
    args.add(["-vaapi_device", settings.encoder.vaapiDevice])
  elif canCudaDecode:
    args.add(["-hwaccel", "cuda"])
    if canCudaZeroCopy:
      args.add(["-hwaccel_output_format", "cuda"])
  elif canD3d11Amd:
    args.add([
      "-init_hw_device", "d3d11va=amd:" & $settings.encoder.amdAdapterIdx,
      "-hwaccel", "d3d11va",
      "-hwaccel_device", "amd",
      "-hwaccel_output_format", "d3d11",
      "-extra_hw_frames", "16"
    ])
  elif canQsvDecode:
    args.add([
      "-init_hw_device", "qsv=qsv:hw",
      "-hwaccel", "qsv",
      "-hwaccel_output_format", "qsv",
      "-extra_hw_frames", "16"
    ])

  if startSec >= 0.0:
    args.add(["-ss", &"{startSec:.3f}"])

  args.add(["-i", settings.inputPath])

  if durSec > 0.0:
    args.add(["-t", &"{durSec:.3f}"])

  # Video filter graph (scaling, VFR dedup, VA-API hwupload)
  var vfParts: seq[string] = @[]
  if settings.enableDedup and settings.ffmpegCaps.hasMpdecimate and not forSample:
    # Drop identical static frames while keeping original PTS -> VFR synced with audio!
    vfParts.add("mpdecimate=hi=64*12:lo=64*5:frac=0.33")

  if scaleInfo.needed:
    if settings.preset == spFastest:
      vfParts.add("scale=" & $scaleInfo.w & ":" & $scaleInfo.h & ":flags=fast_bilinear")
    elif settings.ffmpegCaps.hasZscale:
      vfParts.add("zscale=w=" & $scaleInfo.w & ":h=" & $scaleInfo.h & ":f=lanczos")
    else:
      vfParts.add("scale=" & $scaleInfo.w & ":" & $scaleInfo.h & ":flags=lanczos+accurate_rnd")

  if isVaapi:
    let vaFmt = if use10Bit: "p010le" else: "nv12"
    vfParts.add("format=" & vaFmt & ",hwupload")

  if vfParts.len > 0:
    args.add(["-vf", vfParts.join(",")])

  if settings.enableDedup and settings.ffmpegCaps.hasMpdecimate and not forSample:
    args.add(["-fps_mode", "vfr"])
  else:
    let tgtFps = targetFpsValue(settings.fpsOption)
    if tgtFps > 0:
      args.add(["-r", $tgtFps])

  # Video codec & SOTA rate control
  let codec = codecNameForBackend(backendOverride)
  args.add(["-c:v", codec])

  let useCqMode = cqOverride >= 0 or settings.mode in [cmQualityCq, cmAutoPerceptual]
  let cqVal = if cqOverride >= 0: cqOverride else: settings.qualityValue
  let est = computeSizeEstimate(info, settings)

  case backendOverride
  of ebNvencAv1, ebNvencHevc, ebNvencH264:
    let nvPreset = nvencPresetArg(settings.preset)
    args.add(["-preset", nvPreset])
    if settings.preset == spFastest:
      args.add([
        "-bf", "0", "-multipass", "disabled",
        "-spatial-aq", "0", "-temporal-aq", "0",
        "-no-scenecut", "1", "-rc-lookahead", "0"
      ])
    else:
      if settings.preset == spArchival and capsOverride.supportsUhq and not forSample:
        args.add(["-tune", "uhq"])
      else:
        args.add(["-tune", "hq"])
      if settings.preset == spArchival and capsOverride.supportsMultipass and not forSample:
        args.add(["-multipass", "fullres"])
      else:
        # Disable multipass on Fast/Balanced/Quality: avoids 2x NVENC pass & matches/beats size at 4K
        args.add(["-multipass", "disabled"])
      if settings.preset == spArchival and capsOverride.supportsLookahead and not forSample:
        args.add(["-rc-lookahead", "32"])
      else:
        args.add(["-rc-lookahead", "0"])
      args.add(["-spatial-aq", "1", "-temporal-aq", "1", "-aq-strength", "8"])
      if settings.preset == spArchival and capsOverride.supportsTemporalFilter and not forSample:
        args.add(["-tf_level", "4"])
      if settings.preset in [spBalanced, spQuality, spArchival] and capsOverride.supportsBRef and not isHeterogeneousChunk:
        args.add(["-b_ref_mode", "middle"])
      if not isHeterogeneousChunk:
        args.add(["-g", "240"])

    if isHeterogeneousChunk:
      args.add(["-bf", "0", "-g", "60", "-profile:v", "main"])
    elif backendOverride == ebNvencH264 and settings.preset != spFastest:
      args.add(["-profile:v", "high"])
    elif backendOverride == ebNvencHevc and use10Bit:
      args.add(["-profile:v", "main10"])
    elif backendOverride == ebNvencAv1 and use10Bit and canCudaZeroCopy and needBitDepthUpgrade:
      args.add(["-highbitdepth", "1"])

    if useCqMode:
      let maxCq = if backendOverride == ebNvencAv1: 63 else: 51
      if settings.preset == spFastest and cqOverride < 0:
        args.add(["-rc", "constqp", "-qp", $clamp(cqVal, 1, maxCq)])
      else:
        args.add(["-rc", "vbr", "-cq", $clamp(cqVal, 1, maxCq), "-b:v", "0"])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-rc", "vbr", "-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k", "-bufsize", $(kbps * 2) & "k"])

  of ebQsvAv1, ebQsvHevc, ebQsvH264:
    args.add(["-preset", qsvPresetArg(settings.preset)])
    if settings.preset in [spBalanced, spQuality, spArchival]:
      args.add(["-extbrc", "1"])
      if not isHeterogeneousChunk:
        args.add(["-g", "240"])
    if isHeterogeneousChunk:
      args.add(["-bf", "0", "-g", "60", "-profile:v", "main"])
    elif backendOverride == ebQsvHevc and use10Bit:
      args.add(["-profile:v", "main10"])
    if useCqMode:
      let maxCq = if backendOverride == ebQsvAv1: 63 else: 51
      args.add(["-global_quality", $clamp(cqVal, 1, maxCq)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k"])

  of ebAmfAv1, ebAmfHevc, ebAmfH264:
    args.add(["-quality", amfQualityArg(settings.preset)])
    if settings.preset == spFastest:
      args.add(["-usage", "ultralowlatency"])
    elif settings.preset in [spBalanced, spQuality, spArchival]:
      args.add(["-vbaq", "1"])
      if not isHeterogeneousChunk:
        args.add(["-g", "240"])
    if isHeterogeneousChunk:
      args.add(["-bf", "0", "-g", "60", "-profile:v", "main"])
    if useCqMode:
      let qp = $clamp(cqVal, 1, 51)
      args.add(["-rc", "cqp", "-qp_i", qp, "-qp_p", qp])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-rc", "vbr_peak", "-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k"])

  of ebVtHevc, ebVtH264:
    if backendOverride == ebVtHevc and use10Bit:
      args.add(["-profile:v", "main10"])
    if not isHeterogeneousChunk:
      args.add(["-g", "240"])
    if useCqMode:
      # VideoToolbox -q:v uses 1..100 where higher is better; map CQ 16..46 -> q:v 85..35
      let vtQ = clamp(108 - int(float(cqVal) * 1.55), 25, 92)
      args.add(["-q:v", $vtQ])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k"])

  of ebVaapiAv1, ebVaapiHevc, ebVaapiH264:
    if not isHeterogeneousChunk:
      args.add(["-g", "240"])
    if useCqMode:
      args.add(["-rc_mode", "CQP", "-qp", $clamp(cqVal, 1, 51)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k"])

  of ebCpuSvtAv1:
    let baseSvtP = svtPresetArg(settings.preset)
    let svtP = if forSample: min(8, baseSvtP + 3) else: baseSvtP
    let lpVal = if cpuThreadsCap > 0: clamp(cpuThreadsCap div 2, 2, 5) else: 0
    args.add(["-preset", $svtP])
    args.add(["-svtav1-params", buildSvtAv1Params(settings, resolvedContent, isChunk, lpVal)])
    if useCqMode:
      args.add(["-crf", $clamp(cqVal, 1, 63)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.5)) & "k"])

  of ebCpuVvenc:
    let vvP = if forSample: "faster" else: vvencPresetArg(settings.preset)
    args.add(["-preset", vvP, "-qpa", "1"])
    if cpuThreadsCap > 0:
      args.add(["-threads", $cpuThreadsCap])
    if useCqMode:
      args.add(["-qp", $clamp(cqVal, 1, 63)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k"])

  of ebCpuX265:
    args.add(["-preset", x264PresetArg(settings.preset)])
    var x265p = "aq-mode=3:psy-rd=2.0:psy-rdoq=1.0"
    if cpuThreadsCap > 0:
      x265p &= ":pools=" & $cpuThreadsCap
    args.add(["-x265-params", x265p])
    if not isHeterogeneousChunk:
      args.add(["-g", "240"])
    if useCqMode:
      args.add(["-crf", $clamp(cqVal, 0, 51)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k", "-bufsize", $(kbps * 2) & "k"])

  of ebCpuX264:
    args.add(["-preset", x264PresetArg(settings.preset)])
    if cpuThreadsCap > 0:
      args.add(["-threads", $cpuThreadsCap])
    if isHeterogeneousChunk:
      args.add(["-bf", "0", "-g", "60", "-profile:v", "main"])
    else:
      args.add(["-profile:v", "high", "-aq-mode", "3", "-g", "240"])
    if useCqMode:
      args.add(["-crf", $clamp(cqVal, 0, 51)])
    else:
      let kbps = est.estimatedVideoKbps
      args.add(["-b:v", $kbps & "k", "-maxrate", $(int(float(kbps) * 1.45)) & "k", "-bufsize", $(kbps * 2) & "k"])

  else:
    discard

  # Pixel format & HDR color metadata
  if not keepOnGpu and not isVaapi:
    if use10Bit:
      if isNvenc or isQsv or isAmf or isVt:
        args.add(["-pix_fmt", "p010le"])
      else:
        args.add(["-pix_fmt", "yuv420p10le"])
    else:
      args.add(["-pix_fmt", "yuv420p"])

  addColorMetadataArgs(args, info)

  # Apple/QuickTime compatibility tag for HEVC in MP4
  let outLower = outPath.toLowerAscii()
  if isHevcBackend(backendOverride) and outLower.endsWith(".mp4"):
    args.add(["-tag:v", "hvc1"])

  if isChunk or forSample:
    if outLower.endsWith(".mp4"):
      args.add(["-video_track_timescale", "90000"])
    args.add("-an")
  else:
    addAudioArgs(args, info, settings)
    if outLower.endsWith(".mp4"):
      args.add(["-movflags", "+faststart"])

  if not forSample:
    args.add(["-progress", "pipe:1", "-nostats"])
  args.add(outPath)
  return args

proc runExternalSvtAv1Encode*(
  ffmpegPath, svtAppPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  outPath: string,
  startSec = -1.0,
  durSec = -1.0,
  cqVal = 30,
  resolvedContent = ctAuto,
  isChunk = false,
  cpuThreadsCap = 0,
  cancelFlag: CancelFlag = nil
): tuple[ok: bool, err: string] {.gcsafe.} =
  ## Pipes raw 10-bit Y4M from FFmpeg directly into a drop-in SvtAv1EncApp (e.g. SVT-AV1-PSYEX / HDR),
  ## then remuxes the resulting IVF bitstream into outPath (MP4/MKV) cleanly.
  let tempIvf = outPath & ".tmp.ivf"
  defer:
    if fileExists(tempIvf):
      try: removeFile(tempIvf)
      except OSError: discard

  var decArgs = @["-nostdin", "-hide_banner", "-loglevel", "error"]
  if startSec >= 0.0:
    decArgs.add(["-ss", &"{startSec:.3f}"])
  decArgs.add(["-i", settings.inputPath])
  if durSec > 0.0:
    decArgs.add(["-t", &"{durSec:.3f}"])

  let scaleInfo = buildScaleDims(info, settings.scale)
  var vfParts: seq[string] = @[]
  if settings.enableDedup and settings.ffmpegCaps.hasMpdecimate:
    vfParts.add("mpdecimate=hi=64*12:lo=64*5:frac=0.33")
  if scaleInfo.needed:
    if settings.ffmpegCaps.hasZscale:
      vfParts.add("zscale=w=" & $scaleInfo.w & ":h=" & $scaleInfo.h & ":f=lanczos")
    else:
      vfParts.add("scale=" & $scaleInfo.w & ":" & $scaleInfo.h & ":flags=lanczos+accurate_rnd")
  if vfParts.len > 0:
    decArgs.add(["-vf", vfParts.join(",")])
  let tgtFps = targetFpsValue(settings.fpsOption)
  if tgtFps > 0:
    decArgs.add(["-r", $tgtFps])
  decArgs.add(["-pix_fmt", "yuv420p10le", "-strict", "-1", "-f", "yuv4mpegpipe", "-"])

  let svtP = svtPresetArg(settings.preset)
  var encArgs = @[
    "-i", "stdin",
    "--preset", $svtP,
    "--crf", $clamp(cqVal, 1, 63),
    "--input-depth", "10",
    "--keyint", "240",
    "--tune", "0",
    "--enable-qm", "1",
    "--qm-min", "0",
    "--enable-variance-boost", "1",
    "-b", tempIvf
  ]
  if cpuThreadsCap > 0:
    encArgs.add(["--lp", $clamp(cpuThreadsCap div 2, 2, 5)])
  if resolvedContent == ctScreen:
    encArgs.add(["--scm", "2"])
  elif resolvedContent == ctLiveAction and settings.preset in [spQuality, spArchival]:
    encArgs.add(["--film-grain", "6"])

  let pDec = startProcess(ffmpegPath, args = decArgs, options = {})
  let pEnc = startProcess(svtAppPath, args = encArgs, options = {poStdErrToStdOut})
  registerPid(pDec.processID())
  registerPid(pEnc.processID())

  let decOut = pDec.outputStream()
  let encIn = pEnc.inputStream()
  var buf = newSeq[byte](65536)
  try:
    while true:
      if cancelFlag != nil and cancelFlag[].load():
        pDec.terminate()
        pEnc.terminate()
        break
      let n = decOut.readData(addr buf[0], buf.len)
      if n <= 0: break
      encIn.writeData(addr buf[0], n)
  except CatchableError:
    discard
  try: encIn.close()
  except CatchableError: discard

  var encErr: seq[string] = @[]
  var line = ""
  while pEnc.outputStream().readLine(line):
    if line.strip().len > 0:
      encErr.add(line.strip())

  let cDec = pDec.waitForExit()
  let cEnc = pEnc.waitForExit()
  unregisterPid(pDec.processID())
  unregisterPid(pEnc.processID())
  pDec.close()
  pEnc.close()

  if cancelFlag != nil and cancelFlag[].load():
    return (false, "Cancelled")
  if cEnc != 0 or not fileExists(tempIvf):
    return (false, "SvtAv1EncApp failed (dec=" & $cDec & ", enc=" & $cEnc & "): " & encErr.join(" | "))

  # Mux IVF into target container (+ audio if full encode)
  var muxArgs = @["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", tempIvf]
  if isChunk:
    muxArgs.add(["-c:v", "copy", "-an"])
    if outPath.toLowerAscii().endsWith(".mp4"):
      muxArgs.add(["-video_track_timescale", "90000"])
  else:
    if info.hasAudio and settings.audioMode != amNoAudio:
      muxArgs.add(["-i", settings.inputPath, "-map", "0:v:0", "-map", "1:a:0?", "-c:v", "copy"])
      addAudioArgs(muxArgs, info, settings)
    else:
      muxArgs.add(["-c:v", "copy", "-an"])
    if outPath.toLowerAscii().endsWith(".mp4"):
      muxArgs.add(["-movflags", "+faststart"])
  muxArgs.add(outPath)

  let pm = startProcess(ffmpegPath, args = muxArgs, options = {poStdErrToStdOut})
  registerPid(pm.processID())
  var mErr: seq[string] = @[]
  while pm.outputStream().readLine(line):
    if line.strip().len > 0: mErr.add(line.strip())
  let mc = pm.waitForExit()
  unregisterPid(pm.processID())
  pm.close()
  if mc != 0:
    return (false, "Mux failed: " & mErr.join(" | "))
  return (true, "")

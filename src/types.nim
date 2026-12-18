import std/[strformat, strutils, math]

type
  EncoderBackend* = enum
    ebAutoOptimal    = "auto_optimal"
    ebAutoMax        = "auto_max"
    ebTurboNvencAv1  = "turbo_nvenc_av1"
    ebTurboNvencHevc = "turbo_nvenc_hevc"
    ebTurboNvenc     = "turbo_nvenc"
    ebTurboSvtAv1    = "turbo_svtav1"
    ebTurboVvenc     = "turbo_vvenc"
    ebTurboAv1Gpu    = "turbo_av1_gpu"
    ebTurboHevcGpu   = "turbo_hevc_gpu"
    ebTurboGpu       = "turbo_gpu"
    ebTurboAll       = "turbo_all"
    ebNvencAv1       = "av1_nvenc"
    ebNvencHevc      = "hevc_nvenc"
    ebNvencH264      = "h264_nvenc"
    ebQsvAv1         = "av1_qsv"
    ebQsvHevc        = "hevc_qsv"
    ebQsvH264        = "h264_qsv"
    ebAmfAv1         = "av1_amf"
    ebAmfHevc        = "hevc_amf"
    ebAmfH264        = "h264_amf"
    ebVtHevc         = "hevc_videotoolbox"
    ebVtH264         = "h264_videotoolbox"
    ebVaapiAv1       = "av1_vaapi"
    ebVaapiHevc      = "hevc_vaapi"
    ebVaapiH264      = "h264_vaapi"
    ebCpuSvtAv1      = "libsvtav1"
    ebCpuSvtAv1Ext   = "svtav1_ext"
    ebCpuVvenc       = "libvvenc"
    ebCpuX265        = "libx265"
    ebCpuX264        = "libx264"

  EncoderCaps* = object
    supports10Bit*: bool
    supportsUhq*: bool
    supportsLookahead*: bool
    supportsBRef*: bool
    supportsTemporalFilter*: bool
    supportsMultipass*: bool
    maxSessions*: int

  FfmpegCaps* = object
    hasXpsnr*: bool
    hasVmaf*: bool
    hasScdet*: bool
    hasMpdecimate*: bool
    hasZscale*: bool
    hasOpus*: bool
    hasAacMf*: bool
    hasAacAt*: bool
    svtAv1EncApp*: string
    vshipPath*: string

  EncoderDevice* = object
    backend*: EncoderBackend
    codecName*: string
    displayName*: string
    deviceLabel*: string
    isGpu*: bool
    supportsCudaPipeline*: bool
    isTurbo*: bool
    isHomogeneous*: bool
    amdAdapterIdx*: int
    vaapiDevice*: string
    caps*: EncoderCaps
    workerBackends*: seq[EncoderBackend]
    workerWeights*: seq[float]
    workerCaps*: seq[EncoderCaps]

  SmartProfile* = enum
    profAutoOptimal   = "Auto Optimal (Smallest Visually Lossless)"
    profMaxSpeed      = "Max Speed (All Hardware Blast)"
    profArchival      = "Archival Ceiling (10-bit Parallel AV1 + CAE)"
    profScreenCrusher = "Screen Recording Crusher (VFR Dedup + AV1 SCM)"
    profDiscord10Mb   = "Discord 10 MB"
    profShare25Mb     = "Share 25 MB"
    profCustom        = "Custom"

  CompressionMode* = enum
    cmAutoPerceptual = "Auto Perceptual Quality (Smart)"
    cmReductionPct   = "Target Reduction %"
    cmQualityCq      = "Constant Quality (CQ/CRF)"
    cmTargetBitrate  = "Target Bitrate (kbps)"
    cmTargetSizeMb   = "Target Size (MB)"

  QualityMetric* = enum
    qmXpsnr  = "XPSNR (Fast Native)"
    qmVmaf   = "VMAF (Netflix)"
    qmSsimu2 = "SSIMULACRA2 (GPU Vship)"

  ContentType* = enum
    ctAuto       = "Auto Detect"
    ctLiveAction = "Live Action / Film"
    ctScreen     = "Screen / UI / Text"
    ctAnimation  = "Animation / 2D"

  BitDepthOption* = enum
    bdAuto  = "Auto (10-bit AV1/HEVC/VVC)"
    bd8Bit  = "8-bit (Max Legacy Compat)"
    bd10Bit = "10-bit (Anti-Banding / HDR)"

  ScaleOption* = enum
    soOriginal = "Original (100%)"
    so1080p    = "1080p (1920px max)"
    so720p     = "720p (1280px max)"
    soHalf     = "50% Resolution"

  FpsOption* = enum
    foOriginal = "Original FPS"
    fo24       = "24 fps"
    fo15       = "15 fps (2x faster)"
    fo10       = "10 fps (3x faster)"

  SpeedPreset* = enum
    spFastest  = "Fastest (Max Throughput)"
    spFast     = "Fast"
    spBalanced = "Balanced"
    spQuality  = "Quality (High Efficiency)"
    spArchival = "Archival (Max Compression)"

  AudioMode* = enum
    amCopy    = "Copy Original (Fastest)"
    amOpus96  = "Opus 96 kbps (Best Quality/Size)"
    amOpus64  = "Opus 64 kbps (Voice / Compact)"
    amAac128  = "AAC 128 kbps (Universal)"
    amAac96   = "AAC 96 kbps (Compact MP4)"
    amNoAudio = "Strip Audio"

  VideoInfo* = object
    path*: string
    fileSizeBytes*: int64
    durationSec*: float
    videoDurationSec*: float
    audioDurationSec*: float
    width*: int
    height*: int
    fps*: float
    videoCodec*: string
    videoPixFmt*: string
    bitDepth*: int
    colorSpace*: string
    colorPrimaries*: string
    colorTransfer*: string
    colorRange*: string
    isHdr*: bool
    hasSubtitles*: bool
    rotation*: int
    videoBitrateBps*: int64
    audioCodec*: string
    audioBitrateBps*: int64
    hasAudio*: bool
    containerBitrateBps*: int64

  EncodeSettings* = object
    inputPath*: string
    outputPath*: string
    profile*: SmartProfile
    encoder*: EncoderDevice
    mode*: CompressionMode
    perceptualTarget*: float   # XPSNR (34..47), VMAF (80..98), SSIMU2 (60..92)
    metric*: QualityMetric
    reductionPct*: float       # e.g. 70.0 means 70% smaller (30% of original)
    qualityValue*: int         # CQ/CRF (codec-specific range; lower = higher quality)
    targetBitrateKbps*: int    # explicit video bitrate in kbps
    targetSizeMb*: float       # explicit target file size in MB
    scale*: ScaleOption
    fpsOption*: FpsOption
    preset*: SpeedPreset
    audioMode*: AudioMode
    contentType*: ContentType
    bitDepth*: BitDepthOption
    enableCae*: bool           # Per-scene adaptive CQ (Av1an style)
    enableDedup*: bool         # VFR duplicate frame crusher (mpdecimate)
    verifyQuality*: bool       # Fast post-encode quality scorecard
    noBloatGuard*: bool        # Warn when compressed output >= 95% of source
    overwrite*: bool
    sampledCqOverride*: int    # >=0 to reuse CQ found by Sample/Probe
    sampledContent*: ContentType # != ctAuto to reuse detected content type
    ffmpegCaps*: FfmpegCaps

  SizeEstimate* = object
    estimatedBytes*: int64
    minEstimatedBytes*: int64
    maxEstimatedBytes*: int64
    estimatedVideoKbps*: int
    expectedVideoKbps*: int
    estimatedAudioKbps*: int
    savingsPct*: float
    capSavingsPct*: float
    qualityLabel*: string
    isExact*: bool
    isSampled*: bool
    sampledCq*: int
    sampledMetricScore*: float
    sampledContent*: ContentType
    previewPath*: string
    note*: string

  EncodeProgress* = object
    outTimeSec*: float
    totalDurationSec*: float
    pct*: float
    fps*: float
    speedX*: float
    currentSizeBytes*: int64
    etaSec*: float
    statusDetail*: string
    finished*: bool
    cancelled*: bool
    errorMsg*: string

  EncodeResult* = object
    success*: bool
    cancelled*: bool
    outputPath*: string
    outputSizeBytes*: int64
    elapsedSec*: float
    avgSpeedX*: float
    verifiedScore*: float
    verifiedMetric*: QualityMetric
    detectedContent*: ContentType
    chosenCq*: int
    caeUsed*: bool
    bloatWarning*: string
    errorMsg*: string

proc isAv1Backend*(b: EncoderBackend): bool {.inline.} =
  b in [ebNvencAv1, ebQsvAv1, ebAmfAv1, ebVaapiAv1, ebCpuSvtAv1, ebCpuSvtAv1Ext,
        ebTurboNvencAv1, ebTurboAv1Gpu, ebTurboSvtAv1]

proc isHevcBackend*(b: EncoderBackend): bool {.inline.} =
  b in [ebNvencHevc, ebQsvHevc, ebAmfHevc, ebVtHevc, ebVaapiHevc, ebCpuX265,
        ebTurboNvencHevc, ebTurboHevcGpu]

proc isVvcBackend*(b: EncoderBackend): bool {.inline.} =
  b in [ebCpuVvenc, ebTurboVvenc]

proc isH264Backend*(b: EncoderBackend): bool {.inline.} =
  b in [ebNvencH264, ebQsvH264, ebAmfH264, ebVtH264, ebVaapiH264, ebCpuX264,
        ebTurboNvenc, ebTurboGpu, ebTurboAll, ebAutoMax]

proc isCpuBackend*(b: EncoderBackend): bool {.inline.} =
  b in [ebCpuX264, ebCpuX265, ebCpuSvtAv1, ebCpuSvtAv1Ext, ebCpuVvenc, ebTurboSvtAv1, ebTurboVvenc]

proc is10BitCapableCodec*(b: EncoderBackend): bool {.inline.} =
  isAv1Backend(b) or isHevcBackend(b) or isVvcBackend(b)

proc defaultTargetForMetric*(m: QualityMetric): float {.inline.} =
  case m
  of qmXpsnr:  41.5
  of qmVmaf:   93.0
  of qmSsimu2: 80.0

proc metricShortName*(m: QualityMetric): string {.inline.} =
  case m
  of qmXpsnr:  "XPSNR"
  of qmVmaf:   "VMAF"
  of qmSsimu2: "SSIMU2"

proc metricRange*(m: QualityMetric): tuple[lo, hi: float] {.inline.} =
  case m
  of qmXpsnr:  (34.0, 48.0)
  of qmVmaf:   (80.0, 98.0)
  of qmSsimu2: (55.0, 92.0)

proc cqRangeForBackend*(b: EncoderBackend): tuple[lo, hi, def: int] {.inline.} =
  if isAv1Backend(b):
    if b in [ebCpuSvtAv1, ebCpuSvtAv1Ext, ebTurboSvtAv1]:
      return (16, 56, 32)
    return (16, 52, 30)
  elif isVvcBackend(b):
    return (18, 48, 30)
  elif isHevcBackend(b):
    return (16, 46, 26)
  else:
    return (14, 44, 24)

proc targetFpsValue*(opt: FpsOption): int =
  case opt
  of foOriginal: 0
  of fo24: 24
  of fo15: 15
  of fo10: 10

proc formatBytes*(bytes: int64): string =
  if bytes < 0: return "0 B"
  let b = float(bytes)
  if b < 1024.0:
    return &"{bytes} B"
  elif b < 1024.0 * 1024.0:
    return &"{b / 1024.0:.1f} KB"
  elif b < 1024.0 * 1024.0 * 1024.0:
    return &"{b / (1024.0 * 1024.0):.1f} MB"
  else:
    return &"{b / (1024.0 * 1024.0 * 1024.0):.2f} GB"

proc formatDuration*(sec: float): string =
  if sec <= 0.0: return "00:00"
  let total = int(round(sec))
  let h = total div 3600
  let m = (total mod 3600) div 60
  let s = total mod 60
  if h > 0:
    return &"{h:02d}:{m:02d}:{s:02d}"
  else:
    return &"{m:02d}:{s:02d}"

proc formatBitrate*(bps: int64): string =
  if bps <= 0: return "unknown"
  if bps >= 1_000_000:
    return &"{float(bps) / 1_000_000.0:.2f} Mbps"
  else:
    return &"{bps div 1000} kbps"

proc preferredExtFor*(backend: EncoderBackend, audioMode: AudioMode): string =
  if isVvcBackend(backend):
    return ".mkv"
  if audioMode in [amOpus96, amOpus64]:
    # MKV handles Opus + AV1/HEVC/H.264 universally without player quirks
    return ".mkv"
  return ".mp4"

proc defaultOutputPath*(inputPath: string, suffix = "_compressed", ext = ".mp4"): string =
  let dotIdx = inputPath.rfind('.')
  let slashIdx = max(inputPath.rfind('\\'), inputPath.rfind('/'))
  let cleanExt = if ext.startsWith("."): ext else: "." & ext
  if dotIdx > slashIdx:
    return inputPath[0 ..< dotIdx] & suffix & cleanExt
  else:
    return inputPath & suffix & cleanExt

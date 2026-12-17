import std/[strformat, strutils, math]

type
  EncoderBackend* = enum
    ebNvencH264 = "h264_nvenc"
    ebNvencHevc = "hevc_nvenc"
    ebQsvH264   = "h264_qsv"
    ebQsvHevc   = "hevc_qsv"
    ebAmfH264   = "h264_amf"
    ebAmfHevc   = "hevc_amf"
    ebCpuX264   = "libx264"
    ebCpuX265   = "libx265"

  EncoderDevice* = object
    backend*: EncoderBackend
    codecName*: string
    displayName*: string
    deviceLabel*: string
    isGpu*: bool
    supportsCudaPipeline*: bool

  CompressionMode* = enum
    cmReductionPct = "Target Reduction %"
    cmQualityCq    = "Constant Quality (CQ/CRF)"
    cmTargetBitrate = "Target Bitrate (kbps)"
    cmTargetSizeMb = "Target Size (MB)"

  ScaleOption* = enum
    soOriginal = "Original (100%)"
    so1080p    = "1080p (1920px max)"
    so720p     = "720p (1280px max)"
    soHalf     = "50% Resolution"

  SpeedPreset* = enum
    spFastest  = "Fastest (p1 / ultrafast)"
    spFast     = "Fast (p2 / superfast)"
    spBalanced = "Balanced (p4 / veryfast)"
    spQuality  = "Quality (p6 / medium)"

  AudioMode* = enum
    amCopy      = "Copy Original (Fastest)"
    amAac128    = "AAC 128 kbps"
    amAac96     = "AAC 96 kbps"
    amNoAudio   = "Strip Audio"

  VideoInfo* = object
    path*: string
    fileSizeBytes*: int64
    durationSec*: float
    width*: int
    height*: int
    fps*: float
    videoCodec*: string
    videoBitrateBps*: int64
    audioCodec*: string
    audioBitrateBps*: int64
    hasAudio*: bool
    containerBitrateBps*: int64

  EncodeSettings* = object
    inputPath*: string
    outputPath*: string
    encoder*: EncoderDevice
    mode*: CompressionMode
    reductionPct*: float       # e.g. 70.0 means 70% smaller (30% of original)
    qualityValue*: int         # CQ/CRF (e.g. 24..34; lower = higher quality)
    targetBitrateKbps*: int    # explicit video bitrate in kbps
    targetSizeMb*: float       # explicit target file size in MB
    scale*: ScaleOption
    preset*: SpeedPreset
    audioMode*: AudioMode
    overwrite*: bool

  SizeEstimate* = object
    estimatedBytes*: int64
    estimatedVideoKbps*: int
    estimatedAudioKbps*: int
    savingsPct*: float
    isExact*: bool
    note*: string

  EncodeProgress* = object
    outTimeSec*: float
    totalDurationSec*: float
    pct*: float
    fps*: float
    speedX*: float
    currentSizeBytes*: int64
    etaSec*: float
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
    errorMsg*: string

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

proc defaultOutputPath*(inputPath: string, suffix = "_compressed"): string =
  let dotIdx = inputPath.rfind('.')
  let slashIdx = max(inputPath.rfind('\\'), inputPath.rfind('/'))
  if dotIdx > slashIdx:
    return inputPath[0 ..< dotIdx] & suffix & ".mp4"
  else:
    return inputPath & suffix & ".mp4"

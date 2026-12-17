import std/[math, strformat]
import types

proc effectiveAudioKbps*(info: VideoInfo, audioMode: AudioMode): int =
  if not info.hasAudio or audioMode == amNoAudio:
    return 0
  case audioMode
  of amCopy:
    if info.audioBitrateBps > 0:
      return int(info.audioBitrateBps div 1000)
    return 128
  of amAac128:
    return 128
  of amAac96:
    return 96
  of amNoAudio:
    return 0

proc scaleAreaFactor*(info: VideoInfo, scale: ScaleOption): float =
  if info.width <= 0 or info.height <= 0:
    return 1.0
  case scale
  of soOriginal:
    return 1.0
  of so1080p:
    if info.width <= 1920 and info.height <= 1080:
      return 1.0
    let ratio = min(1920.0 / float(info.width), 1080.0 / float(info.height))
    return ratio * ratio
  of so720p:
    if info.width <= 1280 and info.height <= 720:
      return 1.0
    let ratio = min(1280.0 / float(info.width), 720.0 / float(info.height))
    return ratio * ratio
  of soHalf:
    return 0.25

proc computeSizeEstimate*(info: VideoInfo, settings: EncodeSettings): SizeEstimate =
  let duration = max(info.durationSec, 1.0)
  let audioKbps = effectiveAudioKbps(info, settings.audioMode)
  let origBytes = max(info.fileSizeBytes, 1'i64)

  case settings.mode
  of cmReductionPct:
    let keepRatio = clamp(1.0 - (settings.reductionPct / 100.0), 0.03, 0.98)
    let targetBytes = int64(float(origBytes) * keepRatio)
    let totalKbps = max(150, int(float(targetBytes) * 8.0 / duration / 1000.0))
    let videoKbps = max(100, totalKbps - audioKbps)
    let actualEstBytes = int64(float(videoKbps + audioKbps) * 1000.0 * duration / 8.0)
    let savings = (1.0 - float(actualEstBytes) / float(origBytes)) * 100.0
    return SizeEstimate(
      estimatedBytes: actualEstBytes,
      estimatedVideoKbps: videoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      isExact: true,
      note: &"Target {videoKbps} kbps video + {audioKbps} kbps audio (VBR)"
    )

  of cmTargetSizeMb:
    let targetBytes = max(1024'i64 * 1024'i64, int64(settings.targetSizeMb * 1024.0 * 1024.0))
    let totalKbps = max(150, int(float(targetBytes) * 8.0 / duration / 1000.0))
    let videoKbps = max(100, totalKbps - audioKbps)
    let actualEstBytes = int64(float(videoKbps + audioKbps) * 1000.0 * duration / 8.0)
    let savings = (1.0 - float(actualEstBytes) / float(origBytes)) * 100.0
    return SizeEstimate(
      estimatedBytes: actualEstBytes,
      estimatedVideoKbps: videoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      isExact: true,
      note: &"Target {videoKbps} kbps video + {audioKbps} kbps audio (VBR)"
    )

  of cmTargetBitrate:
    let videoKbps = max(100, settings.targetBitrateKbps)
    let estBytes = int64(float(videoKbps + audioKbps) * 1000.0 * duration / 8.0)
    let savings = (1.0 - float(estBytes) / float(origBytes)) * 100.0
    return SizeEstimate(
      estimatedBytes: estBytes,
      estimatedVideoKbps: videoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      isExact: true,
      note: &"Fixed target {videoKbps} kbps video + {audioKbps} kbps audio"
    )

  of cmQualityCq:
    # Heuristic for CQ/CRF: screen recordings compress heavily, especially with HEVC.
    # CQ 18 ~ 1.0x reference, every +6 CQ roughly halves bitrate.
    let origVidKbps = max(500.0, float(info.videoBitrateBps) / 1000.0)
    let cq = float(clamp(settings.qualityValue, 14, 46))
    let cqFactor = pow(0.5, (cq - 20.0) / 6.0)
    let codecFactor = case settings.encoder.backend
      of ebNvencHevc, ebQsvHevc, ebAmfHevc, ebCpuX265: 0.68
      else: 1.0
    let resFactor = pow(scaleAreaFactor(info, settings.scale), 0.75)
    # Screen recordings often start at high lossless-ish bitrates; clamp to reasonable bounds
    let estVideoKbps = clamp(int(origVidKbps * cqFactor * codecFactor * resFactor), 150, int(origVidKbps * 1.1))
    let estBytes = int64(float(estVideoKbps + audioKbps) * 1000.0 * duration / 8.0)
    let savings = (1.0 - float(estBytes) / float(origBytes)) * 100.0
    return SizeEstimate(
      estimatedBytes: estBytes,
      estimatedVideoKbps: estVideoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      isExact: false,
      note: &"Approx. for CQ/CRF {settings.qualityValue} (actual depends on screen motion)"
    )

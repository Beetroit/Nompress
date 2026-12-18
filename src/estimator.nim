import std/[math, strformat, strutils]
import types

proc tradeoffWarnings*(settings: EncodeSettings): string =
  ## Surfaces silent single-engine/CAE/scorecard fallbacks so the UI never hides what will actually run.
  var parts: seq[string] = @[]
  if settings.enableDedup and settings.encoder.isTurbo:
    parts.add("VFR Dedup uses single-GPU/CPU (TURBO paused)")
  if settings.enableCae:
    if settings.enableDedup:
      parts.add("CAE skipped (VFR Dedup)")
    elif settings.mode != cmAutoPerceptual:
      parts.add("CAE needs Auto Perceptual mode")
    elif not settings.encoder.isHomogeneous:
      parts.add("CAE skipped (mixed GPUs)")
  if settings.enableDedup and settings.verifyQuality:
    parts.add("Scorecard skipped (VFR)")
  if parts.len > 0:
    return parts.join(" | ")
  return ""

proc effectiveAudioKbps*(info: VideoInfo, audioMode: AudioMode): int =
  if not info.hasAudio or audioMode == amNoAudio:
    return 0
  case audioMode
  of amCopy:
    if info.audioBitrateBps > 0:
      return int(info.audioBitrateBps div 1000)
    return 128
  of amOpus96: 96
  of amOpus64: 64
  of amAac128: 128
  of amAac96:  96
  of amNoAudio: 0

proc scaledDimensions*(info: VideoInfo, scale: ScaleOption): tuple[w: int, h: int] =
  let iw = max(2, info.width)
  let ih = max(2, info.height)
  case scale
  of soOriginal:
    return (iw, ih)
  of so1080p:
    if iw <= 1920 and ih <= 1080:
      return (iw, ih)
    let ratio = min(1920.0 / float(iw), 1080.0 / float(ih))
    return (max(2, int(float(iw) * ratio) and not 1), max(2, int(float(ih) * ratio) and not 1))
  of so720p:
    if iw <= 1280 and ih <= 720:
      return (iw, ih)
    let ratio = min(1280.0 / float(iw), 720.0 / float(ih))
    return (max(2, int(float(iw) * ratio) and not 1), max(2, int(float(ih) * ratio) and not 1))
  of soHalf:
    return (max(2, (iw div 2) and not 1), max(2, (ih div 2) and not 1))

proc scaleAreaFactor*(info: VideoInfo, scale: ScaleOption): float =
  if info.width <= 0 or info.height <= 0:
    return 1.0
  let dims = scaledDimensions(info, scale)
  return (float(dims.w) * float(dims.h)) / (float(info.width) * float(info.height))

proc codecEfficiencyFactor*(backend: EncoderBackend): float =
  case backend
  of ebCpuVvenc, ebTurboVvenc:
    0.42
  of ebCpuSvtAv1, ebCpuSvtAv1Ext, ebTurboSvtAv1:
    0.46
  of ebNvencAv1, ebTurboNvencAv1, ebQsvAv1, ebAmfAv1, ebVaapiAv1, ebTurboAv1Gpu:
    0.54
  of ebCpuX265:
    0.56
  of ebNvencHevc, ebQsvHevc, ebAmfHevc, ebVtHevc, ebVaapiHevc, ebTurboNvencHevc, ebTurboHevcGpu:
    0.64
  of ebAutoOptimal:
    0.56
  of ebCpuX264:
    0.84
  of ebAutoMax, ebNvencH264, ebQsvH264, ebAmfH264, ebVtH264, ebVaapiH264, ebTurboNvenc, ebTurboAll, ebTurboGpu:
    1.0

proc presetEfficiencyFactor*(preset: SpeedPreset): float =
  case preset
  of spFastest:  1.15
  of spFast:     1.04
  of spBalanced: 0.92
  of spQuality:  0.84
  of spArchival: 0.76

proc effectiveOutputFps*(info: VideoInfo, fpsOpt: FpsOption): float =
  let baseFps = if info.fps > 1.0: info.fps else: 30.0
  let tgt = targetFpsValue(fpsOpt)
  if tgt > 0:
    return min(float(tgt), baseFps)
  return baseFps

proc computeQualityLabel*(videoKbps: int, outW, outH: int, outFps, codecEff, presetEff: float): string =
  let pxPerSec = max(1.0, float(outW) * float(outH) * outFps)
  let eqBpp = (float(videoKbps) * 1000.0) / (pxPerSec * codecEff * presetEff)
  if eqBpp >= 0.045:
    return "Razor Sharp"
  elif eqBpp >= 0.016:
    return "Crisp"
  elif eqBpp >= 0.0065:
    return "Good"
  elif eqBpp >= 0.0028:
    return "Fair (static OK)"
  else:
    return "Tight (consider scaling/Perceptual)"

proc bytesForStreams*(videoKbps, audioKbps: int, videoDurSec, audioDurSec: float): int64 =
  let vBytes = float(videoKbps) * 1000.0 * videoDurSec / 8.0
  let aBytes = if audioKbps > 0: float(audioKbps) * 1000.0 * audioDurSec / 8.0 else: 0.0
  int64(vBytes + aBytes)

proc effectiveBackendForEstimate(enc: EncoderDevice): EncoderBackend =
  if enc.workerBackends.len > 0:
    return enc.workerBackends[0]
  return enc.backend

proc buildVbrEstimate(
  info: VideoInfo,
  settings: EncodeSettings,
  targetVideoKbps: int,
  videoDur: float,
  audioDur: float,
  audioKbps: int,
  origBytes: int64
): SizeEstimate =
  let dims = scaledDimensions(info, settings.scale)
  let outFps = effectiveOutputFps(info, settings.fpsOption)
  let effB = effectiveBackendForEstimate(settings.encoder)
  let codecEff = codecEfficiencyFactor(effB)
  let presetEff = presetEfficiencyFactor(settings.preset)
  let pxPerSec = float(dims.w) * float(dims.h) * outFps

  let naturalLowKbps = max(80, int((pxPerSec * 0.0022 / 1000.0) * codecEff * presetEff))
  let naturalHighKbps = max(naturalLowKbps + 80, int((pxPerSec * 0.014 / 1000.0) * codecEff * presetEff))

  let minVidKbps = min(targetVideoKbps, naturalLowKbps)
  let expectedVidKbps = clamp((minVidKbps + min(targetVideoKbps, naturalHighKbps)) div 2, minVidKbps, targetVideoKbps)

  let minBytes = bytesForStreams(minVidKbps, audioKbps, videoDur, audioDur)
  let estBytes = bytesForStreams(expectedVidKbps, audioKbps, videoDur, audioDur)
  let maxBytes = bytesForStreams(targetVideoKbps, audioKbps, videoDur, audioDur)

  let savings = (1.0 - float(estBytes) / float(origBytes)) * 100.0
  let capSavings = (1.0 - float(maxBytes) / float(origBytes)) * 100.0
  let qLabel = computeQualityLabel(expectedVidKbps, dims.w, dims.h, outFps, codecEff, presetEff)

  SizeEstimate(
    estimatedBytes: estBytes,
    minEstimatedBytes: minBytes,
    maxEstimatedBytes: maxBytes,
    estimatedVideoKbps: targetVideoKbps,
    expectedVideoKbps: expectedVidKbps,
    estimatedAudioKbps: audioKbps,
    savingsPct: savings,
    capSavingsPct: capSavings,
    qualityLabel: qLabel,
    isExact: minBytes >= int64(float(maxBytes) * 0.90),
    isSampled: false,
    note: &"Target: {targetVideoKbps}k video + {audioKbps}k audio | {dims.w}x{dims.h} @ {int(round(outFps))}fps | Quality: {qLabel}"
  )

proc computeSizeEstimate*(info: VideoInfo, settings: EncodeSettings): SizeEstimate =
  let duration = max(info.durationSec, 1.0)
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: duration
  let audioDur = if info.audioDurationSec > 0.0: info.audioDurationSec else: duration
  let audioKbps = effectiveAudioKbps(info, settings.audioMode)
  let origBytes = max(info.fileSizeBytes, 1'i64)
  let effB = effectiveBackendForEstimate(settings.encoder)

  case settings.mode
  of cmReductionPct:
    let keepRatio = clamp(1.0 - (settings.reductionPct / 100.0), 0.02, 0.98)
    let targetBytes = int64(float(origBytes) * keepRatio)
    let totalKbps = max(120, int(float(targetBytes) * 8.0 / duration / 1000.0))
    let targetVideoKbps = max(80, totalKbps - audioKbps)
    return buildVbrEstimate(info, settings, targetVideoKbps, videoDur, audioDur, audioKbps, origBytes)

  of cmTargetSizeMb:
    let targetBytes = max(512'i64 * 1024'i64, int64(settings.targetSizeMb * 1024.0 * 1024.0))
    let totalKbps = max(120, int(float(targetBytes) * 8.0 / duration / 1000.0))
    let targetVideoKbps = max(80, totalKbps - audioKbps)
    return buildVbrEstimate(info, settings, targetVideoKbps, videoDur, audioDur, audioKbps, origBytes)

  of cmTargetBitrate:
    let targetVideoKbps = max(80, settings.targetBitrateKbps)
    return buildVbrEstimate(info, settings, targetVideoKbps, videoDur, audioDur, audioKbps, origBytes)

  of cmAutoPerceptual:
    let dims = scaledDimensions(info, settings.scale)
    let outFps = effectiveOutputFps(info, settings.fpsOption)
    let codecEff = codecEfficiencyFactor(effB)
    let presetEff = presetEfficiencyFactor(settings.preset)
    let caeBonus = if settings.enableCae: 0.85 else: 1.0
    let dedupBonus = if settings.enableDedup or settings.contentType == ctScreen: 0.70 else: 1.0

    # Map perceptual target to approximate bitrate multiplier relative to "High" baseline
    let (lo, hi) = metricRange(settings.metric)
    let normQ = clamp((settings.perceptualTarget - lo) / max(1.0, hi - lo), 0.0, 1.0)
    let qMult = 0.45 + 1.15 * normQ

    let origVidKbps = max(400.0, float(info.videoBitrateBps) / 1000.0)
    let pxPerSec = float(dims.w) * float(dims.h) * outFps
    let pixelMidKbps = (pxPerSec * 0.009 / 1000.0) * qMult * codecEff * presetEff * caeBonus * dedupBonus
    let origAnchoredKbps = origVidKbps * 0.42 * qMult * codecEff * presetEff * caeBonus * dedupBonus *
                           pow(scaleAreaFactor(info, settings.scale), 0.72)
    let estVideoKbps = clamp(int(0.55 * pixelMidKbps + 0.45 * origAnchoredKbps), 80, int(origVidKbps * 0.92))
    let minVidKbps = max(80, int(float(estVideoKbps) * 0.50))
    let maxVidKbps = clamp(int(float(estVideoKbps) * 1.55), estVideoKbps, int(origVidKbps))

    let estBytes = bytesForStreams(estVideoKbps, audioKbps, videoDur, audioDur)
    let minBytes = bytesForStreams(minVidKbps, audioKbps, videoDur, audioDur)
    let maxBytes = bytesForStreams(maxVidKbps, audioKbps, videoDur, audioDur)
    let savings = (1.0 - float(estBytes) / float(origBytes)) * 100.0
    let mName = metricShortName(settings.metric)
    let caeTag = if settings.enableCae: " + Per-Scene CAE" else: ""
    return SizeEstimate(
      estimatedBytes: estBytes,
      minEstimatedBytes: minBytes,
      maxEstimatedBytes: maxBytes,
      estimatedVideoKbps: estVideoKbps,
      expectedVideoKbps: estVideoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      capSavingsPct: (1.0 - float(maxBytes) / float(origBytes)) * 100.0,
      qualityLabel: &"{mName} >= {settings.perceptualTarget:.1f}",
      isExact: false,
      isSampled: false,
      note: &"Auto-Pilot: {mName} >= {settings.perceptualTarget:.1f}{caeTag} | {dims.w}x{dims.h} @ {int(round(outFps))}fps (click Sample for exact CQ)"
    )

  of cmQualityCq:
    let dims = scaledDimensions(info, settings.scale)
    let outFps = effectiveOutputFps(info, settings.fpsOption)
    let codecEff = codecEfficiencyFactor(effB)
    let presetEff = presetEfficiencyFactor(settings.preset)

    let origVidKbps = max(400.0, float(info.videoBitrateBps) / 1000.0)
    let cq = float(clamp(settings.qualityValue, 12, 58))
    let cqRef = if isAv1Backend(effB): 28.0 else: 22.0
    let cqFactor = pow(0.5, (cq - cqRef) / 6.0)
    let resFactor = pow(scaleAreaFactor(info, settings.scale), 0.72)
    let fpsFactor = if info.fps > 1.0 and outFps < info.fps:
      pow(outFps / info.fps, 0.70)
    else: 1.0

    let pxPerSec = float(dims.w) * float(dims.h) * outFps
    let pixelMidKbps = (pxPerSec * 0.0085 / 1000.0) * cqFactor * codecEff * presetEff
    let origAnchoredKbps = origVidKbps * 0.30 * cqFactor * codecEff * presetEff * resFactor * fpsFactor
    let estVideoKbps = clamp(int(0.55 * pixelMidKbps + 0.45 * origAnchoredKbps), 80, int(origVidKbps * 0.95))
    let minVidKbps = max(80, int(float(estVideoKbps) * 0.55))
    let maxVidKbps = clamp(int(float(estVideoKbps) * 1.65), estVideoKbps, int(origVidKbps))

    let estBytes = bytesForStreams(estVideoKbps, audioKbps, videoDur, audioDur)
    let minBytes = bytesForStreams(minVidKbps, audioKbps, videoDur, audioDur)
    let maxBytes = bytesForStreams(maxVidKbps, audioKbps, videoDur, audioDur)
    let savings = (1.0 - float(estBytes) / float(origBytes)) * 100.0
    let qLabel = computeQualityLabel(estVideoKbps, dims.w, dims.h, outFps, codecEff, presetEff)

    return SizeEstimate(
      estimatedBytes: estBytes,
      minEstimatedBytes: minBytes,
      maxEstimatedBytes: maxBytes,
      estimatedVideoKbps: estVideoKbps,
      expectedVideoKbps: estVideoKbps,
      estimatedAudioKbps: audioKbps,
      savingsPct: savings,
      capSavingsPct: (1.0 - float(maxBytes) / float(origBytes)) * 100.0,
      qualityLabel: qLabel,
      isExact: false,
      isSampled: false,
      note: &"CQ/CRF {settings.qualityValue} ~{estVideoKbps}k + {audioKbps}k audio | {dims.w}x{dims.h} @ {int(round(outFps))}fps | Quality: {qLabel}"
    )

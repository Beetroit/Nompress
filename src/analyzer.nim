import std/[os, osproc, streams, strutils, strformat, algorithm, atomics]
import types, encoder_args

type
  ChunkRange* = object
    startSec*: float
    durSec*: float
    isLast*: bool

proc probeKeyframeTimes*(ffprobePath, videoPath: string, cancelFlag: CancelFlag = nil): seq[float] {.gcsafe.} =
  ## Fast packet-header scan of source keyframes (~0.1-0.3s) for instant clean split alignment.
  if ffprobePath.len == 0 or not fileExists(videoPath):
    return @[]
  let args = @[
    "-v", "error",
    "-select_streams", "v:0",
    "-skip_frame", "nokey",
    "-show_entries", "packet=pts_time",
    "-of", "csv=p=0",
    videoPath
  ]
  try:
    let p = startProcess(ffprobePath, args = args, options = {poStdErrToStdOut})
    let pid = p.processID()
    registerPid(pid)
    var line = ""
    while p.outputStream().readLine(line):
      if cancelFlag != nil and cancelFlag[].load():
        p.terminate()
        break
      let s = line.strip().strip(chars = {','})
      if s.len > 0 and s != "N/A":
        try:
          let t = parseFloat(s)
          if t >= 0.0:
            result.add(t)
        except ValueError:
          discard
    discard p.waitForExit()
    unregisterPid(pid)
    p.close()
  except OSError:
    return @[]

  if result.len > 1:
    result.sort()

proc detectSceneCuts*(
  ffmpegPath, videoPath: string,
  durationSec: float,
  threshold = 12.0,
  cancelFlag: CancelFlag = nil
): seq[float] {.gcsafe.} =
  ## Ultra-fast downscaled (320px wide) visual scene-cut detection using FFmpeg's scdet filter.
  if ffmpegPath.len == 0 or not fileExists(videoPath) or durationSec < 6.0:
    return @[]
  let args = @[
    "-nostdin", "-hide_banner", "-loglevel", "info",
    "-i", videoPath,
    "-an", "-sn", "-dn",
    "-vf", &"scale=320:-2:flags=fast_bilinear,scdet=t={threshold:.1f},metadata=mode=print:key=lavfi.scd.time:file=-",
    "-f", "null", "-"
  ]
  try:
    let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
    let pid = p.processID()
    registerPid(pid)
    var line = ""
    while p.outputStream().readLine(line):
      if cancelFlag != nil and cancelFlag[].load():
        p.terminate()
        break
      let idx = line.find("lavfi.scd.time=")
      if idx >= 0:
        let val = line[idx + 15 .. ^1].strip()
        try:
          let t = parseFloat(val)
          if t > 1.0 and t < durationSec - 1.0:
            if result.len == 0 or (t - result[^1]) >= 1.5:
              result.add(t)
        except ValueError:
          discard
    discard p.waitForExit()
    unregisterPid(pid)
    p.close()
  except OSError:
    return @[]

  if result.len > 1:
    result.sort()

proc nearestAnchor(anchors: seq[float], target, minAllowed, maxAllowed: float): float =
  var best = target
  var bestDist = 1e18
  for a in anchors:
    if a >= minAllowed and a <= maxAllowed:
      let d = abs(a - target)
      if d < bestDist:
        bestDist = d
        best = a
  return best

proc buildChunkPlan*(
  ffmpegPath, ffprobePath: string,
  info: VideoInfo,
  workerCount: int,
  weights: seq[float],
  useSceneDetect: bool,
  proportional: bool,
  isSlowCpuEncoder: bool,
  cancelFlag: CancelFlag = nil
): seq[ChunkRange] {.gcsafe.} =
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let targetChunks =
    if proportional:
      workerCount
    elif isSlowCpuEncoder:
      # Shorter chunks (~15-25s) maximize multi-core load balance for SVT-AV1 / VVenC & Per-Scene CAE
      clamp(int(videoDur / 20.0), max(workerCount * 2, 4), 128)
    else:
      clamp(int(videoDur / 45.0), max(workerCount * 2, 2), 256)

  if targetChunks <= 1 or videoDur < 6.0:
    return @[ChunkRange(startSec: 0.0, durSec: videoDur, isLast: true)]

  # Gather real split anchors (visual scene cuts if enabled, else instant keyframe index)
  var anchors: seq[float] = @[]
  if useSceneDetect and videoDur <= 1800.0:
    anchors = detectSceneCuts(ffmpegPath, info.path, videoDur, 12.0, cancelFlag)
  if anchors.len < targetChunks div 2:
    let kfs = probeKeyframeTimes(ffprobePath, info.path, cancelFlag)
    if kfs.len > anchors.len:
      anchors = kfs

  # Compute ideal raw split points
  var rawSplits: seq[float] = @[]
  if proportional and weights.len == workerCount:
    var sumW = 0.0
    for w in weights: sumW += max(0.1, w)
    var cursor = 0.0
    for i in 0 ..< targetChunks - 1:
      cursor += videoDur * (max(0.1, weights[i]) / sumW)
      rawSplits.add(cursor)
  else:
    let step = videoDur / float(targetChunks)
    for i in 1 ..< targetChunks:
      rawSplits.add(float(i) * step)

  # Snap raw splits to nearest scene cut / keyframe within +-32% window
  var snapped: seq[float] = @[0.0]
  let avgSeg = videoDur / float(targetChunks)
  let snapRadius = avgSeg * 0.32
  for sp in rawSplits:
    let prev = snapped[^1]
    let minAllowed = max(prev + 2.0, sp - snapRadius)
    let maxAllowed = min(videoDur - 2.0, sp + snapRadius)
    if minAllowed < maxAllowed:
      let chosen = if anchors.len > 0: nearestAnchor(anchors, sp, minAllowed, maxAllowed) else: sp
      if chosen - prev >= 1.5 and videoDur - chosen >= 1.5:
        snapped.add(chosen)

  for i in 0 ..< snapped.len:
    let s = snapped[i]
    let isLast = (i == snapped.len - 1)
    let dur = if isLast: max(0.5, videoDur - s) else: max(0.5, snapped[i + 1] - s)
    result.add(ChunkRange(startSec: s, durSec: dur, isLast: isLast))

proc measureDedupKeptRatio*(
  ffmpegPath: string,
  info: VideoInfo,
  hasMpdecimate: bool,
  cancelFlag: CancelFlag = nil
): float {.gcsafe.} =
  ## Measures fraction of frames KEPT (not dropped as duplicates) by mpdecimate across 2-3 fast
  ## downscaled slices (~0.4s). Returns 1.0 if unavailable or inconclusive.
  if not hasMpdecimate or info.durationSec < 2.0:
    return 1.0

  let fps = if info.fps > 1.0: info.fps else: 30.0
  let dur = min(1.5, info.durationSec * 0.4)
  let expectedPerSlice = max(5.0, fps * dur)
  let pcts = if info.durationSec >= 10.0: @[0.18, 0.50, 0.80]
             elif info.durationSec >= 6.0: @[0.25, 0.65]
             else: @[0.20]

  var totalExpected = 0.0
  var totalKept = 0.0

  for pct in pcts:
    if cancelFlag != nil and cancelFlag[].load():
      return 1.0
    let s = clamp(info.durationSec * pct, 0.0, max(0.0, info.durationSec - dur))
    let args = @[
      "-nostdin", "-hide_banner", "-loglevel", "error",
      "-ss", &"{s:.3f}", "-i", info.path, "-t", &"{dur:.3f}",
      "-an", "-vf", "scale=320:-2:flags=fast_bilinear,mpdecimate=hi=64*12:lo=64*5:frac=0.33",
      "-fps_mode", "vfr", "-progress", "pipe:1", "-nostats",
      "-f", "null", "-"
    ]
    try:
      let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
      let pid = p.processID()
      registerPid(pid)
      var kept = 0
      var line = ""
      while p.outputStream().readLine(line):
        if line.startsWith("frame="):
          try:
            kept = parseInt(line[6 .. ^1].strip())
          except ValueError:
            discard
      discard p.waitForExit()
      unregisterPid(pid)
      p.close()
      if kept > 0:
        totalExpected += expectedPerSlice
        totalKept += float(kept)
    except OSError:
      discard

  if totalExpected > 0.0:
    return clamp(totalKept / totalExpected, 0.05, 1.0)
  return 1.0

proc classifyContentType*(
  ffmpegPath: string,
  info: VideoInfo,
  requested: ContentType,
  hasMpdecimate: bool,
  cancelFlag: CancelFlag = nil
): ContentType {.gcsafe.} =
  ## Fast (~0.4s) content-type detector: distinguishes Screen/UI recordings (high duplicate frame ratio)
  ## from Live Action / Film so encoder params (SVT-AV1 scm=2, film-grain, VFR dedup) auto-tune accurately.
  if requested != ctAuto:
    return requested
  let keptRatio = measureDedupKeptRatio(ffmpegPath, info, hasMpdecimate, cancelFlag)
  if (1.0 - keptRatio) >= 0.35:
    return ctScreen
  return ctLiveAction

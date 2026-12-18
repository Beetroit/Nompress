import std/[os, osproc, streams, strutils, strformat, times, atomics]
import types, estimator, encoder_args

type
  SliceEvalArg = object
    idx: int
    ffmpegPath: string
    info: VideoInfo
    settings: EncodeSettings
    backend: EncoderBackend
    caps: EncoderCaps
    startSec: float
    durSec: float
    cq: int
    resolvedContent: ContentType
    outPath: string
    measureMetric: bool
    metric: QualityMetric
    sizeBytes: int64
    score: float
    ok: bool
    errMsg: string

  PerceptualSearchResult* = object
    ok*: bool
    optimalCq*: int
    achievedScore*: float
    projectedBytes*: int64
    projectedVideoKbps*: int
    savingsPct*: float
    iterations*: int
    errMsg*: string

proc parseXpsnrScore(output: string): tuple[ok: bool, score: float] =
  ## Parses: [Parsed_xpsnr_0 @ ...] XPSNR  y: 37.9588  u: 34.2169  v: 30.9237  (minimum: 30.9237)
  proc parseVal(s: string): float =
    let t = s.strip().toLowerAscii()
    if t == "inf" or t == "+inf" or t == "nan":
      return 99.9
    return parseFloat(t)

  for line in output.splitLines():
    if "XPSNR" in line and "y:" in line:
      let toks = line.splitWhitespace()
      var y = -1.0; var u = -1.0; var v = -1.0; var mn = -1.0
      for i in 0 ..< toks.len - 1:
        try:
          if toks[i] == "y:": y = parseVal(toks[i + 1])
          elif toks[i] == "u:": u = parseVal(toks[i + 1])
          elif toks[i] == "v:": v = parseVal(toks[i + 1])
          elif toks[i] == "(minimum:":
            mn = parseVal(toks[i + 1].strip(chars = {')'}))
        except ValueError:
          discard
      if y >= 0.0:
        if u < 0.0: u = y
        if v < 0.0: v = y
        let weighted = (4.0 * y + u + v) / 6.0
        let finalScore = if mn >= 0.0: min(weighted, mn + 4.0) else: weighted
        return (true, clamp(finalScore, 0.0, 99.9))
  return (false, 0.0)

proc parseVmafScore(output: string): tuple[ok: bool, score: float] =
  for line in output.splitLines():
    let idx = line.find("VMAF score:")
    if idx >= 0:
      let raw = line[idx + 11 .. ^1].strip()
      try:
        return (true, clamp(parseFloat(raw), 0.0, 100.0))
      except ValueError:
        discard
  return (false, 0.0)

proc parseVshipScore(output: string): tuple[ok: bool, score: float] =
  for line in output.splitLines():
    let lo = line.toLowerAscii()
    if "mean" in lo or "average" in lo or "ssimu2" in lo:
      let parts = line.split({':', '=', ' ', '\t'})
      for i in countdown(parts.len - 1, 0):
        let s = parts[i].strip()
        if s.len > 0:
          try:
            let val = parseFloat(s)
            if val >= -100.0 and val <= 100.0:
              return (true, val)
          except ValueError:
            discard
  return (false, 0.0)

proc measureSliceQuality*(
  ffmpegPath: string,
  origPath: string,
  distPath: string,
  startSec: float,
  durSec: float,
  info: VideoInfo,
  scale: ScaleOption,
  metric: QualityMetric,
  caps: FfmpegCaps,
  cancelFlag: CancelFlag = nil
): tuple[ok: bool, score: float, err: string] {.gcsafe.} =
  # Optional GPU SSIMULACRA2 drop-in (vship / ffvship)
  if metric == qmSsimu2 and caps.vshipPath.len > 0 and fileExists(caps.vshipPath):
    let refClip = distPath & ".ref.mkv"
    defer:
      if fileExists(refClip):
        try: removeFile(refClip)
        except OSError: discard
    var refArgs = @["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-ss", &"{startSec:.3f}", "-i", origPath, "-t", &"{durSec:.3f}", "-an"]
    let sc = buildScaleDims(info, scale)
    if sc.needed:
      refArgs.add(["-vf", &"scale={sc.w}:{sc.h}:flags=lanczos"])
    refArgs.add(["-c:v", "libx264", "-preset", "ultrafast", "-qp", "0", refClip])
    let pr = startProcess(ffmpegPath, args = refArgs, options = {poStdErrToStdOut})
    registerPid(pr.processID())
    var tmpLine = ""
    while pr.outputStream().readLine(tmpLine): discard
    let rc = pr.waitForExit()
    unregisterPid(pr.processID())
    pr.close()
    if rc == 0 and fileExists(refClip):
      let pv = startProcess(caps.vshipPath, args = @["--source", refClip, "--encoded", distPath, "-m", "SSIMU2"], options = {poStdErrToStdOut})
      registerPid(pv.processID())
      var vLines: seq[string] = @[]
      while pv.outputStream().readLine(tmpLine): vLines.add(tmpLine)
      discard pv.waitForExit()
      unregisterPid(pv.processID())
      pv.close()
      let parsed = parseVshipScore(vLines.join("\n"))
      if parsed.ok:
        return (true, parsed.score, "")

  # Choose native FFmpeg metric (XPSNR default, VMAF if requested and available)
  let useVmaf = (metric == qmVmaf and caps.hasVmaf) or (not caps.hasXpsnr and caps.hasVmaf)
  let sc = buildScaleDims(info, scale)
  var refChain = "[1:v]settb=1/1000,setpts=N"
  if sc.needed:
    if caps.hasZscale:
      refChain &= &",zscale=w={sc.w}:h={sc.h}:f=lanczos"
    else:
      refChain &= &",scale={sc.w}:{sc.h}:flags=lanczos"
  refChain &= ",format=yuv420p[r]"

  let distChain = "[0:v]settb=1/1000,setpts=N,format=yuv420p[d]"
  let filterName = if useVmaf: "libvmaf=n_threads=4:eof_action=endall" else: "xpsnr=eof_action=endall"
  let lavfi = distChain & ";" & refChain & ";[d][r]" & filterName

  let args = @[
    "-nostdin", "-hide_banner", "-loglevel", "info",
    "-i", distPath,
    "-ss", &"{startSec:.3f}", "-t", &"{durSec:.3f}", "-i", origPath,
    "-an", "-lavfi", lavfi,
    "-f", "null", "-"
  ]

  try:
    let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
    let pid = p.processID()
    registerPid(pid)
    var lines: seq[string] = @[]
    var line = ""
    while p.outputStream().readLine(line):
      if cancelFlag != nil and cancelFlag[].load():
        p.terminate()
        break
      lines.add(line)
    let code = p.waitForExit()
    unregisterPid(pid)
    p.close()

    let outText = lines.join("\n")
    if cancelFlag != nil and cancelFlag[].load():
      return (false, 0.0, "Cancelled")
    if code != 0:
      return (false, 0.0, "Metric check failed (exit " & $code & ")")

    if useVmaf:
      let parsed = parseVmafScore(outText)
      if parsed.ok: return (true, parsed.score, "")
      return (false, 0.0, "Could not parse VMAF score")
    else:
      let parsed = parseXpsnrScore(outText)
      if parsed.ok: return (true, parsed.score, "")
      return (false, 0.0, "Could not parse XPSNR score")
  except OSError as e:
    return (false, 0.0, e.msg)

proc evalSliceWorker(arg: ptr SliceEvalArg) {.thread, gcsafe.} =
  if arg[].backend == ebCpuSvtAv1Ext and arg[].settings.ffmpegCaps.svtAv1EncApp.len > 0:
    let (ok, err) = runExternalSvtAv1Encode(
      arg[].ffmpegPath, arg[].settings.ffmpegCaps.svtAv1EncApp,
      arg[].info, arg[].settings, arg[].outPath,
      startSec = arg[].startSec, durSec = arg[].durSec,
      cqVal = arg[].cq, resolvedContent = arg[].resolvedContent,
      isChunk = true, cpuThreadsCap = 4
    )
    if not ok:
      arg[].ok = false; arg[].errMsg = err; return
  else:
    let args = buildFfmpegArgs(
      arg[].info, arg[].settings, arg[].backend, arg[].caps, arg[].outPath,
      startSec = arg[].startSec, durSec = arg[].durSec,
      isChunk = true, isHeterogeneousChunk = false,
      cpuThreadsCap = (if isCpuBackend(arg[].backend): 4 else: 0),
      cqOverride = arg[].cq, resolvedContent = arg[].resolvedContent,
      forSample = true
    )
    let p = startProcess(arg[].ffmpegPath, args = args, options = {poStdErrToStdOut})
    let pid = p.processID()
    registerPid(pid)
    var errLines: seq[string] = @[]
    var line = ""
    while p.outputStream().readLine(line):
      if line.strip().len > 0 and line.find('=') < 0:
        errLines.add(line.strip())
    let code = p.waitForExit()
    unregisterPid(pid)
    p.close()
    if code != 0 or not fileExists(arg[].outPath):
      arg[].ok = false
      arg[].errMsg = if errLines.len > 0: errLines.join(" | ") else: "exit " & $code
      return

  arg[].sizeBytes = getFileSize(arg[].outPath)
  if arg[].measureMetric:
    let m = measureSliceQuality(
      arg[].ffmpegPath, arg[].info.path, arg[].outPath,
      arg[].startSec, arg[].durSec, arg[].info, arg[].settings.scale,
      arg[].metric, arg[].settings.ffmpegCaps
    )
    if not m.ok:
      arg[].ok = false; arg[].errMsg = m.err; return
    arg[].score = m.score
  arg[].ok = true

proc pickRepresentativeSlices(videoDur: float): tuple[starts: seq[float], durs: seq[float]] =
  if videoDur <= 5.0:
    return (@[0.0], @[max(0.5, videoDur)])
  let d = min(1.5, videoDur * 0.14)
  for pct in [0.18, 0.50, 0.80]:
    let s = clamp(videoDur * pct, 0.0, max(0.0, videoDur - d))
    result.starts.add(s)
    result.durs.add(d)

proc evalCqAcrossSlices(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  backend: EncoderBackend,
  caps: EncoderCaps,
  cq: int,
  resolvedContent: ContentType,
  starts, durs: seq[float],
  tempDir: string,
  iterTag: int,
  measureMetric: bool
): tuple[ok: bool, avgScore: float, projBytes: int64, projVidKbps: int, err: string] {.gcsafe.} =
  let n = starts.len
  let ext = if isVvcBackend(backend): "mkv" else: "mp4"
  var argsArr: array[3, SliceEvalArg]
  var threads: array[3, Thread[ptr SliceEvalArg]]

  for i in 0 ..< n:
    argsArr[i] = SliceEvalArg(
      idx: i,
      ffmpegPath: ffmpegPath,
      info: info,
      settings: settings,
      backend: backend,
      caps: caps,
      startSec: starts[i],
      durSec: durs[i],
      cq: cq,
      resolvedContent: resolvedContent,
      outPath: tempDir / &"eval_{iterTag}_{i}.{ext}",
      measureMetric: measureMetric,
      metric: settings.metric
    )
    createThread(threads[i], evalSliceWorker, addr argsArr[i])

  for i in 0 ..< n:
    joinThread(threads[i])

  var sumBytes = 0'i64
  var sumDur = 0.0
  var sumScore = 0.0
  for i in 0 ..< n:
    if not argsArr[i].ok:
      return (false, 0.0, 0'i64, 0, argsArr[i].errMsg)
    sumBytes += max(0'i64, argsArr[i].sizeBytes - 1600'i64)
    sumDur += argsArr[i].durSec
    sumScore += argsArr[i].score
    if fileExists(argsArr[i].outPath):
      try: removeFile(argsArr[i].outPath)
      except OSError: discard

  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let audioDur = if info.audioDurationSec > 0.0: info.audioDurationSec else: max(1.0, info.durationSec)
  let vidKbps = max(40, int((float(sumBytes) * 8.0 / max(0.5, sumDur)) / 1000.0))
  let audKbps = effectiveAudioKbps(info, settings.audioMode)
  let projBytes = int64(float(bytesForStreams(vidKbps, audKbps, videoDur, audioDur)) * 1.008)
  return (true, sumScore / float(n), projBytes, vidKbps, "")

proc findOptimalCqPerceptual*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  backend: EncoderBackend,
  caps: EncoderCaps,
  resolvedContent: ContentType,
  cancelFlag: CancelFlag = nil,
  onStatus: proc(msg: string) {.closure, gcsafe.} = nil
): PerceptualSearchResult {.gcsafe.} =
  ## ab-av1 style parallel binary search: finds the HIGHEST CQ (smallest file) whose
  ## weighted perceptual score (XPSNR / VMAF / SSIMU2) >= settings.perceptualTarget.
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let (starts, durs) = pickRepresentativeSlices(videoDur)
  let (cqMin, cqMax, cqDef) = cqRangeForBackend(backend)

  let tempDir = getTempDir() / &".vidtool_perc_{getCurrentProcessId()}_{int(epochTime() * 1000.0)}"
  createDir(tempDir)
  defer:
    try: removeDir(tempDir)
    except OSError: discard

  var lo = cqMin
  var hi = cqMax
  var bestCq = cqDef
  var bestScore = 0.0
  var bestBytes = info.fileSizeBytes
  var bestKbps = 0
  var foundPassing = false
  var iters = 0
  let target = settings.perceptualTarget
  let mName = metricShortName(settings.metric)

  # Binary search up to 5 rounds (~±1 CQ precision)
  while lo <= hi and iters < 5:
    if cancelFlag != nil and cancelFlag[].load():
      return PerceptualSearchResult(ok: false, errMsg: "Cancelled")
    inc iters
    let mid = (lo + hi) div 2
    if onStatus != nil:
      onStatus(&"Auto-Pilot ({mName} >= {target:.1f}): probing CQ {mid} (step {iters}/5)...")

    let r = evalCqAcrossSlices(
      ffmpegPath, info, settings, backend, caps, mid, resolvedContent,
      starts, durs, tempDir, iters, measureMetric = true
    )
    if not r.ok:
      return PerceptualSearchResult(ok: false, errMsg: r.err)

    if r.avgScore >= target:
      # Meets perceptual bar -> try higher CQ (even smaller file!)
      foundPassing = true
      bestCq = mid
      bestScore = r.avgScore
      bestBytes = r.projBytes
      bestKbps = r.projVidKbps
      lo = mid + 1
    else:
      # Below perceptual bar -> lower CQ (more bitrate/quality)
      if not foundPassing and r.avgScore > bestScore:
        bestCq = mid
        bestScore = r.avgScore
        bestBytes = r.projBytes
        bestKbps = r.projVidKbps
      hi = mid - 1

  let origBytes = max(1'i64, info.fileSizeBytes)
  let sav = (1.0 - float(bestBytes) / float(origBytes)) * 100.0
  return PerceptualSearchResult(
    ok: true,
    optimalCq: bestCq,
    achievedScore: bestScore,
    projectedBytes: bestBytes,
    projectedVideoKbps: bestKbps,
    savingsPct: sav,
    iterations: iters
  )

proc findChunkAdaptiveCq*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  backend: EncoderBackend,
  caps: EncoderCaps,
  baseCq: int,
  chunkStart, chunkDur: float,
  resolvedContent: ContentType,
  tempDir: string,
  chunkIdx: int,
  cancelFlag: CancelFlag = nil
): int {.gcsafe.} =
  ## Av1an-style Per-Scene CAE: adapts CQ locally inside [baseCq-6 .. baseCq+8] for this scene chunk!
  ## Static/simple scenes get higher CQ (much smaller); high-motion scenes get lower CQ (protected).
  let (cqMin, cqMax, _) = cqRangeForBackend(backend)
  let probeDur = min(1.2, max(0.5, chunkDur * 0.6))
  let probeStart = chunkStart + max(0.0, (chunkDur - probeDur) * 0.4)
  let target = settings.perceptualTarget
  let ext = if isVvcBackend(backend): "mkv" else: "mp4"

  var lo = max(cqMin, baseCq - 6)
  var hi = min(cqMax, baseCq + 8)
  var bestCq = clamp(baseCq, cqMin, cqMax)

  for step in 1 .. 3:
    if cancelFlag != nil and cancelFlag[].load():
      return bestCq
    if lo > hi: break
    let mid = if step == 1: clamp(baseCq + 3, lo, hi) else: (lo + hi) div 2
    let pOut = tempDir / &"cae_{chunkIdx}_{step}.{ext}"
    var ev = SliceEvalArg(
      idx: chunkIdx, ffmpegPath: ffmpegPath, info: info, settings: settings,
      backend: backend, caps: caps, startSec: probeStart, durSec: probeDur,
      cq: mid, resolvedContent: resolvedContent, outPath: pOut,
      measureMetric: true, metric: settings.metric
    )
    evalSliceWorker(addr ev)
    if fileExists(pOut):
      try: removeFile(pOut)
      except OSError: discard
    if not ev.ok:
      return bestCq
    if ev.score >= target:
      bestCq = mid
      lo = mid + 1
    else:
      hi = mid - 1
      if mid <= bestCq:
        bestCq = max(cqMin, mid - 2)
  return bestCq

proc calibrateCqForTargetBytes*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  backend: EncoderBackend,
  caps: EncoderCaps,
  targetBytes: int64,
  resolvedContent: ContentType,
  cancelFlag: CancelFlag = nil,
  onStatus: proc(msg: string) {.closure, gcsafe.} = nil
): PerceptualSearchResult {.gcsafe.} =
  ## Sampled CQ-to-Target-Size binary search (superior quality vs 1-pass VBR for Discord/MB caps).
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let (starts, durs) = pickRepresentativeSlices(videoDur)
  let (cqMin, cqMax, cqDef) = cqRangeForBackend(backend)

  let tempDir = getTempDir() / &".vidtool_szcal_{getCurrentProcessId()}_{int(epochTime() * 1000.0)}"
  createDir(tempDir)
  defer:
    try: removeDir(tempDir)
    except OSError: discard

  # Aim slightly below hard cap (95%) for container overhead margin
  let aimBytes = int64(float(targetBytes) * 0.95)
  var lo = cqMin
  var hi = cqMax
  var bestCq = cqDef
  var bestBytes = targetBytes
  var bestKbps = 0
  var foundUnder = false
  var iters = 0

  while lo <= hi and iters < 4:
    if cancelFlag != nil and cancelFlag[].load():
      return PerceptualSearchResult(ok: false, errMsg: "Cancelled")
    inc iters
    let mid = (lo + hi) div 2
    if onStatus != nil:
      onStatus(&"Calibrating CQ for {formatBytes(targetBytes)} target (step {iters}/4, CQ {mid})...")

    let r = evalCqAcrossSlices(
      ffmpegPath, info, settings, backend, caps, mid, resolvedContent,
      starts, durs, tempDir, iters, measureMetric = false
    )
    if not r.ok:
      return PerceptualSearchResult(ok: false, errMsg: r.err)

    if r.projBytes <= aimBytes:
      foundUnder = true
      bestCq = mid
      bestBytes = r.projBytes
      bestKbps = r.projVidKbps
      # Under target -> try lower CQ (better quality!) while staying under target
      hi = mid - 1
    else:
      if not foundUnder:
        bestCq = mid
        bestBytes = r.projBytes
        bestKbps = r.projVidKbps
      # Too big -> raise CQ (smaller size)
      lo = mid + 1

  let origBytes = max(1'i64, info.fileSizeBytes)
  let sav = (1.0 - float(bestBytes) / float(origBytes)) * 100.0
  return PerceptualSearchResult(
    ok: true,
    optimalCq: bestCq,
    projectedBytes: bestBytes,
    projectedVideoKbps: bestKbps,
    savingsPct: sav,
    iterations: iters
  )

proc verifyOutputQuality*(
  ffmpegPath: string,
  origPath: string,
  outPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  cancelFlag: CancelFlag = nil
): tuple[ok: bool, score: float] {.gcsafe.} =
  ## Fast (~1s) 3-point post-encode perceptual verification scorecard!
  if not fileExists(outPath) or settings.enableDedup:
    # VFR mpdecimate intentionally drops duplicate frames so frame-by-frame PTS differs
    return (false, 0.0)
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let d = min(1.0, videoDur * 0.25)
  let pcts = if videoDur >= 6.0: @[0.20, 0.50, 0.80] else: @[0.15]

  let useVmaf = (settings.metric == qmVmaf and settings.ffmpegCaps.hasVmaf) or
                (not settings.ffmpegCaps.hasXpsnr and settings.ffmpegCaps.hasVmaf)
  let sc = buildScaleDims(info, settings.scale)
  var sumScore = 0.0
  var count = 0

  for pct in pcts:
    if cancelFlag != nil and cancelFlag[].load():
      return (false, 0.0)
    let s = clamp(videoDur * pct, 0.0, max(0.0, videoDur - d))
    # Hybrid fast+accurate seek: seek 2s before target before -i, then exact-trim the last 2s after -i
    # so open-GOP VVC/AV1/HEVC streams align 100% frame-accurately with the source!
    let preSeek = max(0.0, s - 2.0)
    let fineSeek = s - preSeek
    var refChain = &"[1:v]trim=start={fineSeek:.3f}:duration={d:.3f},settb=1/1000,setpts=N"
    if sc.needed:
      if settings.ffmpegCaps.hasZscale:
        refChain &= &",zscale=w={sc.w}:h={sc.h}:f=lanczos"
      else:
        refChain &= &",scale={sc.w}:{sc.h}:flags=lanczos"
    refChain &= ",format=yuv420p[r]"
    let distChain = &"[0:v]trim=start={fineSeek:.3f}:duration={d:.3f},settb=1/1000,setpts=N,format=yuv420p[d]"
    let filt = if useVmaf: "libvmaf=n_threads=4:eof_action=endall" else: "xpsnr=eof_action=endall"
    let args = @[
      "-nostdin", "-hide_banner", "-loglevel", "info",
      "-ss", &"{preSeek:.3f}", "-i", outPath,
      "-ss", &"{preSeek:.3f}", "-i", origPath,
      "-an", "-lavfi", distChain & ";" & refChain & ";[d][r]" & filt,
      "-f", "null", "-"
    ]
    try:
      let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
      let pid = p.processID()
      registerPid(pid)
      var lines: seq[string] = @[]
      var line = ""
      while p.outputStream().readLine(line):
        lines.add(line)
      let code = p.waitForExit()
      unregisterPid(pid)
      p.close()
      if code == 0:
        let txt = lines.join("\n")
        let parsed = if useVmaf: parseVmafScore(txt) else: parseXpsnrScore(txt)
        if parsed.ok:
          sumScore += parsed.score
          inc count
    except OSError:
      discard

  if count > 0:
    return (true, sumScore / float(count))
  return (false, 0.0)

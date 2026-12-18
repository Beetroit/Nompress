import std/[os, osproc, streams, strutils, strformat, times, atomics, locks, math]
import types, estimator, encoder_args, analyzer, perceptual

export CancelFlag, killActiveEncodeProcess, sameFilePath, codecNameForBackend, buildFfmpegArgs

type
  ChunkState = object
    outTimeSec: float
    fps: float
    speedX: float
    sizeBytes: int64
    active: bool
    done: bool
    chosenCq: int

  TurboShared = object
    lock: Lock
    nextIdx: int
    failed: Atomic[bool]
    errorMsg: string
    chunks: array[256, ChunkState]
    chunkStarts: array[256, float]
    chunkDurs: array[256, float]
    chunkIsLast: array[256, bool]
    totalChunks: int
    totalDurationSec: float
    lastEmitTime: float

  TurboWorkerArg = object
    workerIdx: int
    backend: EncoderBackend
    caps: EncoderCaps
    isFastWorker: bool
    reserveTail: int
    proportionalMode: bool
    isHeterogeneous: bool
    baseCq: int
    resolvedContent: ContentType
    ffmpegPath: string
    info: VideoInfo
    settings: EncodeSettings
    tempDir: string
    chunkExt: string
    chunkCount: int
    cancelFlag: CancelFlag
    shared: ptr TurboShared
    onProgress: proc(p: EncodeProgress) {.closure, gcsafe.}

proc pickBestEncoderFor(encoders: seq[EncoderDevice], preferred: openArray[EncoderBackend]): EncoderDevice =
  for want in preferred:
    for e in encoders:
      if e.backend == want:
        return e
  if encoders.len > 0:
    return encoders[0]
  return EncoderDevice()

proc applySmartProfile*(
  profile: SmartProfile,
  encoders: seq[EncoderDevice],
  settings: var EncodeSettings
) =
  settings.profile = profile
  case profile
  of profAutoOptimal:
    settings.encoder = pickBestEncoderFor(encoders, [ebAutoOptimal, ebTurboSvtAv1, ebNvencAv1, ebNvencHevc])
    settings.mode = cmAutoPerceptual
    settings.metric = if settings.ffmpegCaps.hasXpsnr: qmXpsnr elif settings.ffmpegCaps.hasVmaf: qmVmaf else: qmXpsnr
    settings.perceptualTarget = defaultTargetForMetric(settings.metric)
    settings.preset = spQuality
    settings.contentType = ctAuto
    settings.bitDepth = bdAuto
    settings.audioMode = amCopy
    settings.enableCae = false
    settings.enableDedup = false
    settings.verifyQuality = true
    settings.noBloatGuard = true

  of profMaxSpeed:
    settings.encoder = pickBestEncoderFor(encoders, [ebAutoMax, ebTurboNvenc, ebNvencH264, ebAutoOptimal])
    settings.mode = cmReductionPct
    settings.reductionPct = 70.0
    settings.preset = spFastest
    settings.contentType = ctLiveAction
    settings.bitDepth = bd8Bit
    settings.audioMode = amCopy
    settings.enableCae = false
    settings.enableDedup = false
    settings.verifyQuality = false
    settings.noBloatGuard = false

  of profArchival:
    settings.encoder = pickBestEncoderFor(encoders, [ebTurboSvtAv1, ebCpuSvtAv1Ext, ebCpuSvtAv1, ebAutoOptimal])
    settings.mode = cmAutoPerceptual
    settings.metric = if settings.ffmpegCaps.vshipPath.len > 0: qmSsimu2
                      elif settings.ffmpegCaps.hasXpsnr: qmXpsnr
                      else: qmVmaf
    settings.perceptualTarget = case settings.metric
      of qmXpsnr: 43.0
      of qmVmaf: 95.0
      of qmSsimu2: 83.0
    settings.preset = spQuality
    settings.contentType = ctAuto
    settings.bitDepth = bd10Bit
    settings.audioMode = if settings.ffmpegCaps.hasOpus: amOpus96 else: amAac128
    settings.enableCae = true
    settings.enableDedup = false
    settings.verifyQuality = true
    settings.noBloatGuard = true

  of profScreenCrusher:
    settings.encoder = pickBestEncoderFor(encoders, [ebTurboSvtAv1, ebAutoOptimal, ebNvencAv1, ebNvencHevc])
    settings.mode = cmAutoPerceptual
    settings.metric = if settings.ffmpegCaps.hasXpsnr: qmXpsnr else: qmVmaf
    settings.perceptualTarget = if settings.metric == qmXpsnr: 42.0 else: 94.0
    settings.preset = spBalanced
    settings.contentType = ctScreen
    settings.bitDepth = bd10Bit
    settings.audioMode = if settings.ffmpegCaps.hasOpus: amOpus64 else: amAac96
    settings.enableCae = false
    settings.enableDedup = true
    settings.verifyQuality = false
    settings.noBloatGuard = true

  of profDiscord10Mb:
    settings.encoder = pickBestEncoderFor(encoders, [ebAutoOptimal, ebTurboNvencHevc, ebNvencHevc, ebTurboSvtAv1])
    settings.mode = cmTargetSizeMb
    settings.targetSizeMb = 9.4
    settings.preset = spQuality
    settings.contentType = ctAuto
    settings.bitDepth = bdAuto
    settings.audioMode = amAac96
    settings.enableCae = false
    settings.enableDedup = false
    settings.verifyQuality = true
    settings.noBloatGuard = false

  of profShare25Mb:
    settings.encoder = pickBestEncoderFor(encoders, [ebAutoOptimal, ebTurboNvencHevc, ebNvencHevc, ebTurboSvtAv1])
    settings.mode = cmTargetSizeMb
    settings.targetSizeMb = 24.0
    settings.preset = spBalanced
    settings.contentType = ctAuto
    settings.bitDepth = bdAuto
    settings.audioMode = amAac96
    settings.enableCae = false
    settings.enableDedup = false
    settings.verifyQuality = true
    settings.noBloatGuard = false

  of profCustom:
    discard

proc emitTurboProgress(
  shared: ptr TurboShared,
  engineCount: int,
  caeActive: bool,
  onProgress: proc(p: EncodeProgress) {.closure, gcsafe.},
  force = false
) {.gcsafe.} =
  var prog: EncodeProgress
  var shouldEmit = false

  withLock shared[].lock:
    let now = epochTime()
    if not force and (now - shared[].lastEmitTime) < 0.15:
      return
    shared[].lastEmitTime = now
    shouldEmit = true

    var sumTime = 0.0
    var sumFps = 0.0
    var sumSpeed = 0.0
    var sumSize = 0'i64
    var doneCount = 0
    for i in 0 ..< shared[].totalChunks:
      let c = shared[].chunks[i]
      sumTime += c.outTimeSec
      sumSize += c.sizeBytes
      if c.active:
        sumFps += c.fps
        sumSpeed += c.speedX
      if c.done:
        inc doneCount

    prog.totalDurationSec = shared[].totalDurationSec
    prog.outTimeSec = min(sumTime, shared[].totalDurationSec)
    if shared[].totalDurationSec > 0.0:
      prog.pct = clamp((prog.outTimeSec / shared[].totalDurationSec) * 98.0, 0.0, 98.0)
    prog.fps = sumFps
    prog.speedX = sumSpeed
    prog.currentSizeBytes = sumSize
    if sumSpeed > 0.0 and shared[].totalDurationSec > prog.outTimeSec:
      prog.etaSec = (shared[].totalDurationSec - prog.outTimeSec) / sumSpeed
    let caeTag = if caeActive: " CAE" else: ""
    prog.statusDetail = &"Parallel {engineCount}x{caeTag} ({doneCount}/{shared[].totalChunks} scenes)"

  if shouldEmit:
    onProgress(prog)

proc claimNextChunk(arg: TurboWorkerArg): int {.gcsafe.} =
  withLock arg.shared[].lock:
    if arg.proportionalMode:
      let idx = arg.workerIdx
      if idx >= arg.chunkCount or arg.shared[].chunks[idx].active or arg.shared[].chunks[idx].done:
        return -1
      arg.shared[].chunks[idx].active = true
      return idx
    else:
      let idx = arg.shared[].nextIdx
      if idx >= arg.chunkCount:
        return -1
      if not arg.isFastWorker and idx >= (arg.chunkCount - arg.reserveTail):
        return -1
      inc arg.shared[].nextIdx
      arg.shared[].chunks[idx].active = true
      return idx

proc turboChunkWorker(arg: TurboWorkerArg) {.thread, gcsafe.} =
  let totalWorkers = max(1, arg.settings.encoder.workerBackends.len)
  let cpuCap =
    if arg.backend in [ebCpuSvtAv1, ebCpuSvtAv1Ext, ebCpuVvenc]:
      max(2, countProcessors() div totalWorkers)
    elif arg.backend in [ebCpuX264, ebCpuX265]:
      max(2, countProcessors() - 2)
    else: 0

  let caeActive = arg.settings.enableCae and arg.settings.mode == cmAutoPerceptual and
                  not arg.isHeterogeneous

  while true:
    if arg.cancelFlag != nil and arg.cancelFlag[].load():
      return
    if arg.shared[].failed.load():
      return

    let idx = claimNextChunk(arg)
    if idx < 0:
      return

    let startSec = arg.shared[].chunkStarts[idx]
    let isLast = arg.shared[].chunkIsLast[idx]
    let segDur = arg.shared[].chunkDurs[idx]
    let outChunk = arg.tempDir / &"chunk_{idx:03d}.{arg.chunkExt}"

    var chunkCq = arg.baseCq
    if caeActive and chunkCq >= 0 and segDur >= 3.0:
      chunkCq = findChunkAdaptiveCq(
        arg.ffmpegPath, arg.info, arg.settings, arg.backend, arg.caps,
        arg.baseCq, startSec, segDur, arg.resolvedContent,
        arg.tempDir, idx, arg.cancelFlag
      )
      withLock arg.shared[].lock:
        arg.shared[].chunks[idx].chosenCq = chunkCq

    if arg.cancelFlag != nil and arg.cancelFlag[].load():
      return

    # Optional external drop-in SvtAv1EncApp worker path
    if arg.backend == ebCpuSvtAv1Ext and arg.settings.ffmpegCaps.svtAv1EncApp.len > 0:
      let t0 = epochTime()
      let (ok, err) = runExternalSvtAv1Encode(
        arg.ffmpegPath, arg.settings.ffmpegCaps.svtAv1EncApp,
        arg.info, arg.settings, outChunk,
        startSec = startSec, durSec = if isLast: -1.0 else: segDur,
        cqVal = if chunkCq >= 0: chunkCq else: arg.settings.qualityValue,
        resolvedContent = arg.resolvedContent,
        isChunk = true, cpuThreadsCap = cpuCap, cancelFlag = arg.cancelFlag
      )
      if arg.cancelFlag != nil and arg.cancelFlag[].load():
        return
      if not ok:
        withLock arg.shared[].lock:
          if arg.shared[].errorMsg.len == 0:
            arg.shared[].errorMsg = &"[SvtAv1EncApp chunk {idx}] {err}"
        arg.shared[].failed.store(true)
        killActiveEncodeProcess()
        return
      let dt = max(0.05, epochTime() - t0)
      let fsz = if fileExists(outChunk): getFileSize(outChunk) else: 0'i64
      withLock arg.shared[].lock:
        arg.shared[].chunks[idx].outTimeSec = segDur
        arg.shared[].chunks[idx].fps = 0.0
        arg.shared[].chunks[idx].speedX = segDur / dt
        arg.shared[].chunks[idx].sizeBytes = fsz
        arg.shared[].chunks[idx].active = false
        arg.shared[].chunks[idx].done = true
      emitTurboProgress(arg.shared, totalWorkers, caeActive, arg.onProgress, force = true)
      continue

    let args = buildFfmpegArgs(
      arg.info, arg.settings, arg.backend, arg.caps, outChunk,
      startSec = startSec,
      durSec = if isLast: -1.0 else: segDur,
      isChunk = true,
      isHeterogeneousChunk = arg.isHeterogeneous,
      cpuThreadsCap = cpuCap,
      cqOverride = chunkCq,
      resolvedContent = arg.resolvedContent
    )

    let p = startProcess(arg.ffmpegPath, args = args, options = {poStdErrToStdOut})
    let pid = p.processID()
    registerPid(pid)

    var curTime = 0.0
    var curFps = 0.0
    var curSpeed = 0.0
    var curSize = 0'i64
    var errLines: seq[string] = @[]

    let strm = p.outputStream()
    var line = ""
    while strm.readLine(line):
      if (arg.cancelFlag != nil and arg.cancelFlag[].load()) or arg.shared[].failed.load():
        p.terminate()
        break

      let eqIdx = line.find('=')
      if eqIdx > 0:
        let key = line[0 ..< eqIdx].strip()
        let val = line[eqIdx + 1 .. ^1].strip()
        case key
        of "out_time_us":
          try:
            let us = parseBiggestInt(val)
            if us >= 0: curTime = min(float(us) / 1_000_000.0, segDur)
          except ValueError: discard
        of "fps":
          try: curFps = parseFloat(val)
          except ValueError: discard
        of "speed":
          var s = val
          if s.endsWith("x"): s = s[0 ..< ^1]
          try:
            let sp = parseFloat(s)
            if sp > 0.0: curSpeed = sp
          except ValueError: discard
        of "total_size":
          try: curSize = parseBiggestInt(val)
          except ValueError: discard
        of "progress":
          withLock arg.shared[].lock:
            arg.shared[].chunks[idx].outTimeSec = curTime
            arg.shared[].chunks[idx].fps = curFps
            arg.shared[].chunks[idx].speedX = curSpeed
            arg.shared[].chunks[idx].sizeBytes = curSize
          emitTurboProgress(arg.shared, totalWorkers, caeActive, arg.onProgress)
        else:
          discard
      else:
        if line.strip().len > 0:
          errLines.add(line.strip())

    let exitCode = p.waitForExit()
    unregisterPid(pid)
    p.close()

    if (arg.cancelFlag != nil and arg.cancelFlag[].load()) or arg.shared[].failed.load():
      return

    if exitCode != 0:
      let msg = &"[{codecNameForBackend(arg.backend)} chunk {idx}] " &
        (if errLines.len > 0: errLines.join(" | ") else: "exit " & $exitCode)
      withLock arg.shared[].lock:
        if arg.shared[].errorMsg.len == 0:
          arg.shared[].errorMsg = msg
      arg.shared[].failed.store(true)
      killActiveEncodeProcess()
      return

    var finalChunkSize = curSize
    if fileExists(outChunk):
      finalChunkSize = getFileSize(outChunk)

    withLock arg.shared[].lock:
      arg.shared[].chunks[idx].outTimeSec = segDur
      arg.shared[].chunks[idx].fps = 0.0
      arg.shared[].chunks[idx].speedX = 0.0
      arg.shared[].chunks[idx].sizeBytes = finalChunkSize
      arg.shared[].chunks[idx].active = false
      arg.shared[].chunks[idx].done = true
    emitTurboProgress(arg.shared, totalWorkers, caeActive, arg.onProgress, force = true)

proc finalizePostChecks(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  outPath: string,
  elapsed: float,
  avgSpeed: float,
  resolvedContent: ContentType,
  chosenCq: int,
  caeUsed: bool,
  cancelFlag: CancelFlag,
  onProgress: proc(p: EncodeProgress) {.closure, gcsafe.}
): EncodeResult {.gcsafe.} =
  var outSize = 0'i64
  if fileExists(outPath):
    outSize = getFileSize(outPath)

  var verifiedScore = 0.0
  if settings.verifyQuality and not settings.enableDedup and info.durationSec >= 2.0:
    onProgress(EncodeProgress(
      outTimeSec: info.durationSec,
      totalDurationSec: info.durationSec,
      pct: 99.0,
      currentSizeBytes: outSize,
      statusDetail: "Verifying perceptual quality scorecard..."
    ))
    let vr = verifyOutputQuality(ffmpegPath, info.path, outPath, info, settings, cancelFlag)
    if vr.ok:
      verifiedScore = vr.score

  var bloatWarn = ""
  if settings.noBloatGuard and info.fileSizeBytes > 0 and outSize >= int64(float(info.fileSizeBytes) * 0.95):
    bloatWarn = "Warning: Output is >=95% of source size (source is already tightly compressed). Try a lower perceptual target or Parallel SVT-AV1 / VVenC."

  onProgress(EncodeProgress(
    outTimeSec: info.durationSec,
    totalDurationSec: info.durationSec,
    pct: 100.0,
    speedX: avgSpeed,
    currentSizeBytes: outSize,
    finished: true
  ))

  return EncodeResult(
    success: true,
    cancelled: false,
    outputPath: outPath,
    outputSizeBytes: outSize,
    elapsedSec: elapsed,
    avgSpeedX: avgSpeed,
    verifiedScore: verifiedScore,
    verifiedMetric: settings.metric,
    detectedContent: resolvedContent,
    chosenCq: chosenCq,
    caeUsed: caeUsed,
    bloatWarning: bloatWarn,
    errorMsg: ""
  )

proc runTurboEncode(
  ffmpegPath, ffprobePath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  baseCq: int,
  resolvedContent: ContentType,
  startTime: float,
  cancelFlag: CancelFlag,
  onProgress: proc(p: EncodeProgress) {.closure, gcsafe.}
): EncodeResult {.gcsafe.} =
  let workers = settings.encoder.workerBackends
  let workerCount = workers.len
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let isHetero = not settings.encoder.isHomogeneous
  let isSlowCpu = workers[0] in [ebCpuSvtAv1, ebCpuSvtAv1Ext, ebCpuVvenc]
  let caeActive = settings.enableCae and settings.mode == cmAutoPerceptual and not isHetero

  var weights = newSeq[float](workerCount)
  var maxWeight = 1.0
  for i in 0 ..< workerCount:
    let w = if i < settings.encoder.workerWeights.len and settings.encoder.workerWeights[i] > 0.0:
      settings.encoder.workerWeights[i]
    else: 1.0
    weights[i] = w
    if w > maxWeight: maxWeight = w

  let proportional = (videoDur <= 150.0 and workerCount >= 2 and not isSlowCpu and not caeActive)
  let useSceneDetect = (caeActive or (isSlowCpu and settings.preset in [spQuality, spArchival])) and
                       settings.ffmpegCaps.hasScdet

  onProgress(EncodeProgress(
    totalDurationSec: videoDur,
    pct: 2.0,
    statusDetail: if useSceneDetect: "Detecting scene boundaries..." else: "Aligning chunk keyframes..."
  ))

  let plan = buildChunkPlan(
    ffmpegPath, ffprobePath, info, workerCount, weights,
    useSceneDetect = useSceneDetect,
    proportional = proportional,
    isSlowCpuEncoder = isSlowCpu,
    cancelFlag = cancelFlag
  )
  let chunkCount = min(plan.len, 256)

  # MKV intermediate chunks preserve AV1/HEVC/VVC B-frame pyramids cleanly during concat!
  let useMkvChunks = isAv1Backend(workers[0]) or isVvcBackend(workers[0]) or
                     settings.outputPath.toLowerAscii().endsWith(".mkv") or
                     (not isHetero and settings.preset != spFastest)
  let chunkExt = if useMkvChunks: "mkv" else: "mp4"

  let outDir = parentDir(settings.outputPath)
  let baseDir = if outDir.len > 0 and dirExists(outDir): outDir else: getTempDir()
  let tempDir = baseDir / &".vidtool_turbo_{getCurrentProcessId()}_{int(startTime)}"
  createDir(tempDir)
  defer:
    try: removeDir(tempDir)
    except OSError: discard

  var shared: TurboShared
  initLock(shared.lock)
  shared.nextIdx = 0
  shared.failed.store(false)
  shared.totalChunks = chunkCount
  shared.totalDurationSec = videoDur
  shared.lastEmitTime = 0.0

  for i in 0 ..< chunkCount:
    shared.chunkStarts[i] = plan[i].startSec
    shared.chunkDurs[i] = plan[i].durSec
    shared.chunkIsLast[i] = plan[i].isLast

  let reserveTail = if workerCount >= 2: max(1, workerCount - 1) else: 0
  var threads = newSeq[Thread[TurboWorkerArg]](workerCount)
  for i in 0 ..< workerCount:
    let wCaps = if i < settings.encoder.workerCaps.len: settings.encoder.workerCaps[i] else: settings.encoder.caps
    let wArg = TurboWorkerArg(
      workerIdx: i,
      backend: workers[i],
      caps: wCaps,
      isFastWorker: weights[i] >= (maxWeight * 0.70),
      reserveTail: reserveTail,
      proportionalMode: proportional and (chunkCount == workerCount),
      isHeterogeneous: isHetero,
      baseCq: baseCq,
      resolvedContent: resolvedContent,
      ffmpegPath: ffmpegPath,
      info: info,
      settings: settings,
      tempDir: tempDir,
      chunkExt: chunkExt,
      chunkCount: chunkCount,
      cancelFlag: cancelFlag,
      shared: addr shared,
      onProgress: onProgress
    )
    createThread(threads[i], turboChunkWorker, wArg)

  for i in 0 ..< workerCount:
    joinThread(threads[i])

  let elapsedAfterChunks = epochTime() - startTime
  if cancelFlag != nil and cancelFlag[].load():
    return EncodeResult(
      success: false, cancelled: true, outputPath: settings.outputPath,
      elapsedSec: elapsedAfterChunks, errorMsg: "Cancelled by user."
    )

  if shared.failed.load():
    return EncodeResult(
      success: false, cancelled: false, outputPath: settings.outputPath,
      elapsedSec: elapsedAfterChunks, errorMsg: shared.errorMsg
    )

  # Concatenate chunks losslessly
  onProgress(EncodeProgress(
    outTimeSec: info.durationSec,
    totalDurationSec: info.durationSec,
    pct: 98.5,
    statusDetail: &"Joining {chunkCount} scenes..."
  ))

  let listPath = tempDir / "chunks.txt"
  var listLines: seq[string] = @[]
  for i in 0 ..< chunkCount:
    let fname = &"chunk_{i:03d}.{chunkExt}"
    listLines.add(&"file '{fname}'")
  writeFile(listPath, listLines.join("\n") & "\n")

  var concatArgs = @[
    "-nostdin", "-hide_banner", "-loglevel", "error",
    if settings.overwrite: "-y" else: "-n",
    "-f", "concat", "-safe", "0",
    "-i", listPath
  ]
  if info.hasAudio and settings.audioMode != amNoAudio:
    concatArgs.add(["-i", settings.inputPath, "-map", "0:v:0", "-map", "1:a:0?", "-c:v", "copy"])
    addAudioArgs(concatArgs, info, settings)
  else:
    concatArgs.add(["-c:v", "copy", "-an"])
  let outLower = settings.outputPath.toLowerAscii()
  if isHevcBackend(workers[0]) and outLower.endsWith(".mp4"):
    concatArgs.add(["-tag:v", "hvc1"])
  if outLower.endsWith(".mp4"):
    concatArgs.add(["-movflags", "+faststart"])
  concatArgs.add(settings.outputPath)

  let cp = startProcess(ffmpegPath, args = concatArgs, options = {poStdErrToStdOut})
  let cpid = cp.processID()
  registerPid(cpid)
  var cErr: seq[string] = @[]
  var cLine = ""
  while cp.outputStream().readLine(cLine):
    if cLine.strip().len > 0:
      cErr.add(cLine.strip())
  let cCode = cp.waitForExit()
  unregisterPid(cpid)
  cp.close()

  let totalElapsed = epochTime() - startTime
  if cCode != 0:
    return EncodeResult(
      success: false, cancelled: false, outputPath: settings.outputPath,
      elapsedSec: totalElapsed,
      errorMsg: "Concat failed: " & (if cErr.len > 0: cErr.join("\n") else: "exit " & $cCode)
    )

  let avgSpeed = if totalElapsed > 0.0: info.durationSec / totalElapsed else: 0.0
  return finalizePostChecks(
    ffmpegPath, info, settings, settings.outputPath, totalElapsed, avgSpeed,
    resolvedContent, baseCq, caeActive, cancelFlag, onProgress
  )

proc runEncode*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  cancelFlag: CancelFlag,
  onProgress: proc(p: EncodeProgress) {.closure, gcsafe.},
  ffprobePath = ""
): EncodeResult {.gcsafe.} =
  if sameFilePath(settings.inputPath, settings.outputPath):
    return EncodeResult(
      success: false, cancelled: false, outputPath: settings.outputPath,
      errorMsg: "Input and output file paths cannot be the same file."
    )

  let startTime = epochTime()
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let primaryBackend = if settings.encoder.workerBackends.len > 0: settings.encoder.workerBackends[0] else: settings.encoder.backend
  let primaryCaps = if settings.encoder.workerCaps.len > 0: settings.encoder.workerCaps[0] else: settings.encoder.caps

  # Step 1: Content-Type Intelligence (~0.4s when Auto & not Fastest; reuse Sample/Probe result if available)
  var resolvedContent = if settings.sampledContent != ctAuto: settings.sampledContent else: settings.contentType
  if resolvedContent == ctAuto and settings.preset != spFastest:
    onProgress(EncodeProgress(totalDurationSec: videoDur, pct: 0.5, statusDetail: "Analyzing content type..."))
    resolvedContent = classifyContentType(ffmpegPath, info, settings.contentType, settings.ffmpegCaps.hasMpdecimate, cancelFlag)
  elif resolvedContent == ctAuto:
    resolvedContent = ctLiveAction

  if cancelFlag != nil and cancelFlag[].load():
    return EncodeResult(success: false, cancelled: true, outputPath: settings.outputPath, elapsedSec: epochTime() - startTime, errorMsg: "Cancelled by user.")

  # Step 2: Perceptual Auto-Pilot or CQ-to-Target-Size Calibration (skip if Sample/Probe already found CQ!)
  var chosenCq = -1
  if settings.sampledCqOverride > 0 and settings.mode in [cmAutoPerceptual, cmTargetSizeMb, cmReductionPct]:
    chosenCq = settings.sampledCqOverride
    onProgress(EncodeProgress(totalDurationSec: videoDur, pct: 1.5, statusDetail: &"Reusing sampled CQ {chosenCq}..."))
  elif settings.mode == cmAutoPerceptual:
    let searchRes = findOptimalCqPerceptual(
      ffmpegPath, info, settings, primaryBackend, primaryCaps, resolvedContent, cancelFlag,
      onStatus = proc(msg: string) =
        onProgress(EncodeProgress(totalDurationSec: videoDur, pct: 1.5, statusDetail: msg))
    )
    if cancelFlag != nil and cancelFlag[].load():
      return EncodeResult(success: false, cancelled: true, outputPath: settings.outputPath, elapsedSec: epochTime() - startTime, errorMsg: "Cancelled by user.")
    if searchRes.ok:
      chosenCq = searchRes.optimalCq
    else:
      # Fallback gracefully to codec default CQ if metric probe fails
      chosenCq = cqRangeForBackend(primaryBackend).def
  elif settings.mode in [cmTargetSizeMb, cmReductionPct] and settings.preset != spFastest and settings.encoder.isHomogeneous:
    let targetBytes =
      if settings.mode == cmTargetSizeMb:
        max(512'i64 * 1024'i64, int64(settings.targetSizeMb * 1024.0 * 1024.0))
      else:
        int64(float(max(1'i64, info.fileSizeBytes)) * clamp(1.0 - settings.reductionPct / 100.0, 0.02, 0.98))
    let calRes = calibrateCqForTargetBytes(
      ffmpegPath, info, settings, primaryBackend, primaryCaps, targetBytes, resolvedContent, cancelFlag,
      onStatus = proc(msg: string) =
        onProgress(EncodeProgress(totalDurationSec: videoDur, pct: 1.5, statusDetail: msg))
    )
    if cancelFlag != nil and cancelFlag[].load():
      return EncodeResult(success: false, cancelled: true, outputPath: settings.outputPath, elapsedSec: epochTime() - startTime, errorMsg: "Cancelled by user.")
    if calRes.ok:
      chosenCq = calRes.optimalCq

  # Step 3: Parallel Scene-Chunked Encode (skip chunking when VFR dedup is active for rock-solid A/V sync)
  let canParallel = settings.encoder.isTurbo and settings.encoder.workerBackends.len >= 2 and
                    videoDur >= 6.0 and not settings.enableDedup
  if canParallel:
    return runTurboEncode(
      ffmpegPath, ffprobePath, info, settings, chosenCq, resolvedContent,
      startTime, cancelFlag, onProgress
    )

  # Step 4: Single-Stream Encode
  if primaryBackend == ebCpuSvtAv1Ext and settings.ffmpegCaps.svtAv1EncApp.len > 0:
    onProgress(EncodeProgress(totalDurationSec: videoDur, pct: 10.0, statusDetail: "Encoding via drop-in SvtAv1EncApp..."))
    let (ok, err) = runExternalSvtAv1Encode(
      ffmpegPath, settings.ffmpegCaps.svtAv1EncApp,
      info, settings, settings.outputPath,
      cqVal = if chosenCq >= 0: chosenCq else: settings.qualityValue,
      resolvedContent = resolvedContent, isChunk = false, cancelFlag = cancelFlag
    )
    let elapsed = epochTime() - startTime
    if not ok:
      return EncodeResult(success: false, cancelled: (cancelFlag != nil and cancelFlag[].load()),
                          outputPath: settings.outputPath, elapsedSec: elapsed, errorMsg: err)
    let avgSp = if elapsed > 0.0: info.durationSec / elapsed else: 0.0
    return finalizePostChecks(ffmpegPath, info, settings, settings.outputPath, elapsed, avgSp,
                              resolvedContent, chosenCq, false, cancelFlag, onProgress)

  let args = buildFfmpegArgs(
    info, settings, primaryBackend, primaryCaps, settings.outputPath,
    cqOverride = chosenCq, resolvedContent = resolvedContent
  )

  let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
  let pid = p.processID()
  registerPid(pid)

  var prog = EncodeProgress(totalDurationSec: info.durationSec)
  var lastSpeedSum = 0.0
  var speedCount = 0
  var errLines: seq[string] = @[]

  let strm = p.outputStream()
  var line = ""
  while strm.readLine(line):
    if cancelFlag != nil and cancelFlag[].load():
      p.terminate()
      discard p.waitForExit()
      unregisterPid(pid)
      p.close()
      prog.cancelled = true
      onProgress(prog)
      return EncodeResult(
        success: false, cancelled: true, outputPath: settings.outputPath,
        elapsedSec: epochTime() - startTime, errorMsg: "Cancelled by user."
      )

    let eqIdx = line.find('=')
    if eqIdx > 0:
      let key = line[0 ..< eqIdx].strip()
      let val = line[eqIdx + 1 .. ^1].strip()
      case key
      of "out_time_us":
        try:
          let us = parseBiggestInt(val)
          if us >= 0:
            prog.outTimeSec = float(us) / 1_000_000.0
            if info.durationSec > 0.0:
              prog.pct = clamp((prog.outTimeSec / info.durationSec) * 98.0, 0.0, 98.0)
        except ValueError: discard
      of "fps":
        try: prog.fps = parseFloat(val)
        except ValueError: discard
      of "speed":
        var s = val
        if s.endsWith("x"): s = s[0 ..< ^1]
        try:
          let sp = parseFloat(s)
          if sp > 0.0:
            prog.speedX = sp
            lastSpeedSum += sp
            inc speedCount
        except ValueError: discard
      of "total_size":
        try: prog.currentSizeBytes = parseBiggestInt(val)
        except ValueError: discard
      of "progress":
        if prog.speedX > 0.0 and info.durationSec > prog.outTimeSec:
          prog.etaSec = (info.durationSec - prog.outTimeSec) / prog.speedX
        let cqTag = if chosenCq >= 0: &"CQ {chosenCq} | " else: ""
        let cTag = if resolvedContent == ctScreen: "Screen" elif resolvedContent == ctAnimation: "Anime" else: "Live"
        let modeTag = if settings.enableDedup and settings.encoder.isTurbo: " | Single-engine (VFR Dedup)" else: ""
        prog.statusDetail = &"{cqTag}{cTag}{modeTag}"
        onProgress(prog)
      else:
        discard
    else:
      if line.strip().len > 0:
        errLines.add(line.strip())

  let exitCode = p.waitForExit()
  unregisterPid(pid)
  p.close()
  let elapsed = epochTime() - startTime

  if cancelFlag != nil and cancelFlag[].load():
    return EncodeResult(
      success: false, cancelled: true, outputPath: settings.outputPath,
      elapsedSec: elapsed, errorMsg: "Cancelled by user."
    )

  if exitCode != 0:
    let errText = if errLines.len > 0: errLines.join("\n") else: "FFmpeg exited with code " & $exitCode
    return EncodeResult(
      success: false, cancelled: false, outputPath: settings.outputPath,
      elapsedSec: elapsed, errorMsg: errText
    )

  let avgSpeed = if speedCount > 0: lastSpeedSum / float(speedCount) else: (if elapsed > 0.0: info.durationSec / elapsed else: 0.0)
  return finalizePostChecks(
    ffmpegPath, info, settings, settings.outputPath, elapsed, avgSpeed,
    resolvedContent, chosenCq, false, cancelFlag, onProgress
  )

proc renderPreviewClip*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings,
  backend: EncoderBackend,
  caps: EncoderCaps,
  cqOverride: int,
  resolvedContent: ContentType
): string {.gcsafe.} =
  ## Renders a real playable ~3s preview clip from the middle of the video using exact final settings
  ## into the system temp folder so users can inspect sharpness/text before committing to a long encode.
  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let previewDur = min(3.0, max(1.0, videoDur))
  let previewStart = if videoDur > 4.0: clamp(videoDur * 0.50 - previewDur * 0.5, 0.0, videoDur - previewDur) else: 0.0
  let ext = preferredExtFor(backend, settings.audioMode)
  let outP = getTempDir() / ("vidtool_preview" & ext)

  if backend == ebCpuSvtAv1Ext and settings.ffmpegCaps.svtAv1EncApp.len > 0:
    let (ok, _) = runExternalSvtAv1Encode(
      ffmpegPath, settings.ffmpegCaps.svtAv1EncApp,
      info, settings, outP,
      startSec = previewStart, durSec = previewDur,
      cqVal = if cqOverride > 0: cqOverride else: settings.qualityValue,
      resolvedContent = resolvedContent, isChunk = true
    )
    if ok and fileExists(outP): return outP
    return ""

  var prevSettings = settings
  prevSettings.overwrite = true
  let args = buildFfmpegArgs(
    info, prevSettings, backend, caps, outP,
    startSec = previewStart, durSec = previewDur,
    isChunk = false, isHeterogeneousChunk = false,
    cqOverride = cqOverride, resolvedContent = resolvedContent,
    forSample = false
  )
  # Remove -progress pipe:1 -nostats since preview is silent and fast
  var cleanArgs: seq[string] = @[]
  var skipNext = false
  for a in args:
    if skipNext:
      skipNext = false; continue
    if a == "-progress":
      skipNext = true; continue
    if a == "-nostats":
      continue
    cleanArgs.add(a)

  try:
    let p = startProcess(ffmpegPath, args = cleanArgs, options = {poStdErrToStdOut})
    registerPid(p.processID())
    var line = ""
    while p.outputStream().readLine(line): discard
    let code = p.waitForExit()
    unregisterPid(p.processID())
    p.close()
    if code == 0 and fileExists(outP):
      return outP
  except OSError:
    discard
  return ""

proc runSampleEstimate*(
  ffmpegPath: string,
  info: VideoInfo,
  settings: EncodeSettings
): tuple[ok: bool, est: SizeEstimate, err: string] {.gcsafe.} =
  let primaryBackend = if settings.encoder.workerBackends.len > 0: settings.encoder.workerBackends[0] else: settings.encoder.backend
  let primaryCaps = if settings.encoder.workerCaps.len > 0: settings.encoder.workerCaps[0] else: settings.encoder.caps

  # Run mpdecimate probe once if needed for either Auto content detection OR VFR dedup size adjustment
  var keptRatio = 1.0
  let needDedupProbe = (settings.enableDedup and settings.ffmpegCaps.hasMpdecimate) or
                       (settings.contentType == ctAuto and settings.ffmpegCaps.hasMpdecimate)
  if needDedupProbe:
    keptRatio = measureDedupKeptRatio(ffmpegPath, info, settings.ffmpegCaps.hasMpdecimate)
  let resolvedContent =
    if settings.contentType != ctAuto: settings.contentType
    elif (1.0 - keptRatio) >= 0.35: ctScreen
    else: ctLiveAction

  let vfrBitrateFactor = if settings.enableDedup and settings.ffmpegCaps.hasMpdecimate and keptRatio < 0.98:
    clamp(pow(keptRatio, 0.55), 0.25, 1.0)
  else: 1.0
  let vfrNote = if settings.enableDedup and settings.ffmpegCaps.hasMpdecimate and keptRatio < 0.98:
    &" | VFR ~{int(round((1.0 - keptRatio) * 100.0))}% dup dropped"
  else: ""

  let videoDur = if info.videoDurationSec > 0.0: info.videoDurationSec else: max(1.0, info.durationSec)
  let audioDur = if info.audioDurationSec > 0.0: info.audioDurationSec else: max(1.0, info.durationSec)
  let origBytes = max(info.fileSizeBytes, 1'i64)

  if settings.mode == cmAutoPerceptual:
    let r = findOptimalCqPerceptual(ffmpegPath, info, settings, primaryBackend, primaryCaps, resolvedContent)
    if not r.ok:
      return (false, SizeEstimate(), "Auto-Pilot sample failed: " & r.errMsg)
    let previewFile = renderPreviewClip(ffmpegPath, info, settings, primaryBackend, primaryCaps, r.optimalCq, resolvedContent)
    let mName = metricShortName(settings.metric)
    let audKbps = effectiveAudioKbps(info, settings.audioMode)
    let adjVidKbps = max(40, int(round(float(r.projectedVideoKbps) * vfrBitrateFactor)))
    let adjTotalBytes = if vfrBitrateFactor < 1.0:
      int64(float(bytesForStreams(adjVidKbps, audKbps, videoDur, audioDur)) * 1.008)
    else:
      r.projectedBytes
    let adjSavings = (1.0 - float(adjTotalBytes) / float(origBytes)) * 100.0
    let prevHint = if previewFile.len > 0: " | Preview ready!" else: ""
    let est = SizeEstimate(
      estimatedBytes: adjTotalBytes,
      minEstimatedBytes: int64(float(adjTotalBytes) * 0.88),
      maxEstimatedBytes: int64(float(adjTotalBytes) * 1.15),
      estimatedVideoKbps: adjVidKbps,
      expectedVideoKbps: adjVidKbps,
      estimatedAudioKbps: audKbps,
      savingsPct: adjSavings,
      capSavingsPct: adjSavings,
      qualityLabel: &"{mName} {r.achievedScore:.1f} @ CQ {r.optimalCq}",
      isExact: false,
      isSampled: true,
      sampledCq: r.optimalCq,
      sampledMetricScore: r.achievedScore,
      sampledContent: resolvedContent,
      previewPath: previewFile,
      note: &"Auto-Pilot found CQ {r.optimalCq} ({mName} {r.achievedScore:.1f}) | ~{adjVidKbps}k + {audKbps}k audio | {$resolvedContent}{vfrNote}{prevHint}"
    )
    return (true, est, "")

  # Non-perceptual fast 3-slice measurement (size + quality score!)
  let tempDir = getTempDir() / &".vidtool_sample_{getCurrentProcessId()}_{int(epochTime() * 1000.0)}"
  createDir(tempDir)
  defer:
    try: removeDir(tempDir)
    except OSError: discard

  let cqUse = if settings.mode == cmQualityCq: settings.qualityValue else: -1
  let d = min(1.5, videoDur * 0.14)
  var starts: seq[float] = @[]
  var durs: seq[float] = @[]
  if videoDur <= 5.0:
    starts = @[0.0]; durs = @[max(0.5, videoDur)]
  else:
    for pct in [0.18, 0.50, 0.80]:
      starts.add(clamp(videoDur * pct, 0.0, max(0.0, videoDur - d)))
      durs.add(d)

  let ext = if isVvcBackend(primaryBackend): "mkv" else: "mp4"
  var sumVidBytes = 0'i64
  var sumDur = 0.0
  var sumScore = 0.0
  var scoreCount = 0

  for i in 0 ..< starts.len:
    let outP = tempDir / &"s_{i}.{ext}"
    let args = buildFfmpegArgs(
      info, settings, primaryBackend, primaryCaps, outP,
      startSec = starts[i], durSec = durs[i], isChunk = true,
      cqOverride = cqUse, resolvedContent = resolvedContent, forSample = true
    )
    let p = startProcess(ffmpegPath, args = args, options = {poStdErrToStdOut})
    registerPid(p.processID())
    var errLines: seq[string] = @[]
    var line = ""
    while p.outputStream().readLine(line):
      if line.strip().len > 0 and line.find('=') < 0: errLines.add(line.strip())
    let code = p.waitForExit()
    unregisterPid(p.processID())
    p.close()
    if code != 0 or not fileExists(outP):
      return (false, SizeEstimate(), "Sample failed: " & errLines.join(" | "))
    sumVidBytes += max(0'i64, getFileSize(outP) - 1600'i64)
    sumDur += durs[i]
    if settings.ffmpegCaps.hasXpsnr:
      let sc = measureSliceQuality(ffmpegPath, info.path, outP, starts[i], durs[i], info, settings.scale, qmXpsnr, settings.ffmpegCaps)
      if sc.ok:
        sumScore += sc.score
        inc scoreCount

  let previewFile = renderPreviewClip(ffmpegPath, info, settings, primaryBackend, primaryCaps, cqUse, resolvedContent)
  let rawVideoKbps = max(40, int((float(sumVidBytes) * 8.0 / max(0.5, sumDur)) / 1000.0))
  let measuredVideoKbps = max(40, int(round(float(rawVideoKbps) * vfrBitrateFactor)))
  let audioKbps = effectiveAudioKbps(info, settings.audioMode)
  let projTotalBytes = int64(float(bytesForStreams(measuredVideoKbps, audioKbps, videoDur, audioDur)) * 1.008)
  let savings = (1.0 - float(projTotalBytes) / float(origBytes)) * 100.0
  let avgScore = if scoreCount > 0: sumScore / float(scoreCount) else: 0.0
  let scoreStr = if scoreCount > 0: &" | Est. XPSNR: {avgScore:.1f}" else: ""
  let prevHint = if previewFile.len > 0: " | Preview ready!" else: ""

  let est = SizeEstimate(
    estimatedBytes: projTotalBytes,
    minEstimatedBytes: int64(float(projTotalBytes) * 0.88),
    maxEstimatedBytes: int64(float(projTotalBytes) * 1.15),
    estimatedVideoKbps: measuredVideoKbps,
    expectedVideoKbps: measuredVideoKbps,
    estimatedAudioKbps: audioKbps,
    savingsPct: savings,
    capSavingsPct: savings,
    qualityLabel: if scoreCount > 0: &"XPSNR {avgScore:.1f}" else: "Sampled",
    isExact: false,
    isSampled: true,
    sampledCq: cqUse,
    sampledMetricScore: avgScore,
    sampledContent: resolvedContent,
    previewPath: previewFile,
    note: &"Sampled {starts.len}x1.5s: ~{measuredVideoKbps}k + {audioKbps}k audio{scoreStr} | {$resolvedContent}{vfrNote}{prevHint}"
  )
  return (true, est, "")

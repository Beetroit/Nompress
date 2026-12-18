when defined(windows):
  import std/[os, strutils, strformat, math, atomics, times]
  import types, ffmpeg_locate, probe, hardware, estimator, encoder, win32_api

  const
    ID_INPUT_EDIT     = 101'u16
    ID_INPUT_BROWSE   = 102'u16
    ID_INFO_LABEL     = 103'u16
    ID_PROFILE_CB     = 104'u16
    ID_ENCODER_CB     = 105'u16
    ID_MODE_CB        = 106'u16
    ID_METRIC_CB      = 107'u16
    ID_SLIDER         = 108'u16
    ID_VALUE_EDIT     = 109'u16
    ID_VALUE_UNIT     = 110'u16
    ID_SCALE_CB       = 111'u16
    ID_PRESET_CB      = 112'u16
    ID_AUDIO_CB       = 113'u16
    ID_FPS_CB         = 114'u16
    ID_CONTENT_CB     = 115'u16
    ID_BITDEPTH_CB    = 116'u16
    ID_CAE_CHK        = 117'u16
    ID_DEDUP_CHK      = 118'u16
    ID_VERIFY_CHK     = 119'u16
    ID_OUTPUT_EDIT    = 120'u16
    ID_OUTPUT_BROWSE  = 121'u16
    ID_OVERWRITE_CHK  = 122'u16
    ID_ESTIMATE_LBL   = 123'u16
    ID_PROGRESS_BAR   = 124'u16
    ID_STATUS_LBL     = 125'u16
    ID_START_BTN      = 126'u16
    ID_SAMPLE_BTN     = 127'u16
    ID_CANCEL_BTN     = 128'u16
    ID_OPEN_DIR_BTN   = 129'u16
    ID_PLAY_BTN       = 130'u16
    ID_RECAL_BTN      = 131'u16

    WM_ENCODE_PROGRESS = WM_APP + 1'u32
    WM_ENCODE_DONE     = WM_APP + 2'u32
    WM_SAMPLE_DONE     = WM_APP + 3'u32

  type
    WorkerPayload = object
      hwnd: HWND
      paths: FfmpegPaths
      info: VideoInfo
      settings: EncodeSettings
      queuePaths: seq[string]

    SamplePayload = object
      hwnd: HWND
      ffmpegPath: string
      info: VideoInfo
      settings: EncodeSettings

    SampleOutcome = object
      ok: bool
      est: SizeEstimate
      err: string

    BatchOutcome = object
      success: bool
      cancelled: bool
      totalFiles: int
      doneFiles: int
      totalInputBytes: int64
      totalOutputBytes: int64
      elapsedSec: float
      avgSpeedX: float
      lastOutputPath: string
      verifiedScore: float
      verifiedMetric: QualityMetric
      chosenCq: int
      detectedContent: ContentType
      caeUsed: bool
      bloatWarning: string
      errorMsg: string

    GuiState = object
      hwnd: HWND
      fontNormal: HFONT
      fontBold: HFONT
      paths: FfmpegPaths
      caps: FfmpegCaps
      encoders: seq[EncoderDevice]
      hasVideo: bool
      videoInfo: VideoInfo
      queuePaths: seq[string]
      lastOutputPath: string
      isEncoding: bool
      isSampling: bool
      syncingValue: bool
      applyingProfile: bool
      hasSampledEst: bool
      sampledEst: SizeEstimate
      previewPath: string

      hInputEdit: HWND
      hInputBrowse: HWND
      hInfoLabel: HWND
      hProfileCb: HWND
      hEncoderCb: HWND
      hModeCb: HWND
      hMetricCb: HWND
      hSlider: HWND
      hValueEdit: HWND
      hValueUnit: HWND
      hScaleCb: HWND
      hPresetCb: HWND
      hAudioCb: HWND
      hFpsCb: HWND
      hContentCb: HWND
      hBitDepthCb: HWND
      hCaeChk: HWND
      hDedupChk: HWND
      hVerifyChk: HWND
      hOutputEdit: HWND
      hOutputBrowse: HWND
      hOverwriteChk: HWND
      hEstimateLbl: HWND
      hProgressBar: HWND
      hStatusLbl: HWND
      hStartBtn: HWND
      hSampleBtn: HWND
      hCancelBtn: HWND
      hOpenDirBtn: HWND
      hPlayBtn: HWND
      hRecalBtn: HWND

  var gState: GuiState
  var gWorkerThread: Thread[WorkerPayload]
  var gSampleThread: Thread[SamplePayload]
  var gCancelFlag: Atomic[bool]
  var gProgressChan: Channel[EncodeProgress]
  var gResultChan: Channel[BatchOutcome]
  var gSampleChan: Channel[SampleOutcome]

  proc addComboItem(cb: HWND, text: string) =
    let w = newWideCString(text)
    discard SendMessageW(cb, CB_ADDSTRING, 0, cast[LPARAM](addr w[0]))

  proc setComboIndex(cb: HWND, idx: int) =
    discard SendMessageW(cb, CB_SETCURSEL, WPARAM(idx), 0)

  proc getComboIndex(cb: HWND): int =
    int(SendMessageW(cb, CB_GETCURSEL, 0, 0))

  proc setCheck(cb: HWND, checked: bool) =
    discard SendMessageW(cb, BM_SETCHECK, WPARAM(if checked: BST_CHECKED else: BST_UNCHECKED), 0)

  proc isChecked(cb: HWND): bool =
    SendMessageW(cb, BM_GETCHECK, 0, 0) == BST_CHECKED

  proc getCurrentMode(): CompressionMode =
    let idx = clamp(getComboIndex(gState.hModeCb), 0, ord(high(CompressionMode)))
    CompressionMode(idx)

  proc getCurrentMetric(): QualityMetric =
    let idx = clamp(getComboIndex(gState.hMetricCb), 0, ord(high(QualityMetric)))
    QualityMetric(idx)

  proc getCurrentSettings(): EncodeSettings =
    let encIdx = clamp(getComboIndex(gState.hEncoderCb), 0, max(0, gState.encoders.len - 1))
    if gState.encoders.len > 0:
      result.encoder = gState.encoders[encIdx]

    let profIdx = clamp(getComboIndex(gState.hProfileCb), 0, ord(high(SmartProfile)))
    result.profile = SmartProfile(profIdx)
    result.inputPath = if gState.queuePaths.len > 0: gState.queuePaths[0] else: getText(gState.hInputEdit).strip()
    result.outputPath = getText(gState.hOutputEdit).strip()
    result.mode = getCurrentMode()
    result.metric = getCurrentMetric()
    result.ffmpegCaps = gState.caps

    let valStr = getText(gState.hValueEdit).strip()
    var numVal = 41.5
    try:
      if valStr.len > 0:
        numVal = parseFloat(valStr)
    except ValueError:
      numVal = 41.5

    result.perceptualTarget = defaultTargetForMetric(result.metric)
    result.reductionPct = 70.0
    result.qualityValue = 26
    result.targetBitrateKbps = 5000
    result.targetSizeMb = 25.0

    case result.mode
    of cmAutoPerceptual:
      let (lo, hi) = metricRange(result.metric)
      result.perceptualTarget = clamp(numVal, lo, hi)
    of cmReductionPct:  result.reductionPct = clamp(numVal, 1.0, 98.0)
    of cmQualityCq:     result.qualityValue = clamp(int(round(numVal)), 10, 58)
    of cmTargetBitrate: result.targetBitrateKbps = clamp(int(round(numVal)), 80, 100_000)
    of cmTargetSizeMb:  result.targetSizeMb = max(1.0, numVal)

    result.scale = ScaleOption(clamp(getComboIndex(gState.hScaleCb), 0, ord(high(ScaleOption))))
    result.preset = SpeedPreset(clamp(getComboIndex(gState.hPresetCb), 0, ord(high(SpeedPreset))))
    result.audioMode = AudioMode(clamp(getComboIndex(gState.hAudioCb), 0, ord(high(AudioMode))))
    result.fpsOption = FpsOption(clamp(getComboIndex(gState.hFpsCb), 0, ord(high(FpsOption))))
    result.contentType = ContentType(clamp(getComboIndex(gState.hContentCb), 0, ord(high(ContentType))))
    result.bitDepth = BitDepthOption(clamp(getComboIndex(gState.hBitDepthCb), 0, ord(high(BitDepthOption))))

    result.enableCae = isChecked(gState.hCaeChk)
    result.enableDedup = isChecked(gState.hDedupChk)
    result.verifyQuality = isChecked(gState.hVerifyChk)
    result.noBloatGuard = true
    result.overwrite = isChecked(gState.hOverwriteChk)

  proc syncOutputExtIfSingle() =
    if gState.hasVideo and gState.queuePaths.len <= 1:
      let s = getCurrentSettings()
      let effB = if s.encoder.workerBackends.len > 0: s.encoder.workerBackends[0] else: s.encoder.backend
      let wantExt = preferredExtFor(effB, s.audioMode)
      let cur = getText(gState.hOutputEdit).strip()
      if cur.len > 0:
        let dot = cur.rfind('.')
        let slash = max(cur.rfind('\\'), cur.rfind('/'))
        if dot > slash:
          let newPath = cur[0 ..< dot] & wantExt
          if newPath != cur:
            setText(gState.hOutputEdit, newPath)

  proc configureSliderForMode(mode: CompressionMode, presetVal = -1.0) =
    gState.syncingValue = true
    defer: gState.syncingValue = false

    let isPerc = (mode == cmAutoPerceptual)
    discard EnableWindow(gState.hMetricCb, WINBOOL(if isPerc and not gState.isEncoding: 1 else: 0))

    case mode
    of cmAutoPerceptual:
      let m = getCurrentMetric()
      let (lo, hi) = metricRange(m)
      let v = if presetVal > 0.0: clamp(presetVal, lo, hi) else: defaultTargetForMetric(m)
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, LPARAM(int(lo * 10.0)))
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, LPARAM(int(hi * 10.0)))
      discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(int(round(v * 10.0))))
      setText(gState.hValueEdit, &"{v:.1f}")
      setText(gState.hValueUnit, metricShortName(m) & " target")
    of cmReductionPct:
      let v = if presetVal > 0.0: clamp(int(round(presetVal)), 5, 98) else: 70
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 5)
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, 98)
      discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(v))
      setText(gState.hValueEdit, $v)
      setText(gState.hValueUnit, "% smaller")
    of cmQualityCq:
      let encIdx = clamp(getComboIndex(gState.hEncoderCb), 0, max(0, gState.encoders.len - 1))
      let effB = if gState.encoders.len > 0:
        (if gState.encoders[encIdx].workerBackends.len > 0: gState.encoders[encIdx].workerBackends[0] else: gState.encoders[encIdx].backend)
      else: ebNvencHevc
      let (cqLo, cqHi, cqDef) = cqRangeForBackend(effB)
      let v = if presetVal > 0.0: clamp(int(round(presetVal)), cqLo, cqHi) else: cqDef
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, LPARAM(cqLo))
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, LPARAM(cqHi))
      discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(v))
      setText(gState.hValueEdit, $v)
      setText(gState.hValueUnit, "CQ (lower=better)")
    of cmTargetBitrate:
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 300)
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, 25000)
      let defKbps = if presetVal > 0.0: int(round(presetVal))
                    elif gState.hasVideo and gState.videoInfo.videoBitrateBps > 0:
                      clamp(int(gState.videoInfo.videoBitrateBps div 1000 div 3), 500, 20000)
                    else: 5000
      discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(defKbps))
      setText(gState.hValueEdit, $defKbps)
      setText(gState.hValueUnit, "kbps video")
    of cmTargetSizeMb:
      let origMb = if gState.hasVideo: max(20, int(gState.videoInfo.fileSizeBytes div (1024 * 1024))) else: 4000
      let defMb = if presetVal > 0.0: presetVal else: max(5.0, float(origMb) * 0.30)
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 2)
      discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, LPARAM(max(100, origMb)))
      discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(int(round(defMb))))
      setText(gState.hValueEdit, &"{defMb:.1f}")
      setText(gState.hValueUnit, "MB target")

  proc updateEstimateBanner() =
    if not gState.hasVideo:
      setText(gState.hEstimateLbl, "Select or drop video file(s) to see current size and estimated output.")
      return
    if gState.encoders.len == 0:
      setText(gState.hEstimateLbl, "No working FFmpeg video encoder detected.")
      return

    let settings = getCurrentSettings()
    let est = if gState.hasSampledEst: gState.sampledEst else: computeSizeEstimate(gState.videoInfo, settings)
    let curStr = formatBytes(gState.videoInfo.fileSizeBytes)

    var headline = ""
    if est.isSampled:
      let estStr = "~" & formatBytes(est.estimatedBytes)
      headline = &"Current: {curStr}  ->  Sampled Output: {estStr} ({est.savingsPct:.1f}% smaller)"
    elif est.minEstimatedBytes > 0 and est.minEstimatedBytes < int64(float(est.maxEstimatedBytes) * 0.85):
      let loStr = formatBytes(est.minEstimatedBytes)
      let hiStr = formatBytes(est.maxEstimatedBytes)
      let loSav = int(round((1.0 - float(est.maxEstimatedBytes) / float(max(1'i64, gState.videoInfo.fileSizeBytes))) * 100.0))
      let hiSav = int(round((1.0 - float(est.minEstimatedBytes) / float(max(1'i64, gState.videoInfo.fileSizeBytes))) * 100.0))
      headline = &"Current: {curStr}  ->  Est. {loStr} - {hiStr} ({loSav}%-{hiSav}% smaller)"
    else:
      let approxPrefix = if est.isExact: "" else: "~"
      let estStr = approxPrefix & formatBytes(est.estimatedBytes)
      headline = &"Current: {curStr}  ->  Estimated Output: {estStr} ({est.savingsPct:.1f}% smaller)"

    if gState.queuePaths.len > 1:
      headline &= &"  [Batch: {gState.queuePaths.len} files]"

    let warn = tradeoffWarnings(settings)
    let noteLine = if warn.len > 0: est.note & "\r\n! " & warn else: est.note
    setText(gState.hEstimateLbl, headline & "\r\n" & noteLine)

  proc updatePostActionButtons() =
    let hasFinal = gState.lastOutputPath.len > 0 and fileExists(gState.lastOutputPath)
    let hasPreview = gState.previewPath.len > 0 and fileExists(gState.previewPath)
    let canOpenFolder = hasFinal or (gState.hasVideo and fileExists(gState.videoInfo.path))
    let canPlay = (hasFinal or hasPreview) and not gState.isEncoding
    setText(gState.hPlayBtn, if hasFinal: "Play Result" else: (if hasPreview: "Play Preview" else: "Play Result"))
    discard EnableWindow(gState.hOpenDirBtn, WINBOOL(if canOpenFolder and not gState.isEncoding: 1 else: 0))
    discard EnableWindow(gState.hPlayBtn, WINBOOL(if canPlay: 1 else: 0))

  proc invalidateSampleEstimate() =
    if gState.hasSampledEst:
      gState.hasSampledEst = false
    gState.previewPath = ""
    updateEstimateBanner()
    updatePostActionButtons()

  proc applyProfileToGui(prof: SmartProfile) =
    if prof == profCustom:
      return
    gState.applyingProfile = true
    defer: gState.applyingProfile = false

    var s = getCurrentSettings()
    applySmartProfile(prof, gState.encoders, s)

    let eIdx = findEncoderByBackend(gState.encoders, s.encoder.backend)
    setComboIndex(gState.hEncoderCb, eIdx)
    setComboIndex(gState.hModeCb, ord(s.mode))
    setComboIndex(gState.hMetricCb, ord(s.metric))
    setComboIndex(gState.hPresetCb, ord(s.preset))
    setComboIndex(gState.hContentCb, ord(s.contentType))
    setComboIndex(gState.hBitDepthCb, ord(s.bitDepth))
    setComboIndex(gState.hAudioCb, ord(s.audioMode))
    setCheck(gState.hCaeChk, s.enableCae)
    setCheck(gState.hDedupChk, s.enableDedup)
    setCheck(gState.hVerifyChk, s.verifyQuality)

    let pVal = case s.mode
      of cmAutoPerceptual: s.perceptualTarget
      of cmReductionPct: s.reductionPct
      of cmTargetSizeMb: s.targetSizeMb
      of cmQualityCq: float(s.qualityValue)
      of cmTargetBitrate: float(s.targetBitrateKbps)
    configureSliderForMode(s.mode, pVal)
    syncOutputExtIfSingle()
    invalidateSampleEstimate()

  proc markCustomProfileIfManual() =
    if not gState.applyingProfile:
      setComboIndex(gState.hProfileCb, ord(profCustom))

  proc refreshOutputControlsForQueue() =
    let isBatch = gState.queuePaths.len > 1
    if not gState.isEncoding:
      discard EnableWindow(gState.hOutputEdit, WINBOOL(if isBatch: 0 else: 1))
      discard EnableWindow(gState.hOutputBrowse, WINBOOL(if isBatch: 0 else: 1))

  proc loadVideoPaths(paths: seq[string]) =
    var valid: seq[string] = @[]
    for p in paths:
      let trimmed = p.strip()
      if trimmed.len > 0 and fileExists(trimmed):
        valid.add(trimmed)
    if valid.len == 0:
      return

    gState.queuePaths = valid
    gState.hasSampledEst = false
    gState.lastOutputPath = ""

    let firstPath = valid[0]
    if valid.len == 1:
      setText(gState.hInputEdit, firstPath)
    else:
      var totalSz = 0'i64
      for p in valid:
        try: totalSz += getFileSize(p)
        except OSError: discard
      setText(gState.hInputEdit, &"[Batch: {valid.len} files | {formatBytes(totalSz)} total]  {firstPath}")

    setText(gState.hStatusLbl, "Probing video metadata...")

    let res = probeVideo(gState.paths.ffprobe, firstPath)
    if not res.ok:
      gState.hasVideo = false
      setText(gState.hInfoLabel, "Error: " & res.err)
      setText(gState.hStatusLbl, "Failed to read video.")
      invalidateSampleEstimate()
      updatePostActionButtons()
      return

    gState.hasVideo = true
    gState.videoInfo = res.info
    let v = res.info
    let audioDesc = if v.hasAudio: &"{v.audioCodec} ({formatBitrate(v.audioBitrateBps)})" else: "none"
    let hdrTag = if v.isHdr: " HDR" else: ""
    let batchPrefix = if valid.len > 1: &"[File 1 of {valid.len}]  " else: ""
    setText(
      gState.hInfoLabel,
      &"{batchPrefix}Size: {formatBytes(v.fileSizeBytes)}  |  {formatDuration(v.durationSec)}  |  {v.width}x{v.height} @ {v.fps:.1f}fps ({v.bitDepth}-bit{hdrTag})\r\n" &
      &"Video: {v.videoCodec} ({formatBitrate(v.videoBitrateBps)})  |  Audio: {audioDesc}"
    )
    if valid.len == 1:
      let s = getCurrentSettings()
      let effB = if s.encoder.workerBackends.len > 0: s.encoder.workerBackends[0] else: s.encoder.backend
      let ext = preferredExtFor(effB, s.audioMode)
      setText(gState.hOutputEdit, defaultOutputPath(firstPath, "_compressed", ext))
    else:
      setText(gState.hOutputEdit, "<Each file saved as *_compressed.(mp4|mkv) in source folder>")
    refreshOutputControlsForQueue()
    updateEstimateBanner()
    updatePostActionButtons()
    setText(gState.hStatusLbl, "Ready.")

  proc parseMultiFileBuffer(buf: WideCString, maxChars: int): seq[string] =
    var parts: seq[string] = @[]
    var startIdx = 0
    var i = 0
    while i < maxChars:
      if cast[uint16](buf[i]) == 0'u16:
        if i == startIdx:
          break
        parts.add($cast[WideCString](addr buf[startIdx]))
        startIdx = i + 1
      inc i
    if parts.len == 0: return @[]
    elif parts.len == 1: return @[parts[0]]
    else:
      let dir = parts[0]
      for k in 1 ..< parts.len:
        result.add(dir / parts[k])

  proc openVideoDialog*(hwnd: HWND): seq[string] =
    const MaxBuf = 8192
    var fileBuf = newWideCString("", MaxBuf)
    var ofn: OPENFILENAMEW
    ofn.lStructSize = DWORD(sizeof(OPENFILENAMEW))
    ofn.hwndOwner = hwnd
    ofn.lpstrFilter = newWideCString("Video Files\0*.mp4;*.mkv;*.mov;*.avi;*.webm;*.ts;*.m4v\0All Files\0*.*\0\0")
    ofn.lpstrFile = fileBuf
    ofn.nMaxFile = MaxBuf
    ofn.lpstrTitle = newWideCString("Select Input Video(s)")
    ofn.Flags = OFN_FILEMUSTEXIST or OFN_PATHMUSTEXIST or OFN_NOCHANGEDIR or OFN_ALLOWMULTISELECT or OFN_EXPLORER
    if GetOpenFileNameW(addr ofn) != 0:
      return parseMultiFileBuffer(fileBuf, MaxBuf)
    return @[]

  proc saveVideoDialog(hwnd: HWND, currentPath: string): string =
    var fileBuf = newWideCString(currentPath, 1024)
    var ofn: OPENFILENAMEW
    ofn.lStructSize = DWORD(sizeof(OPENFILENAMEW))
    ofn.hwndOwner = hwnd
    ofn.lpstrFilter = newWideCString("MP4 Video (*.mp4)\0*.mp4\0MKV Video (*.mkv)\0*.mkv\0All Files\0*.*\0\0")
    ofn.lpstrFile = fileBuf
    ofn.nMaxFile = 1024
    ofn.lpstrDefExt = newWideCString("mp4")
    ofn.lpstrTitle = newWideCString("Save Compressed Video As")
    ofn.Flags = OFN_PATHMUSTEXIST or OFN_OVERWRITEPROMPT or OFN_NOCHANGEDIR
    if GetSaveFileNameW(addr ofn) != 0:
      return $fileBuf
    return ""

  proc sampleWorker(payload: SamplePayload) {.thread.} =
    let (ok, est, err) = runSampleEstimate(payload.ffmpegPath, payload.info, payload.settings)
    gSampleChan.send(SampleOutcome(ok: ok, est: est, err: err))
    discard PostMessageW(payload.hwnd, WM_SAMPLE_DONE, 0, 0)

  proc encodeWorker(payload: WorkerPayload) {.thread.} =
    let t0 = epochTime()
    let paths = if payload.queuePaths.len > 0: payload.queuePaths else: @[payload.settings.inputPath]
    let total = paths.len
    var totalIn = 0'i64
    var totalOut = 0'i64
    var sumSpeed = 0.0
    var doneCount = 0
    var lastOut = ""
    var lastRes: EncodeResult

    for idx, inPath in paths:
      if gCancelFlag.load():
        gResultChan.send(BatchOutcome(
          success: false, cancelled: true, totalFiles: total, doneFiles: doneCount,
          totalInputBytes: totalIn, totalOutputBytes: totalOut, elapsedSec: epochTime() - t0,
          lastOutputPath: lastOut, errorMsg: "Cancelled by user."
        ))
        discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)
        return

      var fileInfo = payload.info
      if idx > 0 or not sameFilePath(inPath, payload.info.path):
        let pr = probeVideo(payload.paths.ffprobe, inPath)
        if not pr.ok:
          gResultChan.send(BatchOutcome(
            success: false, cancelled: false, totalFiles: total, doneFiles: doneCount,
            totalInputBytes: totalIn, totalOutputBytes: totalOut, elapsedSec: epochTime() - t0,
            lastOutputPath: lastOut, errorMsg: &"Failed probing '{extractFilename(inPath)}': {pr.err}"
          ))
          discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)
          return
        fileInfo = pr.info

      var fileSettings = payload.settings
      fileSettings.inputPath = inPath
      let effB = if fileSettings.encoder.workerBackends.len > 0: fileSettings.encoder.workerBackends[0] else: fileSettings.encoder.backend
      let ext = preferredExtFor(effB, fileSettings.audioMode)
      fileSettings.outputPath = if total > 1: defaultOutputPath(inPath, "_compressed", ext) else: payload.settings.outputPath

      let res = runEncode(
        payload.paths.ffmpeg, fileInfo, fileSettings, addr gCancelFlag,
        proc(p: EncodeProgress) =
          var mp = p
          if total > 1:
            let batchPrefix = &"[{idx + 1}/{total}] "
            mp.statusDetail = if mp.statusDetail.len > 0: batchPrefix & mp.statusDetail else: batchPrefix & extractFilename(inPath)
            let basePct = float(idx) * (100.0 / float(total))
            mp.pct = clamp(basePct + mp.pct / float(total), 0.0, 100.0)
          gProgressChan.send(mp)
          discard PostMessageW(payload.hwnd, WM_ENCODE_PROGRESS, 0, 0),
        ffprobePath = payload.paths.ffprobe
      )

      if res.cancelled:
        gResultChan.send(BatchOutcome(
          success: false, cancelled: true, totalFiles: total, doneFiles: doneCount,
          totalInputBytes: totalIn, totalOutputBytes: totalOut, elapsedSec: epochTime() - t0,
          lastOutputPath: lastOut, errorMsg: "Cancelled by user."
        ))
        discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)
        return

      if not res.success:
        gResultChan.send(BatchOutcome(
          success: false, cancelled: false, totalFiles: total, doneFiles: doneCount,
          totalInputBytes: totalIn, totalOutputBytes: totalOut, elapsedSec: epochTime() - t0,
          lastOutputPath: lastOut, errorMsg: (if total > 1: &"[{extractFilename(inPath)}] " else: "") & res.errorMsg
        ))
        discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)
        return

      inc doneCount
      totalIn += fileInfo.fileSizeBytes
      totalOut += res.outputSizeBytes
      sumSpeed += res.avgSpeedX
      lastOut = res.outputPath
      lastRes = res

    gResultChan.send(BatchOutcome(
      success: true, cancelled: false, totalFiles: total, doneFiles: doneCount,
      totalInputBytes: totalIn, totalOutputBytes: totalOut, elapsedSec: epochTime() - t0,
      avgSpeedX: if doneCount > 0: sumSpeed / float(doneCount) else: 0.0,
      lastOutputPath: lastOut,
      verifiedScore: lastRes.verifiedScore,
      verifiedMetric: lastRes.verifiedMetric,
      chosenCq: lastRes.chosenCq,
      detectedContent: lastRes.detectedContent,
      caeUsed: lastRes.caeUsed,
      bloatWarning: lastRes.bloatWarning,
      errorMsg: ""
    ))
    discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)

  proc setUiBusyState(busy: bool, allowCancel = true) =
    let en = WINBOOL(if busy: 0 else: 1)
    discard EnableWindow(gState.hInputEdit, WINBOOL(if busy or gState.queuePaths.len > 1: 0 else: 1))
    discard EnableWindow(gState.hInputBrowse, en)
    discard EnableWindow(gState.hProfileCb, en)
    discard EnableWindow(gState.hEncoderCb, en)
    discard EnableWindow(gState.hModeCb, en)
    discard EnableWindow(gState.hMetricCb, WINBOOL(if not busy and getCurrentMode() == cmAutoPerceptual: 1 else: 0))
    discard EnableWindow(gState.hSlider, en)
    discard EnableWindow(gState.hValueEdit, en)
    discard EnableWindow(gState.hScaleCb, en)
    discard EnableWindow(gState.hPresetCb, en)
    discard EnableWindow(gState.hAudioCb, en)
    discard EnableWindow(gState.hFpsCb, en)
    discard EnableWindow(gState.hContentCb, en)
    discard EnableWindow(gState.hBitDepthCb, en)
    discard EnableWindow(gState.hCaeChk, en)
    discard EnableWindow(gState.hDedupChk, en)
    discard EnableWindow(gState.hVerifyChk, en)
    discard EnableWindow(gState.hOutputEdit, WINBOOL(if busy or gState.queuePaths.len > 1: 0 else: 1))
    discard EnableWindow(gState.hOutputBrowse, WINBOOL(if busy or gState.queuePaths.len > 1: 0 else: 1))
    discard EnableWindow(gState.hOverwriteChk, en)
    discard EnableWindow(gState.hStartBtn, en)
    discard EnableWindow(gState.hSampleBtn, en)
    discard EnableWindow(gState.hRecalBtn, en)
    discard EnableWindow(gState.hCancelBtn, WINBOOL(if busy and allowCancel: 1 else: 0))
    updatePostActionButtons()

  proc createCtrl(
    hwndParent: HWND, className: string, text: string,
    style: DWORD, x, y, w, h: int32, id: uint16, exStyle: DWORD = 0'u32,
    font: HFONT = nil
  ): HWND =
    result = CreateWindowExW(
      exStyle, newWideCString(className), newWideCString(text),
      WS_CHILD or WS_VISIBLE or style, x, y, w, h,
      hwndParent, cast[HMENU](uint(id)), GetModuleHandleW(nil), nil
    )
    let f = if font != nil: font else: gState.fontNormal
    if f != nil:
      discard SendMessageW(result, WM_SETFONT, cast[WPARAM](f), 1)

  proc buildControls(hwnd: HWND) =
    gState.fontNormal = CreateFontW(-15, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, newWideCString("Segoe UI"))
    gState.fontBold   = CreateFontW(-15, 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, newWideCString("Segoe UI"))

    let pad = 16'i32
    let winW = 740'i32
    var y = 12'i32

    # Input row
    discard createCtrl(hwnd, "STATIC", "Input Video(s) (or drag && drop 1 or more files):", 0, pad, y, 380, 20, 0)
    y += 21
    gState.hInputEdit = createCtrl(hwnd, "EDIT", "", ES_AUTOHSCROLL or WS_TABSTOP, pad, y, winW - 110, 26, ID_INPUT_EDIT, WS_EX_CLIENTEDGE)
    gState.hInputBrowse = createCtrl(hwnd, "BUTTON", "Browse...", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 102, y - 1, 102, 28, ID_INPUT_BROWSE)
    y += 33

    # Video Info
    gState.hInfoLabel = createCtrl(hwnd, "STATIC", "No video loaded.", 0, pad, y, winW, 38, ID_INFO_LABEL)
    y += 42

    # Smart Profile
    discard createCtrl(hwnd, "STATIC", "Smart Profile:", 0, pad, y + 3, 130, 20, 0, 0, gState.fontBold)
    gState.hProfileCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, winW - 135, 220, ID_PROFILE_CB)
    for p in SmartProfile: addComboItem(gState.hProfileCb, $p)
    setComboIndex(gState.hProfileCb, 0)
    y += 33

    # Encoder / Hardware
    discard createCtrl(hwnd, "STATIC", "Hardware / Codec:", 0, pad, y + 3, 130, 20, 0)
    gState.hEncoderCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, winW - 245, 280, ID_ENCODER_CB)
    for enc in gState.encoders:
      addComboItem(gState.hEncoderCb, &"{enc.displayName}  [{enc.deviceLabel}]")
    if gState.encoders.len > 0:
      setComboIndex(gState.hEncoderCb, 0)
    gState.hRecalBtn = createCtrl(hwnd, "BUTTON", "Recalibrate", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 102, y - 1, 102, 26, ID_RECAL_BTN)
    y += 33

    # Mode + Quality Metric
    discard createCtrl(hwnd, "STATIC", "Compression Mode:", 0, pad, y + 3, 130, 20, 0)
    gState.hModeCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, 250, 180, ID_MODE_CB)
    for m in CompressionMode: addComboItem(gState.hModeCb, $m)
    setComboIndex(gState.hModeCb, 0)

    discard createCtrl(hwnd, "STATIC", "Metric:", 0, pad + 398, y + 3, 55, 20, 0)
    gState.hMetricCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 455, y, winW - 455, 160, ID_METRIC_CB)
    for qm in QualityMetric: addComboItem(gState.hMetricCb, $qm)
    setComboIndex(gState.hMetricCb, 0)
    y += 33

    # Slider + Numeric Edit
    discard createCtrl(hwnd, "STATIC", "Target Value:", 0, pad, y + 4, 130, 20, 0)
    gState.hSlider = createCtrl(hwnd, "msctls_trackbar32", "", TBS_HORZ or TBS_AUTOTICKS or WS_TABSTOP, pad + 130, y, 330, 30, ID_SLIDER)
    gState.hValueEdit = createCtrl(hwnd, "EDIT", "41.5", ES_AUTOHSCROLL or WS_TABSTOP, pad + 468, y + 2, 76, 25, ID_VALUE_EDIT, WS_EX_CLIENTEDGE)
    gState.hValueUnit = createCtrl(hwnd, "STATIC", "XPSNR target", 0, pad + 552, y + 5, 180, 20, ID_VALUE_UNIT)
    y += 35

    # Scale & Speed Preset
    discard createCtrl(hwnd, "STATIC", "Resolution Scale:", 0, pad, y + 3, 130, 20, 0)
    gState.hScaleCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, 205, 160, ID_SCALE_CB)
    for s in ScaleOption: addComboItem(gState.hScaleCb, $s)
    setComboIndex(gState.hScaleCb, 0)

    discard createCtrl(hwnd, "STATIC", "Preset:", 0, pad + 360, y + 3, 90, 20, 0)
    gState.hPresetCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 455, y, winW - 455, 180, ID_PRESET_CB)
    for p in SpeedPreset: addComboItem(gState.hPresetCb, $p)
    setComboIndex(gState.hPresetCb, ord(spQuality))
    y += 33

    # Audio & Frame Rate
    discard createCtrl(hwnd, "STATIC", "Audio:", 0, pad, y + 3, 130, 20, 0)
    gState.hAudioCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, 205, 180, ID_AUDIO_CB)
    for a in AudioMode: addComboItem(gState.hAudioCb, $a)
    setComboIndex(gState.hAudioCb, 0)

    discard createCtrl(hwnd, "STATIC", "Frame Rate:", 0, pad + 360, y + 3, 90, 20, 0)
    gState.hFpsCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 455, y, winW - 455, 160, ID_FPS_CB)
    for f in FpsOption: addComboItem(gState.hFpsCb, $f)
    setComboIndex(gState.hFpsCb, 0)
    y += 33

    # Content Type & Bit Depth
    discard createCtrl(hwnd, "STATIC", "Content Type:", 0, pad, y + 3, 130, 20, 0)
    gState.hContentCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 135, y, 205, 160, ID_CONTENT_CB)
    for c in ContentType: addComboItem(gState.hContentCb, $c)
    setComboIndex(gState.hContentCb, 0)

    discard createCtrl(hwnd, "STATIC", "Bit Depth:", 0, pad + 360, y + 3, 90, 20, 0)
    gState.hBitDepthCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 455, y, winW - 455, 160, ID_BITDEPTH_CB)
    for b in BitDepthOption: addComboItem(gState.hBitDepthCb, $b)
    setComboIndex(gState.hBitDepthCb, 0)
    y += 32

    # Pro Compression Checkboxes
    gState.hCaeChk = createCtrl(hwnd, "BUTTON", "Per-Scene Adaptive CAE (Av1an-style)", BS_AUTOCHECKBOX or WS_TABSTOP, pad, y, 260, 22, ID_CAE_CHK)
    gState.hDedupChk = createCtrl(hwnd, "BUTTON", "VFR Screen Dedup (mpdecimate)", BS_AUTOCHECKBOX or WS_TABSTOP, pad + 268, y, 230, 22, ID_DEDUP_CHK)
    gState.hVerifyChk = createCtrl(hwnd, "BUTTON", "Verify Quality Scorecard (~1s)", BS_AUTOCHECKBOX or WS_TABSTOP, pad + 505, y, 235, 22, ID_VERIFY_CHK)
    y += 28

    # Output path
    discard createCtrl(hwnd, "STATIC", "Output File:", 0, pad, y, 100, 20, 0)
    y += 20
    gState.hOutputEdit = createCtrl(hwnd, "EDIT", "", ES_AUTOHSCROLL or WS_TABSTOP, pad, y, winW - 110, 26, ID_OUTPUT_EDIT, WS_EX_CLIENTEDGE)
    gState.hOutputBrowse = createCtrl(hwnd, "BUTTON", "Save As...", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 102, y - 1, 102, 28, ID_OUTPUT_BROWSE)
    y += 30
    gState.hOverwriteChk = createCtrl(hwnd, "BUTTON", "Overwrite existing output file if it exists", BS_AUTOCHECKBOX or WS_TABSTOP, pad, y, 310, 22, ID_OVERWRITE_CHK)
    setCheck(gState.hOverwriteChk, true)
    y += 28

    # Estimate Banner
    gState.hEstimateLbl = createCtrl(hwnd, "STATIC", "Select or drop video file(s) to see current size and estimated output.", 0, pad, y, winW, 62, ID_ESTIMATE_LBL, 0, gState.fontBold)
    y += 66

    # Progress Bar + Status
    gState.hProgressBar = createCtrl(hwnd, "msctls_progress32", "", PBS_SMOOTH, pad, y, winW, 22, ID_PROGRESS_BAR)
    discard SendMessageW(gState.hProgressBar, PBM_SETRANGE32, 0, 1000)
    y += 26
    gState.hStatusLbl = createCtrl(hwnd, "STATIC", "Ready.", 0, pad, y, winW, 22, ID_STATUS_LBL)
    y += 28

    # Action Buttons
    gState.hStartBtn   = createCtrl(hwnd, "BUTTON", "Start Optimize", BS_DEFPUSHBUTTON or WS_TABSTOP, pad, y, 146, 34, ID_START_BTN, 0, gState.fontBold)
    gState.hSampleBtn  = createCtrl(hwnd, "BUTTON", "Sample / Probe", BS_PUSHBUTTON or WS_TABSTOP, pad + 156, y, 122, 34, ID_SAMPLE_BTN)
    gState.hCancelBtn  = createCtrl(hwnd, "BUTTON", "Cancel", BS_PUSHBUTTON or WS_TABSTOP, pad + 288, y, 82, 34, ID_CANCEL_BTN)
    gState.hOpenDirBtn = createCtrl(hwnd, "BUTTON", "Open Folder", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 210, y, 106, 34, ID_OPEN_DIR_BTN)
    gState.hPlayBtn    = createCtrl(hwnd, "BUTTON", "Play Result", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 96, y, 96, 34, ID_PLAY_BTN)
    discard EnableWindow(gState.hCancelBtn, 0)
    discard EnableWindow(gState.hOpenDirBtn, 0)
    discard EnableWindow(gState.hPlayBtn, 0)

    applyProfileToGui(profAutoOptimal)

  proc wndProc(hwnd: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall.} =
    case msg
    of WM_CREATE:
      gState.hwnd = hwnd
      DragAcceptFiles(hwnd, 1)
      buildControls(hwnd)
      return 0

    of WM_DROPFILES:
      if not gState.isEncoding and not gState.isSampling:
        let hDrop = cast[HDROP](wParam)
        let count = int(DragQueryFileW(hDrop, 0xFFFFFFFF'u32, nil, 0))
        var dropped: seq[string] = @[]
        var buf = newWideCString("", 1024)
        for i in 0 ..< count:
          if DragQueryFileW(hDrop, UINT(i), buf, 1024) > 0:
            dropped.add($buf)
        DragFinish(hDrop)
        if dropped.len > 0:
          loadVideoPaths(dropped)
      return 0

    of WM_HSCROLL:
      if cast[HWND](lParam) == gState.hSlider and not gState.syncingValue:
        let pos = SendMessageW(gState.hSlider, TBM_GETPOS, 0, 0)
        gState.syncingValue = true
        if getCurrentMode() == cmAutoPerceptual:
          setText(gState.hValueEdit, &"{float(pos) / 10.0:.1f}")
        else:
          setText(gState.hValueEdit, $pos)
        gState.syncingValue = false
        markCustomProfileIfManual()
        invalidateSampleEstimate()
      return 0

    of WM_COMMAND:
      let id = loword(wParam)
      let code = hiword(wParam)

      if id == ID_INPUT_BROWSE and code == BN_CLICKED:
        let chosen = openVideoDialog(hwnd)
        if chosen.len > 0:
          loadVideoPaths(chosen)

      elif id == ID_INPUT_EDIT and code == EN_KILLFOCUS and gState.queuePaths.len <= 1:
        let typed = getText(gState.hInputEdit).strip(chars = {'"', '\'', ' '})
        if typed.len > 0 and fileExists(typed) and not sameFilePath(typed, gState.videoInfo.path):
          loadVideoPaths(@[typed])

      elif id == ID_OUTPUT_BROWSE and code == BN_CLICKED:
        let chosen = saveVideoDialog(hwnd, getText(gState.hOutputEdit))
        if chosen.len > 0:
          setText(gState.hOutputEdit, chosen)

      elif id == ID_PROFILE_CB and code == CBN_SELCHANGE:
        let idx = clamp(getComboIndex(gState.hProfileCb), 0, ord(high(SmartProfile)))
        applyProfileToGui(SmartProfile(idx))

      elif id == ID_MODE_CB and code == CBN_SELCHANGE:
        markCustomProfileIfManual()
        configureSliderForMode(getCurrentMode())
        invalidateSampleEstimate()

      elif id == ID_METRIC_CB and code == CBN_SELCHANGE:
        markCustomProfileIfManual()
        configureSliderForMode(cmAutoPerceptual)
        invalidateSampleEstimate()

      elif (id == ID_ENCODER_CB or id == ID_AUDIO_CB) and code == CBN_SELCHANGE:
        markCustomProfileIfManual()
        syncOutputExtIfSingle()
        invalidateSampleEstimate()

      elif (id == ID_SCALE_CB or id == ID_PRESET_CB or id == ID_FPS_CB or id == ID_CONTENT_CB or id == ID_BITDEPTH_CB) and code == CBN_SELCHANGE:
        markCustomProfileIfManual()
        invalidateSampleEstimate()

      elif (id == ID_CAE_CHK or id == ID_DEDUP_CHK or id == ID_VERIFY_CHK) and code == BN_CLICKED:
        markCustomProfileIfManual()
        invalidateSampleEstimate()

      elif id == ID_VALUE_EDIT and code == EN_CHANGE and not gState.syncingValue:
        let s = getText(gState.hValueEdit).strip()
        try:
          if s.len > 0:
            let fv = parseFloat(s)
            gState.syncingValue = true
            if getCurrentMode() == cmAutoPerceptual:
              discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(int(round(fv * 10.0))))
            else:
              discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, LPARAM(int(round(fv))))
            gState.syncingValue = false
        except ValueError:
          discard
        markCustomProfileIfManual()
        invalidateSampleEstimate()

      elif id == ID_SAMPLE_BTN and code == BN_CLICKED:
        if not gState.hasVideo:
          discard MessageBoxW(hwnd, newWideCString("Please select a valid video file first."), newWideCString("VidTool"), MB_OK or MB_ICONINFORMATION)
          return 0
        if gState.isEncoding or gState.isSampling:
          return 0
        gState.isSampling = true
        setUiBusyState(true, allowCancel = false)
        setText(gState.hStatusLbl, "Probing perceptual optimal CQ & projected size (~2-5s)...")
        let sp = SamplePayload(
          hwnd: hwnd, ffmpegPath: gState.paths.ffmpeg,
          info: gState.videoInfo, settings: getCurrentSettings()
        )
        createThread(gSampleThread, sampleWorker, sp)

      elif id == ID_START_BTN and code == BN_CLICKED:
        if not gState.hasVideo:
          discard MessageBoxW(hwnd, newWideCString("Please select a valid video file first."), newWideCString("VidTool"), MB_OK or MB_ICONINFORMATION)
          return 0
        if gState.encoders.len == 0:
          discard MessageBoxW(hwnd, newWideCString("No working FFmpeg encoder found."), newWideCString("VidTool"), MB_OK or MB_ICONERROR)
          return 0
        var settings = getCurrentSettings()
        if gState.hasSampledEst and gState.queuePaths.len <= 1:
          if gState.sampledEst.sampledCq > 0:
            settings.sampledCqOverride = gState.sampledEst.sampledCq
          if gState.sampledEst.sampledContent != ctAuto:
            settings.sampledContent = gState.sampledEst.sampledContent
        if gState.queuePaths.len <= 1:
          if settings.outputPath.len == 0:
            discard MessageBoxW(hwnd, newWideCString("Please specify an output file path."), newWideCString("VidTool"), MB_OK or MB_ICONINFORMATION)
            return 0
          if sameFilePath(settings.inputPath, settings.outputPath):
            discard MessageBoxW(hwnd, newWideCString("Input and output paths cannot be the same file."), newWideCString("VidTool"), MB_OK or MB_ICONERROR)
            return 0

        gCancelFlag.store(false)
        gState.isEncoding = true
        setUiBusyState(true, allowCancel = true)
        discard SendMessageW(gState.hProgressBar, PBM_SETPOS, 0, 0)
        setText(gState.hStatusLbl, "Starting optimization...")

        let payload = WorkerPayload(
          hwnd: hwnd, paths: gState.paths, info: gState.videoInfo,
          settings: settings, queuePaths: gState.queuePaths
        )
        createThread(gWorkerThread, encodeWorker, payload)

      elif id == ID_CANCEL_BTN and code == BN_CLICKED:
        gCancelFlag.store(true)
        killActiveEncodeProcess()
        setText(gState.hStatusLbl, "Cancelling...")
        discard EnableWindow(gState.hCancelBtn, 0)

      elif id == ID_OPEN_DIR_BTN and code == BN_CLICKED:
        let target = if gState.lastOutputPath.len > 0 and fileExists(gState.lastOutputPath):
          gState.lastOutputPath
        elif gState.hasVideo and fileExists(gState.videoInfo.path):
          gState.videoInfo.path
        else: ""
        if target.len > 0:
          discard ShellExecuteW(hwnd, newWideCString("open"), newWideCString("explorer.exe"),
                                newWideCString("/select,\"" & target & "\""), nil, SW_SHOW)

      elif id == ID_PLAY_BTN and code == BN_CLICKED:
        let target = if gState.lastOutputPath.len > 0 and fileExists(gState.lastOutputPath):
          gState.lastOutputPath
        elif gState.previewPath.len > 0 and fileExists(gState.previewPath):
          gState.previewPath
        else: ""
        if target.len > 0:
          discard ShellExecuteW(hwnd, newWideCString("open"), newWideCString(target), nil, nil, SW_SHOW)

      elif id == ID_RECAL_BTN and code == BN_CLICKED:
        if not gState.isEncoding and not gState.isSampling:
          setText(gState.hStatusLbl, "Probing GPU/CPU features & calibrating (~3s)...")
          discard UpdateWindow(hwnd)
          let fresh = detectEncoders(gState.paths, forceRecalibrate = true)
          if fresh.len > 0:
            gState.encoders = fresh
            discard SendMessageW(gState.hEncoderCb, CB_RESETCONTENT, 0, 0)
            for enc in gState.encoders:
              addComboItem(gState.hEncoderCb, &"{enc.displayName}  [{enc.deviceLabel}]")
            setComboIndex(gState.hEncoderCb, 0)
            invalidateSampleEstimate()
            setText(gState.hStatusLbl, "Hardware capability & speed calibration complete.")
          else:
            setText(gState.hStatusLbl, "Recalibration found no encoders.")
      return 0

    of WM_SAMPLE_DONE:
      joinThread(gSampleThread)
      gState.isSampling = false
      setUiBusyState(false)
      let (ok, item) = gSampleChan.tryRecv()
      if ok and item.ok:
        gState.sampledEst = item.est
        gState.hasSampledEst = true
        gState.previewPath = item.est.previewPath
        updateEstimateBanner()
        updatePostActionButtons()
        if gState.previewPath.len > 0 and fileExists(gState.previewPath):
          setText(gState.hStatusLbl, "Sample complete — click 'Play Preview' to inspect quality before encoding!")
        else:
          setText(gState.hStatusLbl, "Perceptual probe / sample complete.")
      elif ok:
        setText(gState.hStatusLbl, "Sample failed: " & item.err)
      else:
        setText(gState.hStatusLbl, "Ready.")
      return 0

    of WM_ENCODE_PROGRESS:
      var p: EncodeProgress
      var got = false
      while true:
        let (ok, item) = gProgressChan.tryRecv()
        if not ok: break
        p = item; got = true
      if got:
        let barPos = clamp(int(p.pct * 10.0), 0, 1000)
        discard SendMessageW(gState.hProgressBar, PBM_SETPOS, WPARAM(barPos), 0)
        let fpsInt = int(round(p.fps))
        let detailSuffix = if p.statusDetail.len > 0: "  |  " & p.statusDetail else: ""
        setText(
          gState.hStatusLbl,
          &"{p.pct:.1f}%  |  {fpsInt} fps  |  {p.speedX:.2f}x  |  ETA {formatDuration(p.etaSec)}  |  {formatBytes(p.currentSizeBytes)}{detailSuffix}"
        )
      return 0

    of WM_ENCODE_DONE:
      joinThread(gWorkerThread)
      gState.isEncoding = false
      let (ok, r) = gResultChan.tryRecv()
      if ok and r.lastOutputPath.len > 0:
        gState.lastOutputPath = r.lastOutputPath
      setUiBusyState(false)
      if not ok: return 0

      if r.cancelled:
        setText(gState.hStatusLbl, "Cancelled.")
      elif r.success:
        discard SendMessageW(gState.hProgressBar, PBM_SETPOS, 1000, 0)
        let ratio = if r.totalInputBytes > 0:
          (1.0 - float(r.totalOutputBytes) / float(r.totalInputBytes)) * 100.0
        else: 0.0
        let prefix = if r.totalFiles > 1: &"Batch ({r.doneFiles}/{r.totalFiles}) done" else: "Done"
        let scorePart = if r.verifiedScore > 0.0: &"  |  {metricShortName(r.verifiedMetric)}: {r.verifiedScore:.1f}" else: ""
        let msg = &"{prefix} in {r.elapsedSec:.1f}s ({r.avgSpeedX:.2f}x)  |  {formatBytes(r.totalOutputBytes)} ({ratio:.1f}% smaller){scorePart}"
        setText(gState.hStatusLbl, msg)

        var body = msg & "\n"
        var meta: seq[string] = @[]
        if r.chosenCq > 0: meta.add("CQ " & $r.chosenCq)
        if r.caeUsed: meta.add("Per-Scene CAE")
        meta.add("Content: " & $r.detectedContent)
        if meta.len > 0: body &= "\nDetails: " & meta.join(" | ")
        if r.bloatWarning.len > 0: body &= "\n\n" & r.bloatWarning
        body &= "\n\nSaved to:\n" & r.lastOutputPath
        discard MessageBoxW(hwnd, newWideCString(body), newWideCString("VidTool v2 - Complete"), MB_OK or MB_ICONINFORMATION)
      else:
        setText(gState.hStatusLbl, "Failed: " & r.errorMsg)
        discard MessageBoxW(hwnd, newWideCString("Encode failed:\n\n" & r.errorMsg), newWideCString("VidTool Error"), MB_OK or MB_ICONERROR)
      return 0

    of WM_DESTROY:
      if gState.isEncoding:
        gCancelFlag.store(true)
        killActiveEncodeProcess()
        joinThread(gWorkerThread)
        gState.isEncoding = false
      if gState.isSampling:
        killActiveEncodeProcess()
        joinThread(gSampleThread)
        gState.isSampling = false
      if gState.fontNormal != nil: discard DeleteObject(gState.fontNormal)
      if gState.fontBold != nil: discard DeleteObject(gState.fontBold)
      PostQuitMessage(0)
      return 0

    else:
      return DefWindowProcW(hwnd, msg, wParam, lParam)

  proc runWindowsGui*(paths: FfmpegPaths, caps: FfmpegCaps, encoders: seq[EncoderDevice], initialFile = "") =
    gProgressChan.open()
    gResultChan.open()
    gSampleChan.open()
    gState.paths = paths
    gState.caps = caps
    gState.encoders = encoders

    var icc: TInitCommonControlsEx
    icc.dwSize = DWORD(sizeof(TInitCommonControlsEx))
    icc.dwICC = ICC_STANDARD_CLASSES or ICC_PROGRESS_CLASS or ICC_BAR_CLASSES
    discard InitCommonControlsEx(addr icc)

    let hInst = GetModuleHandleW(nil)
    let clsName = newWideCString("VidToolMainWindow")

    var wc: WNDCLASSEXW
    wc.cbSize = UINT(sizeof(WNDCLASSEXW))
    wc.style = CS_HREDRAW or CS_VREDRAW
    wc.lpfnWndProc = wndProc
    wc.hInstance = hInst
    wc.hIcon = LoadIconW(nil, IDI_APPLICATION)
    wc.hCursor = LoadCursorW(nil, IDC_ARROW)
    wc.hbrBackground = cast[HBRUSH](COLOR_BTNFACE + 1)
    wc.lpszClassName = clsName

    if RegisterClassExW(addr wc) == 0:
      return

    let hwnd = CreateWindowExW(
      0, clsName,
      newWideCString("VidTool v2 - Perceptual GPU+CPU Video Optimizer"),
      WS_OVERLAPPEDWINDOW and not WS_MAXIMIZEBOX and not WS_THICKFRAME,
      CW_USEDEFAULT, CW_USEDEFAULT, 788, 724,
      nil, nil, hInst, nil
    )
    if hwnd == nil:
      return

    discard ShowWindow(hwnd, SW_SHOW)
    discard UpdateWindow(hwnd)

    if initialFile.len > 0 and fileExists(initialFile):
      loadVideoPaths(@[initialFile])

    var msg: MSG
    while GetMessageW(addr msg, nil, 0, 0) > 0:
      if IsDialogMessageW(hwnd, addr msg) == 0:
        discard TranslateMessage(addr msg)
        discard DispatchMessageW(addr msg)

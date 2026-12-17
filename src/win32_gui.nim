import std/[os, strutils, strformat, atomics]
import types, ffmpeg_locate, probe, estimator, encoder, win32_api

const
  ID_INPUT_EDIT   = 101'u16
  ID_INPUT_BROWSE = 102'u16
  ID_INFO_LABEL   = 103'u16
  ID_ENCODER_CB   = 104'u16
  ID_MODE_CB      = 105'u16
  ID_SLIDER       = 106'u16
  ID_VALUE_EDIT   = 107'u16
  ID_VALUE_UNIT   = 108'u16
  ID_SCALE_CB     = 109'u16
  ID_PRESET_CB    = 110'u16
  ID_AUDIO_CB     = 111'u16
  ID_OUTPUT_EDIT  = 112'u16
  ID_OUTPUT_BROWSE = 113'u16
  ID_OVERWRITE_CHK = 114'u16
  ID_ESTIMATE_LBL = 115'u16
  ID_PROGRESS_BAR = 116'u16
  ID_STATUS_LBL   = 117'u16
  ID_START_BTN    = 118'u16
  ID_CANCEL_BTN   = 119'u16

  WM_ENCODE_PROGRESS = WM_APP + 1'u32
  WM_ENCODE_DONE     = WM_APP + 2'u32

type
  WorkerPayload = object
    hwnd: HWND
    ffmpegPath: string
    info: VideoInfo
    settings: EncodeSettings

  GuiState = object
    hwnd: HWND
    fontNormal: HFONT
    fontBold: HFONT
    paths: FfmpegPaths
    encoders: seq[EncoderDevice]
    hasVideo: bool
    videoInfo: VideoInfo
    isEncoding: bool
    syncingValue: bool
    cancelFlag: Atomic[bool]

    # Controls
    hInputEdit: HWND
    hInputBrowse: HWND
    hInfoLabel: HWND
    hEncoderCb: HWND
    hModeCb: HWND
    hSlider: HWND
    hValueEdit: HWND
    hValueUnit: HWND
    hScaleCb: HWND
    hPresetCb: HWND
    hAudioCb: HWND
    hOutputEdit: HWND
    hOutputBrowse: HWND
    hOverwriteChk: HWND
    hEstimateLbl: HWND
    hProgressBar: HWND
    hStatusLbl: HWND
    hStartBtn: HWND
    hCancelBtn: HWND

var gState: GuiState
var gWorkerThread: Thread[WorkerPayload]
var gCancelFlag: Atomic[bool]
var gProgressChan: Channel[EncodeProgress]
var gResultChan: Channel[EncodeResult]

proc addComboItem(cb: HWND, text: string) =
  let w = newWideCString(text)
  discard SendMessageW(cb, CB_ADDSTRING, 0, cast[LPARAM](addr w[0]))

proc setComboIndex(cb: HWND, idx: int) =
  discard SendMessageW(cb, CB_SETCURSEL, WPARAM(idx), 0)

proc getComboIndex(cb: HWND): int =
  int(SendMessageW(cb, CB_GETCURSEL, 0, 0))

proc getCurrentMode(): CompressionMode =
  let idx = getComboIndex(gState.hModeCb)
  case idx
  of 0: cmReductionPct
  of 1: cmQualityCq
  of 2: cmTargetBitrate
  of 3: cmTargetSizeMb
  else: cmReductionPct

proc getCurrentSettings(): EncodeSettings =
  let encIdx = clamp(getComboIndex(gState.hEncoderCb), 0, max(0, gState.encoders.len - 1))
  if gState.encoders.len > 0:
    result.encoder = gState.encoders[encIdx]

  result.inputPath = getText(gState.hInputEdit).strip()
  result.outputPath = getText(gState.hOutputEdit).strip()
  result.mode = getCurrentMode()

  let valStr = getText(gState.hValueEdit).strip()
  var numVal = 70.0
  try:
    if valStr.len > 0:
      numVal = parseFloat(valStr)
  except ValueError:
    numVal = 70.0

  result.reductionPct = 70.0
  result.qualityValue = 26
  result.targetBitrateKbps = 5000
  result.targetSizeMb = 500.0

  case result.mode
  of cmReductionPct:  result.reductionPct = clamp(numVal, 1.0, 98.0)
  of cmQualityCq:     result.qualityValue = clamp(int(numVal), 12, 48)
  of cmTargetBitrate: result.targetBitrateKbps = clamp(int(numVal), 100, 100_000)
  of cmTargetSizeMb:  result.targetSizeMb = max(1.0, numVal)

  result.scale = case getComboIndex(gState.hScaleCb)
    of 1: so1080p
    of 2: so720p
    of 3: soHalf
    else: soOriginal

  result.preset = case getComboIndex(gState.hPresetCb)
    of 0: spFastest
    of 1: spFast
    of 2: spBalanced
    of 3: spQuality
    else: spFastest

  result.audioMode = case getComboIndex(gState.hAudioCb)
    of 0: amCopy
    of 1: amAac128
    of 2: amAac96
    of 3: amNoAudio
    else: amCopy

  result.overwrite = SendMessageW(gState.hOverwriteChk, BM_GETCHECK, 0, 0) == BST_CHECKED

proc updateEstimateBanner() =
  if not gState.hasVideo:
    setText(gState.hEstimateLbl, "Select or drop a video file to see current size and estimated output.")
    return
  if gState.encoders.len == 0:
    setText(gState.hEstimateLbl, "No working FFmpeg video encoder detected.")
    return

  let settings = getCurrentSettings()
  let est = computeSizeEstimate(gState.videoInfo, settings)
  let approxPrefix = if est.isExact: "" else: "~"
  let curStr = formatBytes(gState.videoInfo.fileSizeBytes)
  let estStr = approxPrefix & formatBytes(est.estimatedBytes)
  let savStr = &"{est.savingsPct:.1f}%"
  setText(
    gState.hEstimateLbl,
    &"Current: {curStr}   ->   Estimated Output: {estStr}  ({savStr} smaller)\r\n{est.note}"
  )

proc configureSliderForMode(mode: CompressionMode) =
  gState.syncingValue = true
  defer: gState.syncingValue = false

  case mode
  of cmReductionPct:
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 5)
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, 95)
    discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, 70)
    setText(gState.hValueEdit, "70")
    setText(gState.hValueUnit, "% smaller")
  of cmQualityCq:
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 16)
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, 42)
    discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, 26)
    setText(gState.hValueEdit, "26")
    setText(gState.hValueUnit, "CQ (lower=better)")
  of cmTargetBitrate:
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 500)
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, 25000)
    let defKbps = if gState.hasVideo and gState.videoInfo.videoBitrateBps > 0:
      clamp(int(gState.videoInfo.videoBitrateBps div 1000 div 3), 500, 20000)
    else: 5000
    discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, defKbps)
    setText(gState.hValueEdit, $defKbps)
    setText(gState.hValueUnit, "kbps")
  of cmTargetSizeMb:
    let origMb = if gState.hasVideo:
      max(20, int(gState.videoInfo.fileSizeBytes div (1024 * 1024)))
    else: 4000
    let defMb = max(5, int(float(origMb) * 0.30))
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMIN, 0, 5)
    discard SendMessageW(gState.hSlider, TBM_SETRANGEMAX, 1, max(100, origMb))
    discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, defMb)
    setText(gState.hValueEdit, $defMb)
    setText(gState.hValueUnit, "MB")

proc loadVideoFile(path: string) =
  if path.len == 0: return
  setText(gState.hInputEdit, path)
  setText(gState.hStatusLbl, "Probing video metadata...")

  let res = probeVideo(gState.paths.ffprobe, path)
  if not res.ok:
    gState.hasVideo = false
    setText(gState.hInfoLabel, "Error: " & res.err)
    setText(gState.hStatusLbl, "Failed to read video.")
    updateEstimateBanner()
    return

  gState.hasVideo = true
  gState.videoInfo = res.info
  let v = res.info
  let audioDesc = if v.hasAudio: &"{v.audioCodec} ({formatBitrate(v.audioBitrateBps)})" else: "none"
  setText(
    gState.hInfoLabel,
    &"Size: {formatBytes(v.fileSizeBytes)}  |  Duration: {formatDuration(v.durationSec)}  |  {v.width}x{v.height} @ {v.fps:.1f} fps\r\n" &
    &"Video: {v.videoCodec} ({formatBitrate(v.videoBitrateBps)})  |  Audio: {audioDesc}"
  )
  setText(gState.hOutputEdit, defaultOutputPath(path))
  if getCurrentMode() == cmTargetSizeMb:
    configureSliderForMode(cmTargetSizeMb)
  updateEstimateBanner()
  setText(gState.hStatusLbl, "Ready.")

proc openVideoDialog(hwnd: HWND): string =
  var fileBuf = newWideCString("", 1024)
  var ofn: OPENFILENAMEW
  ofn.lStructSize = DWORD(sizeof(OPENFILENAMEW))
  ofn.hwndOwner = hwnd
  ofn.lpstrFilter = newWideCString("Video Files\0*.mp4;*.mkv;*.mov;*.avi;*.webm;*.ts;*.m4v\0All Files\0*.*\0\0")
  ofn.lpstrFile = fileBuf
  ofn.nMaxFile = 1024
  ofn.lpstrTitle = newWideCString("Select Input Video")
  ofn.Flags = OFN_FILEMUSTEXIST or OFN_PATHMUSTEXIST or OFN_NOCHANGEDIR
  if GetOpenFileNameW(addr ofn) != 0:
    return $fileBuf
  return ""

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

proc encodeWorker(payload: WorkerPayload) {.thread.} =
  let res = runEncode(
    payload.ffmpegPath,
    payload.info,
    payload.settings,
    addr gCancelFlag,
    proc(p: EncodeProgress) =
      gProgressChan.send(p)
      discard PostMessageW(payload.hwnd, WM_ENCODE_PROGRESS, 0, 0)
  )
  gResultChan.send(res)
  discard PostMessageW(payload.hwnd, WM_ENCODE_DONE, 0, 0)

proc setUiEncodingState(encoding: bool) =
  gState.isEncoding = encoding
  let en = WINBOOL(if encoding: 0 else: 1)
  discard EnableWindow(gState.hInputBrowse, en)
  discard EnableWindow(gState.hEncoderCb, en)
  discard EnableWindow(gState.hModeCb, en)
  discard EnableWindow(gState.hSlider, en)
  discard EnableWindow(gState.hValueEdit, en)
  discard EnableWindow(gState.hScaleCb, en)
  discard EnableWindow(gState.hPresetCb, en)
  discard EnableWindow(gState.hAudioCb, en)
  discard EnableWindow(gState.hOutputBrowse, en)
  discard EnableWindow(gState.hStartBtn, en)
  discard EnableWindow(gState.hCancelBtn, WINBOOL(if encoding: 1 else: 0))

proc createCtrl(
  hwndParent: HWND, className: string, text: string,
  style: DWORD, x, y, w, h: int32, id: uint16, exStyle: DWORD = 0'u32,
  font: HFONT = nil
): HWND =
  result = CreateWindowExW(
    exStyle,
    newWideCString(className),
    newWideCString(text),
    WS_CHILD or WS_VISIBLE or style,
    x, y, w, h,
    hwndParent,
    cast[HMENU](uint(id)),
    GetModuleHandleW(nil),
    nil
  )
  let f = if font != nil: font else: gState.fontNormal
  if f != nil:
    discard SendMessageW(result, WM_SETFONT, cast[WPARAM](f), 1)

proc buildControls(hwnd: HWND) =
  gState.fontNormal = CreateFontW(-15, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, newWideCString("Segoe UI"))
  gState.fontBold   = CreateFontW(-15, 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, newWideCString("Segoe UI"))

  let pad = 16'i32
  let winW = 668'i32
  var y = 14'i32

  # Input row
  discard createCtrl(hwnd, "STATIC", "Input Video (or drag && drop):", 0, pad, y, 220, 20, 0)
  y += 22
  gState.hInputEdit = createCtrl(hwnd, "EDIT", "", ES_AUTOHSCROLL or WS_TABSTOP, pad, y, winW - 110, 26, ID_INPUT_EDIT, WS_EX_CLIENTEDGE)
  gState.hInputBrowse = createCtrl(hwnd, "BUTTON", "Browse...", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 102, y - 1, 102, 28, ID_INPUT_BROWSE)
  y += 36

  # Video Info
  gState.hInfoLabel = createCtrl(hwnd, "STATIC", "No video loaded.", 0, pad, y, winW, 38, ID_INFO_LABEL)
  y += 46

  # Encoder / Hardware
  discard createCtrl(hwnd, "STATIC", "Hardware / Encoder:", 0, pad, y + 3, 140, 20, 0)
  gState.hEncoderCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 145, y, winW - 145, 220, ID_ENCODER_CB)
  for enc in gState.encoders:
    addComboItem(gState.hEncoderCb, &"{enc.displayName}  [{enc.deviceLabel}]")
  if gState.encoders.len > 0:
    setComboIndex(gState.hEncoderCb, 0)
  y += 34

  # Compression Mode
  discard createCtrl(hwnd, "STATIC", "Compression Mode:", 0, pad, y + 3, 140, 20, 0)
  gState.hModeCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 145, y, 240, 180, ID_MODE_CB)
  for m in CompressionMode:
    addComboItem(gState.hModeCb, $m)
  setComboIndex(gState.hModeCb, 0)
  y += 34

  # Slider + Numeric Edit
  discard createCtrl(hwnd, "STATIC", "Target Value:", 0, pad, y + 4, 140, 20, 0)
  gState.hSlider = createCtrl(hwnd, "msctls_trackbar32", "", TBS_HORZ or TBS_AUTOTICKS or WS_TABSTOP, pad + 140, y, 310, 30, ID_SLIDER)
  gState.hValueEdit = createCtrl(hwnd, "EDIT", "70", ES_AUTOHSCROLL or WS_TABSTOP, pad + 458, y + 2, 76, 25, ID_VALUE_EDIT, WS_EX_CLIENTEDGE)
  gState.hValueUnit = createCtrl(hwnd, "STATIC", "% smaller", 0, pad + 542, y + 5, 130, 20, ID_VALUE_UNIT)
  y += 38

  # Scale & Speed Preset
  discard createCtrl(hwnd, "STATIC", "Resolution Scale:", 0, pad, y + 3, 140, 20, 0)
  gState.hScaleCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 145, y, 190, 160, ID_SCALE_CB)
  for s in ScaleOption: addComboItem(gState.hScaleCb, $s)
  setComboIndex(gState.hScaleCb, 0)

  discard createCtrl(hwnd, "STATIC", "Speed Preset:", 0, pad + 355, y + 3, 95, 20, 0)
  gState.hPresetCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 455, y, winW - 455, 160, ID_PRESET_CB)
  for p in SpeedPreset: addComboItem(gState.hPresetCb, $p)
  setComboIndex(gState.hPresetCb, 0)
  y += 34

  # Audio
  discard createCtrl(hwnd, "STATIC", "Audio:", 0, pad, y + 3, 140, 20, 0)
  gState.hAudioCb = createCtrl(hwnd, "COMBOBOX", "", CBS_DROPDOWNLIST or WS_VSCROLL or WS_TABSTOP, pad + 145, y, 240, 160, ID_AUDIO_CB)
  for a in AudioMode: addComboItem(gState.hAudioCb, $a)
  setComboIndex(gState.hAudioCb, 0)
  y += 38

  # Output path
  discard createCtrl(hwnd, "STATIC", "Output File:", 0, pad, y, 100, 20, 0)
  y += 22
  gState.hOutputEdit = createCtrl(hwnd, "EDIT", "", ES_AUTOHSCROLL or WS_TABSTOP, pad, y, winW - 110, 26, ID_OUTPUT_EDIT, WS_EX_CLIENTEDGE)
  gState.hOutputBrowse = createCtrl(hwnd, "BUTTON", "Save As...", BS_PUSHBUTTON or WS_TABSTOP, pad + winW - 102, y - 1, 102, 28, ID_OUTPUT_BROWSE)
  y += 30
  gState.hOverwriteChk = createCtrl(hwnd, "BUTTON", "Overwrite existing output file if it exists", BS_AUTOCHECKBOX or WS_TABSTOP, pad, y, 300, 22, ID_OVERWRITE_CHK)
  discard SendMessageW(gState.hOverwriteChk, BM_SETCHECK, BST_CHECKED, 0)
  y += 32

  # Estimate Banner
  gState.hEstimateLbl = createCtrl(hwnd, "STATIC", "Select or drop a video file to see current size and estimated output.", 0, pad, y, winW, 40, ID_ESTIMATE_LBL, 0, gState.fontBold)
  y += 48

  # Progress Bar + Status
  gState.hProgressBar = createCtrl(hwnd, "msctls_progress32", "", PBS_SMOOTH, pad, y, winW, 22, ID_PROGRESS_BAR)
  discard SendMessageW(gState.hProgressBar, PBM_SETRANGE32, 0, 1000)
  y += 28
  gState.hStatusLbl = createCtrl(hwnd, "STATIC", "Ready.", 0, pad, y, winW, 22, ID_STATUS_LBL)
  y += 32

  # Action Buttons
  gState.hStartBtn = createCtrl(hwnd, "BUTTON", "Start Compress", BS_DEFPUSHBUTTON or WS_TABSTOP, pad, y, 160, 34, ID_START_BTN, 0, gState.fontBold)
  gState.hCancelBtn = createCtrl(hwnd, "BUTTON", "Cancel", BS_PUSHBUTTON or WS_TABSTOP, pad + 172, y, 100, 34, ID_CANCEL_BTN)
  discard EnableWindow(gState.hCancelBtn, 0)

  configureSliderForMode(cmReductionPct)

proc wndProc(hwnd: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall.} =
  case msg
  of WM_CREATE:
    gState.hwnd = hwnd
    DragAcceptFiles(hwnd, 1)
    buildControls(hwnd)
    return 0

  of WM_DROPFILES:
    if not gState.isEncoding:
      let hDrop = cast[HDROP](wParam)
      var buf = newWideCString("", 1024)
      if DragQueryFileW(hDrop, 0, buf, 1024) > 0:
        loadVideoFile($buf)
      DragFinish(hDrop)
    return 0

  of WM_HSCROLL:
    if cast[HWND](lParam) == gState.hSlider and not gState.syncingValue:
      let pos = SendMessageW(gState.hSlider, TBM_GETPOS, 0, 0)
      gState.syncingValue = true
      setText(gState.hValueEdit, $pos)
      gState.syncingValue = false
      updateEstimateBanner()
    return 0

  of WM_COMMAND:
    let id = loword(wParam)
    let code = hiword(wParam)

    if id == ID_INPUT_BROWSE and code == BN_CLICKED:
      let chosen = openVideoDialog(hwnd)
      if chosen.len > 0:
        loadVideoFile(chosen)

    elif id == ID_OUTPUT_BROWSE and code == BN_CLICKED:
      let chosen = saveVideoDialog(hwnd, getText(gState.hOutputEdit))
      if chosen.len > 0:
        setText(gState.hOutputEdit, chosen)

    elif id == ID_MODE_CB and code == CBN_SELCHANGE:
      configureSliderForMode(getCurrentMode())
      updateEstimateBanner()

    elif (id == ID_ENCODER_CB or id == ID_SCALE_CB or id == ID_PRESET_CB or id == ID_AUDIO_CB) and code == CBN_SELCHANGE:
      updateEstimateBanner()

    elif id == ID_VALUE_EDIT and code == EN_CHANGE and not gState.syncingValue:
      let s = getText(gState.hValueEdit).strip()
      try:
        if s.len > 0:
          let v = parseInt(s)
          gState.syncingValue = true
          discard SendMessageW(gState.hSlider, TBM_SETPOS, 1, v)
          gState.syncingValue = false
      except ValueError:
        discard
      updateEstimateBanner()

    elif id == ID_START_BTN and code == BN_CLICKED:
      if not gState.hasVideo:
        discard MessageBoxW(hwnd, newWideCString("Please select a valid video file first."), newWideCString("VidTool"), MB_OK or MB_ICONINFORMATION)
        return 0
      if gState.encoders.len == 0:
        discard MessageBoxW(hwnd, newWideCString("No working FFmpeg encoder found."), newWideCString("VidTool"), MB_OK or MB_ICONERROR)
        return 0
      let settings = getCurrentSettings()
      if settings.outputPath.len == 0:
        discard MessageBoxW(hwnd, newWideCString("Please specify an output file path."), newWideCString("VidTool"), MB_OK or MB_ICONINFORMATION)
        return 0

      gCancelFlag.store(false)
      setUiEncodingState(true)
      discard SendMessageW(gState.hProgressBar, PBM_SETPOS, 0, 0)
      setText(gState.hStatusLbl, "Starting GPU/CPU encode...")

      let payload = WorkerPayload(
        hwnd: hwnd,
        ffmpegPath: gState.paths.ffmpeg,
        info: gState.videoInfo,
        settings: settings
      )
      createThread(gWorkerThread, encodeWorker, payload)

    elif id == ID_CANCEL_BTN and code == BN_CLICKED:
      gCancelFlag.store(true)
      killActiveEncodeProcess()
      setText(gState.hStatusLbl, "Cancelling...")
      discard EnableWindow(gState.hCancelBtn, 0)

    return 0

  of WM_ENCODE_PROGRESS:
    var p: EncodeProgress
    var got = false
    while true:
      let (ok, item) = gProgressChan.tryRecv()
      if not ok: break
      p = item
      got = true
    if got:
      let barPos = clamp(int(p.pct * 10.0), 0, 1000)
      discard SendMessageW(gState.hProgressBar, PBM_SETPOS, WPARAM(barPos), 0)
      setText(
        gState.hStatusLbl,
        &"{p.pct:.1f}%  |  {p.fps:.0f} fps  |  {p.speedX:.2f}x speed  |  ETA {formatDuration(p.etaSec)}  |  {formatBytes(p.currentSizeBytes)}"
      )
    return 0

  of WM_ENCODE_DONE:
    joinThread(gWorkerThread)
    let (ok, r) = gResultChan.tryRecv()
    setUiEncodingState(false)
    if not ok:
      return 0

    if r.cancelled:
      setText(gState.hStatusLbl, "Cancelled.")
    elif r.success:
      discard SendMessageW(gState.hProgressBar, PBM_SETPOS, 1000, 0)
      let ratio = if gState.videoInfo.fileSizeBytes > 0:
        (1.0 - float(r.outputSizeBytes) / float(gState.videoInfo.fileSizeBytes)) * 100.0
      else: 0.0
      let msg = &"Done in {r.elapsedSec:.1f}s ({r.avgSpeedX:.2f}x)  |  Output: {formatBytes(r.outputSizeBytes)} ({ratio:.1f}% smaller)"
      setText(gState.hStatusLbl, msg)
      discard MessageBoxW(hwnd, newWideCString(msg & "\n\nSaved to:\n" & r.outputPath), newWideCString("Compression Complete"), MB_OK or MB_ICONINFORMATION)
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
    if gState.fontNormal != nil: discard DeleteObject(gState.fontNormal)
    if gState.fontBold != nil: discard DeleteObject(gState.fontBold)
    PostQuitMessage(0)
    return 0

  else:
    return DefWindowProcW(hwnd, msg, wParam, lParam)

proc runWindowsGui*(paths: FfmpegPaths, encoders: seq[EncoderDevice], initialFile = "") =
  gProgressChan.open()
  gResultChan.open()
  gState.paths = paths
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
    0,
    clsName,
    newWideCString("VidTool - GPU Video Compressor"),
    WS_OVERLAPPEDWINDOW and not WS_MAXIMIZEBOX and not WS_THICKFRAME,
    CW_USEDEFAULT, CW_USEDEFAULT, 715, 580,
    nil, nil, hInst, nil
  )
  if hwnd == nil:
    return

  discard ShowWindow(hwnd, SW_SHOW)
  discard UpdateWindow(hwnd)

  if initialFile.len > 0 and fileExists(initialFile):
    loadVideoFile(initialFile)

  var msg: MSG
  while GetMessageW(addr msg, nil, 0, 0) > 0:
    if IsDialogMessageW(hwnd, addr msg) == 0:
      discard TranslateMessage(addr msg)
      discard DispatchMessageW(addr msg)

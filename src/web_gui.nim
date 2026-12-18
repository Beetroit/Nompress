import std/[os, net, strutils, strformat, json, locks, atomics, random, browsers, math]
import types, ffmpeg_locate, probe, hardware, estimator, encoder
when defined(windows):
  import win32_gui, win32_api
else:
  import std/osproc

type
  WebJobState = object
    running: bool
    pct: float
    fps: float
    speedX: float
    etaSec: float
    currentSizeBytes: int64
    statusDetail: string
    done: bool
    cancelled: bool
    success: bool
    outputPath: string
    inputBytes: int64
    outputBytes: int64
    elapsedSec: float
    avgSpeedX: float
    verifiedScore: float
    verifiedMetric: QualityMetric
    chosenCq: int
    detectedContent: ContentType
    caeUsed: bool
    bloatWarning: string
    errorMsg: string

  WebEncodeArg = object
    paths: FfmpegPaths
    info: VideoInfo
    settings: EncodeSettings

var gWebLock: Lock
initLock(gWebLock)
var gWebJob: WebJobState
var gWebCancel: Atomic[bool]
var gWebThread: Thread[WebEncodeArg]
var gWebThreadActive = false

proc nativeBrowseVideo(): string =
  when defined(windows):
    let picked = openVideoDialog(nil)
    if picked.len > 0: return picked[0]
    return ""
  elif defined(macosx):
    try:
      let (outp, code) = execCmdEx("""osascript -e 'POSIX path of (choose file with prompt "Select Video")'""")
      if code == 0: return outp.strip()
    except OSError: discard
    return ""
  else:
    for cmd in [
      """zenity --file-selection --title="Select Video" --file-filter="Videos | *.mp4 *.mkv *.mov *.avi *.webm *.ts *.m4v" """,
      """kdialog --getopenfilename . "*.mp4 *.mkv *.mov *.avi *.webm" """
    ]:
      try:
        let (outp, code) = execCmdEx(cmd)
        if code == 0 and outp.strip().len > 0:
          return outp.strip()
      except OSError: discard
    return ""

proc nativeOpenPath(target: string, revealDir: bool) =
  if not fileExists(target): return
  when defined(windows):
    if revealDir:
      discard ShellExecuteW(nil, newWideCString("open"), newWideCString("explorer.exe"),
                            newWideCString("/select,\"" & target & "\""), nil, SW_SHOW)
    else:
      discard ShellExecuteW(nil, newWideCString("open"), newWideCString(target), nil, nil, SW_SHOW)
  elif defined(macosx):
    if revealDir: discard startProcess("open", args = @["-R", target], options = {poUsePath})
    else: discard startProcess("open", args = @[target], options = {poUsePath})
  else:
    let p = if revealDir: parentDir(target) else: target
    discard startProcess("xdg-open", args = @[p], options = {poUsePath})

proc webEncodeWorker(arg: WebEncodeArg) {.thread, gcsafe.} =
  let res = runEncode(
    arg.paths.ffmpeg, arg.info, arg.settings, addr gWebCancel,
    proc(p: EncodeProgress) {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        withLock gWebLock:
          gWebJob.pct = p.pct
          gWebJob.fps = p.fps
          gWebJob.speedX = p.speedX
          gWebJob.etaSec = p.etaSec
          gWebJob.currentSizeBytes = p.currentSizeBytes
          gWebJob.statusDetail = p.statusDetail,
    ffprobePath = arg.paths.ffprobe
  )
  {.cast(gcsafe).}:
    withLock gWebLock:
      gWebJob.running = false
      gWebJob.done = true
      gWebJob.success = res.success
      gWebJob.cancelled = res.cancelled
      gWebJob.outputPath = res.outputPath
      gWebJob.inputBytes = arg.info.fileSizeBytes
      gWebJob.outputBytes = res.outputSizeBytes
      gWebJob.elapsedSec = res.elapsedSec
      gWebJob.avgSpeedX = res.avgSpeedX
      gWebJob.verifiedScore = res.verifiedScore
      gWebJob.verifiedMetric = res.verifiedMetric
      gWebJob.chosenCq = res.chosenCq
      gWebJob.detectedContent = res.detectedContent
      gWebJob.caeUsed = res.caeUsed
      gWebJob.bloatWarning = res.bloatWarning
      gWebJob.errorMsg = res.errorMsg
      if res.success: gWebJob.pct = 100.0

proc settingsFromJson(node: JsonNode, encoders: seq[EncoderDevice], caps: FfmpegCaps): EncodeSettings =
  let encIdx = clamp(node.getOrDefault("encoderIdx").getInt(0), 0, max(0, encoders.len - 1))
  result.encoder = encoders[encIdx]
  result.profile = SmartProfile(clamp(node.getOrDefault("profileIdx").getInt(0), 0, ord(high(SmartProfile))))
  result.inputPath = node.getOrDefault("inputPath").getStr("").strip()
  result.outputPath = node.getOrDefault("outputPath").getStr("").strip()
  result.mode = CompressionMode(clamp(node.getOrDefault("modeIdx").getInt(0), 0, ord(high(CompressionMode))))
  result.metric = QualityMetric(clamp(node.getOrDefault("metricIdx").getInt(0), 0, ord(high(QualityMetric))))
  result.perceptualTarget = node.getOrDefault("perceptualTarget").getFloat(41.5)
  result.reductionPct = clamp(node.getOrDefault("reductionPct").getFloat(70.0), 1.0, 98.0)
  result.qualityValue = clamp(node.getOrDefault("qualityValue").getInt(26), 10, 58)
  result.targetBitrateKbps = clamp(node.getOrDefault("targetBitrateKbps").getInt(5000), 80, 100_000)
  result.targetSizeMb = max(1.0, node.getOrDefault("targetSizeMb").getFloat(25.0))
  result.scale = ScaleOption(clamp(node.getOrDefault("scaleIdx").getInt(0), 0, ord(high(ScaleOption))))
  result.fpsOption = FpsOption(clamp(node.getOrDefault("fpsIdx").getInt(0), 0, ord(high(FpsOption))))
  result.preset = SpeedPreset(clamp(node.getOrDefault("presetIdx").getInt(3), 0, ord(high(SpeedPreset))))
  result.audioMode = AudioMode(clamp(node.getOrDefault("audioIdx").getInt(0), 0, ord(high(AudioMode))))
  result.contentType = ContentType(clamp(node.getOrDefault("contentIdx").getInt(0), 0, ord(high(ContentType))))
  result.bitDepth = BitDepthOption(clamp(node.getOrDefault("bitDepthIdx").getInt(0), 0, ord(high(BitDepthOption))))
  result.enableCae = node.getOrDefault("enableCae").getBool(false)
  result.enableDedup = node.getOrDefault("enableDedup").getBool(false)
  result.verifyQuality = node.getOrDefault("verifyQuality").getBool(true)
  result.noBloatGuard = true
  result.overwrite = node.getOrDefault("overwrite").getBool(true)
  result.ffmpegCaps = caps

  if result.outputPath.len == 0 and result.inputPath.len > 0:
    let effB = if result.encoder.workerBackends.len > 0: result.encoder.workerBackends[0] else: result.encoder.backend
    result.outputPath = defaultOutputPath(result.inputPath, "_compressed", preferredExtFor(effB, result.audioMode))

proc infoToJson(v: VideoInfo): JsonNode =
  %*{
    "path": v.path,
    "sizeBytes": v.fileSizeBytes,
    "sizeFmt": formatBytes(v.fileSizeBytes),
    "durationSec": v.durationSec,
    "durationFmt": formatDuration(v.durationSec),
    "width": v.width,
    "height": v.height,
    "fps": round(v.fps, 2),
    "videoCodec": v.videoCodec,
    "bitDepth": v.bitDepth,
    "isHdr": v.isHdr,
    "videoBitrateFmt": formatBitrate(v.videoBitrateBps),
    "hasAudio": v.hasAudio,
    "audioCodec": v.audioCodec,
    "audioBitrateFmt": formatBitrate(v.audioBitrateBps)
  }

proc estToJson(e: SizeEstimate, origBytes: int64, warn = ""): JsonNode =
  %*{
    "estimatedBytes": e.estimatedBytes,
    "estimatedFmt": formatBytes(e.estimatedBytes),
    "minFmt": formatBytes(e.minEstimatedBytes),
    "maxFmt": formatBytes(e.maxEstimatedBytes),
    "savingsPct": round(e.savingsPct, 1),
    "qualityLabel": e.qualityLabel,
    "isSampled": e.isSampled,
    "sampledCq": e.sampledCq,
    "sampledMetricScore": round(e.sampledMetricScore, 2),
    "previewPath": e.previewPath,
    "note": e.note,
    "warn": warn,
    "origFmt": formatBytes(origBytes)
  }

proc buildHtmlPage(token: string, initialFile: string): string =
  let safeInit = initialFile.replace("\\", "\\\\").replace("\"", "\\\"")
  return """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>VidTool v2 — Perceptual GPU+CPU Video Optimizer</title>
<style>
  :root{--bg:#0b0f17;--card:#131a26;--border:#233047;--fg:#e6edf7;--muted:#8fa3bf;--accent:#4f8cff;--ok:#22c55e;--warn:#f59e0b;--err:#ef4444;}
  *{box-sizing:border-box;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif}
  body{margin:0;background:var(--bg);color:var(--fg);padding:24px;display:flex;justify-content:center}
  .wrap{width:100%;max-width:860px;display:flex;flex-direction:column;gap:14px}
  .hdr{display:flex;justify-content:space-between;align-items:center}
  h1{margin:0;font-size:22px;letter-spacing:-.3px}
  .badge{font-size:12px;padding:4px 10px;border-radius:999px;background:#1a2538;border:1px solid var(--border);color:#9cc2ff}
  .card{background:var(--card);border:1px solid var(--border);border-radius:12px;padding:16px;display:flex;flex-direction:column;gap:12px}
  .row{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
  .grid{display:grid;grid-template-columns:1fr 1fr;gap:12px}
  @media(max-width:680px){.grid{grid-template-columns:1fr}}
  label{font-size:12px;color:var(--muted);display:flex;flex-direction:column;gap:5px;flex:1}
  input[type=text],input[type=number],select{background:#0d131d;color:var(--fg);border:1px solid var(--border);border-radius:8px;padding:8px 10px;font-size:13px;width:100%}
  input[type=range]{width:100%;accent-color:var(--accent)}
  button{background:#1d2a40;color:var(--fg);border:1px solid var(--border);border-radius:8px;padding:9px 14px;font-size:13px;font-weight:600;cursor:pointer}
  button:hover{background:#263754}
  button.primary{background:var(--accent);border-color:var(--accent);color:#fff}
  button.primary:hover{background:#3b79f0}
  button.danger{background:#3a1820;border-color:#6e2636;color:#ff9aa8}
  button:disabled{opacity:.45;cursor:not-allowed}
  .chk{display:flex;align-items:center;gap:6px;font-size:13px;color:var(--fg);cursor:pointer}
  .info{font-size:13px;color:var(--muted);background:#0d131d;padding:10px 12px;border-radius:8px;border:1px solid var(--border)}
  .est{font-size:14px;font-weight:600;color:#c7e0ff;background:#0f1d33;padding:12px;border-radius:8px;border:1px solid #254370}
  .est small{display:block;font-weight:400;color:var(--muted);margin-top:4px}
  .bar-bg{height:14px;background:#0d131d;border-radius:999px;overflow:hidden;border:1px solid var(--border)}
  .bar-fill{height:100%;width:0%;background:linear-gradient(90deg,#3b82f6,#22c55e);transition:width .2s}
  .status{font-size:13px;color:var(--muted)}
  .score{background:#0e2419;border:1px solid #1f5c3a;color:#bbf7d0;padding:12px;border-radius:8px;font-size:13px;display:none}
</style>
</head>
<body>
<div class="wrap">
  <div class="hdr">
    <h1>VidTool v2 <span style="color:var(--muted);font-weight:400;font-size:14px">Cross-Platform Local Optimizer</span></h1>
    <span id="capsBadge" class="badge">Loading hardware...</span>
  </div>

  <div class="card">
    <div class="row">
      <label style="flex:1">Input Video Path (zero-copy native picker)
        <input id="inPath" type="text" placeholder="Click Browse or paste full video file path..."/>
      </label>
      <button id="browseBtn" style="margin-top:17px">Browse...</button>
      <button id="probeBtn" style="margin-top:17px">Load</button>
    </div>
    <div id="vidInfo" class="info">No video loaded.</div>
  </div>

  <div class="card">
    <div class="grid">
      <label>Smart Profile<select id="profileCb"></select></label>
      <label>Hardware / Codec<select id="encoderCb"></select></label>
      <label>Compression Mode<select id="modeCb"></select></label>
      <label>Perceptual Metric<select id="metricCb"></select></label>
    </div>
    <div class="row">
      <label style="flex:2">Target Value (<span id="valUnit">XPSNR</span>)
        <input id="valSlider" type="range" min="34" max="48" step="0.5" value="41.5"/>
      </label>
      <label style="flex:0 0 110px">Exact<input id="valNum" type="number" step="0.5" value="41.5"/></label>
    </div>
    <div class="grid">
      <label>Speed / Compression Preset<select id="presetCb"></select></label>
      <label>Resolution Scale<select id="scaleCb"></select></label>
      <label>Audio<select id="audioCb"></select></label>
      <label>Frame Rate<select id="fpsCb"></select></label>
      <label>Content Type<select id="contentCb"></select></label>
      <label>Bit Depth<select id="bitDepthCb"></select></label>
    </div>
    <div class="row" style="gap:18px;padding-top:4px">
      <label class="chk"><input id="caeChk" type="checkbox"/> Per-Scene Adaptive CAE (Av1an-style)</label>
      <label class="chk"><input id="dedupChk" type="checkbox"/> VFR Screen Dedup (mpdecimate)</label>
      <label class="chk"><input id="verifyChk" type="checkbox" checked/> Verify Quality Scorecard (~1s)</label>
      <label class="chk"><input id="owChk" type="checkbox" checked/> Overwrite</label>
    </div>
    <label>Output File Path<input id="outPath" type="text" placeholder="Auto-generated next to input file"/></label>
  </div>

  <div id="estBox" class="est">Load a video to estimate size and perceptual quality.</div>
  <div id="scoreBox" class="score"></div>

  <div class="card">
    <div class="bar-bg"><div id="barFill" class="bar-fill"></div></div>
    <div id="statusTxt" class="status">Ready.</div>
    <div class="row">
      <button id="startBtn" class="primary">Start Optimize</button>
      <button id="sampleBtn">Sample / Auto-Pilot Probe</button>
      <button id="cancelBtn" class="danger" disabled>Cancel</button>
      <span style="flex:1"></span>
      <button id="openDirBtn" disabled>Open Folder</button>
      <button id="playBtn" disabled>Play Result</button>
    </div>
  </div>
</div>

<script>
const TOKEN = """" & token & """";
const INITIAL_FILE = """" & safeInit & """";
let state = { loaded: false, lastOut: "", previewPath: "", pollTimer: null, initData: null };

async function api(path, body) {
  const opts = { headers: { "X-VidTool-Token": TOKEN, "Content-Type": "application/json" } };
  if (body !== undefined) { opts.method = "POST"; opts.body = JSON.stringify(body); }
  const r = await fetch(path, opts);
  return await r.json();
}

function fillSelect(id, items) {
  const el = document.getElementById(id);
  el.innerHTML = "";
  items.forEach((t, i) => { const o = document.createElement("option"); o.value = i; o.textContent = t; el.appendChild(o); });
}

function gatherSettings() {
  const modeIdx = +document.getElementById("modeCb").value;
  const v = +document.getElementById("valNum").value;
  return {
    inputPath: document.getElementById("inPath").value.trim(),
    outputPath: document.getElementById("outPath").value.trim(),
    profileIdx: +document.getElementById("profileCb").value,
    encoderIdx: +document.getElementById("encoderCb").value,
    modeIdx,
    metricIdx: +document.getElementById("metricCb").value,
    perceptualTarget: modeIdx === 0 ? v : 41.5,
    reductionPct: modeIdx === 1 ? v : 70,
    qualityValue: modeIdx === 2 ? Math.round(v) : 26,
    targetBitrateKbps: modeIdx === 3 ? Math.round(v) : 5000,
    targetSizeMb: modeIdx === 4 ? v : 25,
    presetIdx: +document.getElementById("presetCb").value,
    scaleIdx: +document.getElementById("scaleCb").value,
    audioIdx: +document.getElementById("audioCb").value,
    fpsIdx: +document.getElementById("fpsCb").value,
    contentIdx: +document.getElementById("contentCb").value,
    bitDepthIdx: +document.getElementById("bitDepthCb").value,
    enableCae: document.getElementById("caeChk").checked,
    enableDedup: document.getElementById("dedupChk").checked,
    verifyQuality: document.getElementById("verifyChk").checked,
    overwrite: document.getElementById("owChk").checked
  };
}

function syncSliderRange(valOverride) {
  const mode = +document.getElementById("modeCb").value;
  const metric = +document.getElementById("metricCb").value;
  const sl = document.getElementById("valSlider"), num = document.getElementById("valNum"), unit = document.getElementById("valUnit");
  document.getElementById("metricCb").disabled = mode !== 0;
  let min=34, max=48, step=0.5, def=41.5, u="XPSNR target";
  if (mode === 0) {
    if (metric === 1) { min=80; max=98; step=0.5; def=93; u="VMAF target"; }
    else if (metric === 2) { min=55; max=92; step=1; def=80; u="SSIMU2 target"; }
  } else if (mode === 1) { min=5; max=98; step=1; def=70; u="% smaller"; }
  else if (mode === 2) { min=12; max=54; step=1; def=26; u="CQ/CRF (lower=better)"; }
  else if (mode === 3) { min=300; max=25000; step=100; def=5000; u="kbps"; }
  else { min=2; max=2000; step=0.5; def=25; u="MB target"; }
  const val = valOverride !== undefined ? valOverride : def;
  sl.min = min; sl.max = max; sl.step = step; sl.value = val;
  num.step = step; num.value = val; unit.textContent = u;
}

async function applyProfile(idx) {
  if (idx === 6) return;
  const res = await api("/api/profile", { profileIdx: idx });
  if (!res.ok) return;
  document.getElementById("encoderCb").value = res.encoderIdx;
  document.getElementById("modeCb").value = res.modeIdx;
  document.getElementById("metricCb").value = res.metricIdx;
  document.getElementById("presetCb").value = res.presetIdx;
  document.getElementById("audioCb").value = res.audioIdx;
  document.getElementById("contentCb").value = res.contentIdx;
  document.getElementById("bitDepthCb").value = res.bitDepthIdx;
  document.getElementById("caeChk").checked = res.enableCae;
  document.getElementById("dedupChk").checked = res.enableDedup;
  document.getElementById("verifyChk").checked = res.verifyQuality;
  syncSliderRange(res.targetVal);
  refreshEstimate();
}

function renderEst(e) {
  const box = document.getElementById("estBox");
  const tag = e.isSampled ? "Sampled Output" : "Estimated Output";
  const warnHtml = e.warn ? `<small style="color:var(--warn)">&#9888; ${e.warn}</small>` : "";
  box.innerHTML = `Current: ${e.origFmt} &rarr; ${tag}: ~${e.estimatedFmt} (${e.savingsPct}% smaller)<small>${e.note}</small>${warnHtml}`;
}

async function refreshEstimate() {
  if (!state.loaded) return;
  const r = await api("/api/estimate", gatherSettings());
  if (r.ok) {
    renderEst(r.est);
    if (r.suggestedOut) document.getElementById("outPath").value = r.suggestedOut;
  }
}

async function loadPath(p) {
  if (!p) return;
  document.getElementById("inPath").value = p;
  document.getElementById("statusTxt").textContent = "Probing video...";
  const r = await api("/api/probe", gatherSettings());
  if (!r.ok) {
    document.getElementById("vidInfo").textContent = "Error: " + r.err;
    document.getElementById("statusTxt").textContent = "Probe failed.";
    return;
  }
  state.loaded = true;
  const v = r.info;
  const hdr = v.isHdr ? " HDR" : "";
  const aud = v.hasAudio ? `${v.audioCodec} (${v.audioBitrateFmt})` : "none";
  document.getElementById("vidInfo").textContent =
    `${v.sizeFmt}  |  ${v.durationFmt}  |  ${v.width}x${v.height} @ ${v.fps} fps (${v.bitDepth}-bit${hdr})  |  Video: ${v.videoCodec} (${v.videoBitrateFmt})  |  Audio: ${aud}`;
  document.getElementById("outPath").value = r.defaultOut;
  renderEst(r.est);
  document.getElementById("statusTxt").textContent = "Ready.";
}

function setBusy(b) {
  ["browseBtn","probeBtn","startBtn","sampleBtn"].forEach(id => document.getElementById(id).disabled = b);
  document.getElementById("cancelBtn").disabled = !b;
}

async function pollStatus() {
  const s = await api("/api/status");
  document.getElementById("barFill").style.width = `${Math.min(100, s.pct).toFixed(1)}%`;
  if (s.running) {
    document.getElementById("statusTxt").textContent =
      `${s.pct.toFixed(1)}%  |  ${Math.round(s.fps)} fps  |  ${s.speedX.toFixed(2)}x  |  ETA ${s.etaFmt}  |  ${s.curSizeFmt}  ${s.statusDetail ? "| " + s.statusDetail : ""}`;
    state.pollTimer = setTimeout(pollStatus, 250);
  } else if (s.done) {
    setBusy(false);
    if (s.success) {
      state.lastOut = s.outputPath;
      document.getElementById("openDirBtn").disabled = false;
      const pb = document.getElementById("playBtn");
      pb.textContent = "Play Result";
      pb.disabled = false;
      document.getElementById("statusTxt").textContent =
        `Done in ${s.elapsedSec.toFixed(1)}s (${s.avgSpeedX.toFixed(2)}x) — ${s.outputFmt} (${s.savingsPct.toFixed(1)}% smaller)`;
      const sc = document.getElementById("scoreBox");
      let parts = [`Saved: ${s.savingsPct.toFixed(1)}% (${s.inputFmt} -> ${s.outputFmt})`];
      if (s.chosenCq > 0) parts.push(`CQ ${s.chosenCq}`);
      if (s.caeUsed) parts.push("Per-Scene CAE");
      parts.push(`Content: ${s.detectedContent}`);
      if (s.verifiedScore > 0) parts.push(`Verified ${s.verifiedMetric}: ${s.verifiedScore.toFixed(2)}`);
      if (s.bloatWarning) parts.push(s.bloatWarning);
      sc.textContent = parts.join("  |  ");
      sc.style.display = "block";
    } else {
      document.getElementById("statusTxt").textContent = s.cancelled ? "Cancelled." : ("Failed: " + s.errorMsg);
    }
  }
}

async function boot() {
  const d = await api("/api/init");
  state.initData = d;
  document.getElementById("capsBadge").textContent = d.badge;
  fillSelect("profileCb", d.profiles);
  fillSelect("encoderCb", d.encoders);
  fillSelect("modeCb", d.modes);
  fillSelect("metricCb", d.metrics);
  fillSelect("presetCb", d.presets);
  fillSelect("scaleCb", d.scales);
  fillSelect("audioCb", d.audios);
  fillSelect("fpsCb", d.fpsOpts);
  fillSelect("contentCb", d.contents);
  fillSelect("bitDepthCb", d.bitDepths);

  document.getElementById("profileCb").onchange = e => applyProfile(+e.target.value);
  document.getElementById("modeCb").onchange = () => { document.getElementById("profileCb").value = 6; syncSliderRange(); refreshEstimate(); };
  document.getElementById("metricCb").onchange = () => { document.getElementById("profileCb").value = 6; syncSliderRange(); refreshEstimate(); };
  ["encoderCb","presetCb","scaleCb","audioCb","fpsCb","contentCb","bitDepthCb","caeChk","dedupChk","verifyChk"].forEach(id => {
    document.getElementById(id).onchange = () => { document.getElementById("profileCb").value = 6; refreshEstimate(); };
  });
  document.getElementById("valSlider").oninput = e => { document.getElementById("valNum").value = e.target.value; document.getElementById("profileCb").value = 6; refreshEstimate(); };
  document.getElementById("valNum").oninput = e => { document.getElementById("valSlider").value = e.target.value; document.getElementById("profileCb").value = 6; refreshEstimate(); };

  document.getElementById("browseBtn").onclick = async () => {
    const r = await api("/api/browse", {});
    if (r.ok && r.path) loadPath(r.path);
  };
  document.getElementById("probeBtn").onclick = () => loadPath(document.getElementById("inPath").value.trim());
  document.getElementById("sampleBtn").onclick = async () => {
    if (!state.loaded) return;
    setBusy(true);
    document.getElementById("statusTxt").textContent = "Running perceptual auto-pilot probe (~2-5s)...";
    const r = await api("/api/sample", gatherSettings());
    setBusy(false);
    if (r.ok) {
      renderEst(r.est);
      if (r.est.previewPath) {
        state.previewPath = r.est.previewPath;
        const pb = document.getElementById("playBtn");
        pb.textContent = "Play Preview";
        pb.disabled = false;
        document.getElementById("statusTxt").textContent = "Sample complete — click 'Play Preview' to inspect quality!";
      } else {
        document.getElementById("statusTxt").textContent = "Sample complete.";
      }
    }
    else { document.getElementById("statusTxt").textContent = "Sample failed: " + r.err; }
  };
  document.getElementById("startBtn").onclick = async () => {
    if (!state.loaded) return;
    document.getElementById("scoreBox").style.display = "none";
    document.getElementById("barFill").style.width = "1%";
    setBusy(true);
    const r = await api("/api/start", gatherSettings());
    if (!r.ok) { setBusy(false); document.getElementById("statusTxt").textContent = "Error: " + r.err; return; }
    pollStatus();
  };
  document.getElementById("cancelBtn").onclick = async () => { await api("/api/cancel", {}); };
  document.getElementById("openDirBtn").onclick = async () => { await api("/api/open", { path: state.lastOut, reveal: true }); };
  document.getElementById("playBtn").onclick = async () => {
    const target = state.lastOut || state.previewPath;
    if (target) await api("/api/open", { path: target, reveal: false });
  };

  await applyProfile(0);
  if (INITIAL_FILE) loadPath(INITIAL_FILE);
}
boot();
</script>
</body>
</html>"""

proc sendHttp(client: Socket, status: string, contentType: string, body: string) =
  let resp = "HTTP/1.1 " & status & "\r\n" &
    "Content-Type: " & contentType & "\r\n" &
    "Content-Length: " & $body.len & "\r\n" &
    "Cache-Control: no-store\r\n" &
    "Connection: close\r\n\r\n" & body
  try:
    client.send(resp)
  except CatchableError:
    discard

proc generateToken(): string =
  randomize()
  const hex = "0123456789abcdef"
  result = newString(32)
  for i in 0 ..< 32:
    result[i] = hex[rand(15)]

proc runWebGui*(paths: FfmpegPaths, caps: FfmpegCaps, encoders: seq[EncoderDevice], initialFile = "", port = 0, openBrowser = true): int =
  let token = generateToken()
  let server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(port), "127.0.0.1")
  server.listen()
  let (_, boundPort) = server.getLocalAddr()
  let url = &"http://127.0.0.1:{int(boundPort)}/?token={token}"

  echo "==================================================="
  echo "  VidTool v2 - Cross-Platform Web UI"
  echo &"  URL: {url}"
  echo "  Press Ctrl+C to stop server."
  echo "==================================================="
  stdout.flushFile()
  if openBrowser:
    try: openDefaultBrowser(url)
    except CatchableError: discard

  setControlCHook(proc() {.noconv.} =
    killActiveEncodeProcess()
    quit(0)
  )

  var cachedInfo: VideoInfo
  var hasCachedInfo = false
  var cachedSampledCq = 0
  var cachedSampledContent = ctAuto

  while true:
    var client: Socket
    try:
      server.accept(client)
    except CatchableError:
      continue

    try:
      let reqLine = client.recvLine(timeout = 5000)
      if reqLine.len == 0:
        client.close(); continue
      let parts = reqLine.splitWhitespace()
      if parts.len < 2:
        client.close(); continue
      let meth = parts[0]
      let fullTarget = parts[1]
      var reqPath = fullTarget
      var queryStr = ""
      let qIdx = fullTarget.find('?')
      if qIdx >= 0:
        reqPath = fullTarget[0 ..< qIdx]
        queryStr = fullTarget[qIdx + 1 .. ^1]

      var contentLen = 0
      var hdrToken = ""
      while true:
        let hl = client.recvLine(timeout = 5000)
        if hl.len == 0 or hl == "\r\n": break
        let cIdx = hl.find(':')
        if cIdx > 0:
          let k = hl[0 ..< cIdx].strip().toLowerAscii()
          let v = hl[cIdx + 1 .. ^1].strip()
          if k == "content-length":
            try: contentLen = parseInt(v)
            except ValueError: discard
          elif k == "x-vidtool-token":
            hdrToken = v

      var body = ""
      if contentLen > 0 and contentLen <= 2_000_000:
        body = newString(contentLen)
        var got = 0
        while got < contentLen:
          let n = client.recv(addr body[got], contentLen - got, timeout = 5000)
          if n <= 0: break
          got += n
        body.setLen(got)

      if reqPath == "/" and meth == "GET":
        if ("token=" & token) notin queryStr:
          sendHttp(client, "403 Forbidden", "text/plain", "Forbidden: open the tokenized URL printed by VidTool.")
        else:
          sendHttp(client, "200 OK", "text/html; charset=utf-8", buildHtmlPage(token, initialFile))
        client.close()
        continue

      # All /api/* endpoints strictly require per-session header token
      if hdrToken != token:
        sendHttp(client, "403 Forbidden", "application/json", $(%*{"ok": false, "err": "Invalid token"}))
        client.close()
        continue

      if reqPath == "/api/init":
        var encArr = newJArray()
        for e in encoders: encArr.add(%(&"{e.displayName} [{e.deviceLabel}]"))
        var profArr = newJArray(); for x in SmartProfile: profArr.add(%($x))
        var modeArr = newJArray(); for x in CompressionMode: modeArr.add(%($x))
        var metArr = newJArray(); for x in QualityMetric: metArr.add(%($x))
        var preArr = newJArray(); for x in SpeedPreset: preArr.add(%($x))
        var scArr = newJArray(); for x in ScaleOption: scArr.add(%($x))
        var audArr = newJArray(); for x in AudioMode: audArr.add(%($x))
        var fpsArr = newJArray(); for x in FpsOption: fpsArr.add(%($x))
        var cntArr = newJArray(); for x in ContentType: cntArr.add(%($x))
        var bdArr = newJArray(); for x in BitDepthOption: bdArr.add(%($x))
        var badgeParts = @[encoders[0].deviceLabel]
        if caps.hasXpsnr: badgeParts.add("XPSNR")
        if caps.hasVmaf: badgeParts.add("VMAF")
        if caps.svtAv1EncApp.len > 0: badgeParts.add("PSY/HDR Drop-In")
        if caps.vshipPath.len > 0: badgeParts.add("Vship SSIMU2")
        let resp = %*{
          "ok": true,
          "badge": badgeParts.join(" • "),
          "profiles": profArr, "encoders": encArr, "modes": modeArr, "metrics": metArr,
          "presets": preArr, "scales": scArr, "audios": audArr, "fpsOpts": fpsArr,
          "contents": cntArr, "bitDepths": bdArr
        }
        sendHttp(client, "200 OK", "application/json", $resp)

      elif reqPath == "/api/profile" and meth == "POST":
        let j = parseJson(body)
        let pIdx = clamp(j.getOrDefault("profileIdx").getInt(0), 0, ord(high(SmartProfile)))
        var s = EncodeSettings(ffmpegCaps: caps, encoder: encoders[0])
        applySmartProfile(SmartProfile(pIdx), encoders, s)
        let tVal = case s.mode
          of cmAutoPerceptual: s.perceptualTarget
          of cmReductionPct: s.reductionPct
          of cmQualityCq: float(s.qualityValue)
          of cmTargetBitrate: float(s.targetBitrateKbps)
          of cmTargetSizeMb: s.targetSizeMb
        let resp = %*{
          "ok": true,
          "encoderIdx": findEncoderByBackend(encoders, s.encoder.backend),
          "modeIdx": ord(s.mode), "metricIdx": ord(s.metric),
          "presetIdx": ord(s.preset), "audioIdx": ord(s.audioMode),
          "contentIdx": ord(s.contentType), "bitDepthIdx": ord(s.bitDepth),
          "enableCae": s.enableCae, "enableDedup": s.enableDedup,
          "verifyQuality": s.verifyQuality, "targetVal": tVal
        }
        sendHttp(client, "200 OK", "application/json", $resp)

      elif reqPath == "/api/browse" and meth == "POST":
        let picked = nativeBrowseVideo()
        sendHttp(client, "200 OK", "application/json", $(%*{"ok": picked.len > 0, "path": picked}))

      elif reqPath == "/api/probe" and meth == "POST":
        let j = parseJson(body)
        let s = settingsFromJson(j, encoders, caps)
        let pr = probeVideo(paths.ffprobe, s.inputPath)
        if not pr.ok:
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": pr.err}))
        else:
          cachedInfo = pr.info; hasCachedInfo = true
          cachedSampledCq = 0; cachedSampledContent = ctAuto
          let effB = if s.encoder.workerBackends.len > 0: s.encoder.workerBackends[0] else: s.encoder.backend
          let defOut = defaultOutputPath(s.inputPath, "_compressed", preferredExtFor(effB, s.audioMode))
          let est = computeSizeEstimate(pr.info, s)
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": true, "info": infoToJson(pr.info), "defaultOut": defOut, "est": estToJson(est, pr.info.fileSizeBytes, tradeoffWarnings(s))}))

      elif reqPath == "/api/estimate" and meth == "POST":
        let j = parseJson(body)
        let s = settingsFromJson(j, encoders, caps)
        if not hasCachedInfo or not sameFilePath(cachedInfo.path, s.inputPath):
          let pr = probeVideo(paths.ffprobe, s.inputPath)
          if pr.ok: cachedInfo = pr.info; hasCachedInfo = true
        if not hasCachedInfo:
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": "No video loaded"}))
        else:
          cachedSampledCq = 0; cachedSampledContent = ctAuto
          let est = computeSizeEstimate(cachedInfo, s)
          let effB = if s.encoder.workerBackends.len > 0: s.encoder.workerBackends[0] else: s.encoder.backend
          let sug = defaultOutputPath(s.inputPath, "_compressed", preferredExtFor(effB, s.audioMode))
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": true, "est": estToJson(est, cachedInfo.fileSizeBytes, tradeoffWarnings(s)), "suggestedOut": sug}))

      elif reqPath == "/api/sample" and meth == "POST":
        let j = parseJson(body)
        let s = settingsFromJson(j, encoders, caps)
        if not hasCachedInfo:
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": "Load a video first"}))
        else:
          let (ok, est, err) = runSampleEstimate(paths.ffmpeg, cachedInfo, s)
          if ok:
            cachedSampledCq = est.sampledCq
            cachedSampledContent = est.sampledContent
            sendHttp(client, "200 OK", "application/json", $(%*{"ok": true, "est": estToJson(est, cachedInfo.fileSizeBytes, tradeoffWarnings(s))}))
          else: sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": err}))

      elif reqPath == "/api/start" and meth == "POST":
        let j = parseJson(body)
        var s = settingsFromJson(j, encoders, caps)
        if cachedSampledCq > 0: s.sampledCqOverride = cachedSampledCq
        if cachedSampledContent != ctAuto: s.sampledContent = cachedSampledContent
        var alreadyRunning = false
        withLock gWebLock: alreadyRunning = gWebJob.running
        if alreadyRunning:
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": "Encode already running"}))
        elif not hasCachedInfo:
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": false, "err": "Load a video first"}))
        else:
          if gWebThreadActive:
            joinThread(gWebThread)
            gWebThreadActive = false
          gWebCancel.store(false)
          withLock gWebLock:
            gWebJob = WebJobState(running: true, statusDetail: "Starting...")
          createThread(gWebThread, webEncodeWorker, WebEncodeArg(paths: paths, info: cachedInfo, settings: s))
          gWebThreadActive = true
          sendHttp(client, "200 OK", "application/json", $(%*{"ok": true}))

      elif reqPath == "/api/status":
        var snap: WebJobState
        withLock gWebLock: snap = gWebJob
        let sav = if snap.inputBytes > 0: (1.0 - float(snap.outputBytes) / float(snap.inputBytes)) * 100.0 else: 0.0
        let resp = %*{
          "running": snap.running, "done": snap.done, "success": snap.success, "cancelled": snap.cancelled,
          "pct": snap.pct, "fps": snap.fps, "speedX": snap.speedX, "etaFmt": formatDuration(snap.etaSec),
          "curSizeFmt": formatBytes(snap.currentSizeBytes), "statusDetail": snap.statusDetail,
          "outputPath": snap.outputPath, "inputFmt": formatBytes(snap.inputBytes),
          "outputFmt": formatBytes(snap.outputBytes), "savingsPct": round(sav, 1),
          "elapsedSec": snap.elapsedSec, "avgSpeedX": snap.avgSpeedX,
          "verifiedScore": snap.verifiedScore, "verifiedMetric": metricShortName(snap.verifiedMetric),
          "chosenCq": snap.chosenCq, "detectedContent": $snap.detectedContent,
          "caeUsed": snap.caeUsed, "bloatWarning": snap.bloatWarning, "errorMsg": snap.errorMsg
        }
        sendHttp(client, "200 OK", "application/json", $resp)

      elif reqPath == "/api/cancel" and meth == "POST":
        gWebCancel.store(true)
        killActiveEncodeProcess()
        sendHttp(client, "200 OK", "application/json", $(%*{"ok": true}))

      elif reqPath == "/api/open" and meth == "POST":
        let j = parseJson(body)
        nativeOpenPath(j.getOrDefault("path").getStr(""), j.getOrDefault("reveal").getBool(false))
        sendHttp(client, "200 OK", "application/json", $(%*{"ok": true}))

      else:
        sendHttp(client, "404 Not Found", "application/json", $(%*{"ok": false, "err": "Not found"}))
    except CatchableError:
      discard
    finally:
      client.close()
  return 0

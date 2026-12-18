import std/[os, osproc, streams, strutils, strformat, times, json]
import types, ffmpeg_locate

type
  D3dAdaptersInfo* = object
    nvidiaIdx*: int
    nvidiaName*: string
    amdIdx*: int
    amdName*: string
    intelIdx*: int
    intelName*: string
    vaapiDevice*: string

  HwProfile* = object
    schemaVersion*: int
    fingerprint*: string
    adapters*: D3dAdaptersInfo
    workingCodecs*: seq[string]
    nvencFps*: float
    nvencAv1Fps*: float
    nvencHevcFps*: float
    qsvFps*: float
    amfFps*: float
    vtFps*: float
    vaapiFps*: float
    cpuFps*: float
    svtAv1Fps*: float
    nvencAv1Caps*: EncoderCaps
    nvencHevcCaps*: EncoderCaps
    nvencH264Caps*: EncoderCaps
    qsvAv1Caps*: EncoderCaps
    qsvHevcCaps*: EncoderCaps
    amfAv1Caps*: EncoderCaps
    amfHevcCaps*: EncoderCaps
    vtHevcCaps*: EncoderCaps
    vaapiAv1Caps*: EncoderCaps
    vaapiHevcCaps*: EncoderCaps

const HwSchemaVersion = 3

proc runAndCapture(exePath: string, args: openArray[string]): tuple[output: string, exitCode: int] =
  try:
    let p = startProcess(
      exePath,
      args = @args,
      options = {poStdErrToStdOut}
    )
    var lines: seq[string] = @[]
    var line = ""
    let strm = p.outputStream()
    while strm.readLine(line):
      lines.add(line)
    let code = p.waitForExit()
    p.close()
    return (lines.join("\n"), code)
  except OSError as e:
    return (e.msg, -1)

when defined(windows):
  proc extractParenName(line: string): string =
    let l = line.find('(')
    let r = line.rfind(')')
    if l >= 0 and r > l:
      return line[l + 1 ..< r].strip()
    return ""

proc detectAdapters*(ffmpegPath: string): D3dAdaptersInfo =
  result.nvidiaIdx = -1
  result.amdIdx = -1
  result.intelIdx = -1
  result.vaapiDevice = ""

  when defined(windows):
    for idx in 0 .. 4:
      let (outp, _) = runAndCapture(ffmpegPath, @[
        "-nostdin", "-hide_banner", "-v", "verbose",
        "-init_hw_device", "d3d11va=d0:" & $idx,
        "-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.05",
        "-frames:v", "1", "-f", "null", "-"
      ])
      var sawAdapter = false
      for line in outp.splitLines():
        if "Using device " in line:
          sawAdapter = true
          let name = extractParenName(line)
          if "10de:" in line and result.nvidiaIdx < 0:
            result.nvidiaIdx = idx
            result.nvidiaName = name.replace("NVIDIA GeForce ", "")
          elif "1002:" in line and result.amdIdx < 0:
            result.amdIdx = idx
            result.amdName = name
          elif "8086:" in line and result.intelIdx < 0:
            result.intelIdx = idx
            result.intelName = name
          elif "1414:" in line:
            return
      if not sawAdapter:
        break
  elif defined(linux):
    for dev in ["/dev/dri/renderD128", "/dev/dri/renderD129"]:
      if fileExists(dev):
        result.vaapiDevice = dev
        break

proc queryNvidiaGpuName(fallbackName: string): string =
  try:
    let (output, code) = execCmdEx("nvidia-smi -L", options = {poUsePath, poStdErrToStdOut})
    if code == 0:
      for line in output.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("GPU "):
          let colonIdx = trimmed.find(':')
          if colonIdx >= 0:
            var name = trimmed[colonIdx + 1 .. ^1].strip()
            let uuidIdx = name.find("(UUID:")
            if uuidIdx > 0:
              name = name[0 ..< uuidIdx].strip()
            name = name.replace("NVIDIA GeForce ", "")
            if name.len > 0:
              return name
  except OSError:
    discard
  if fallbackName.len > 0:
    return fallbackName
  return "NVIDIA GPU"

proc queryAppleChipName(): string =
  when defined(macosx):
    try:
      let (output, code) = execCmdEx("sysctl -n machdep.cpu.brand_string", options = {poUsePath, poStdErrToStdOut})
      if code == 0 and output.strip().len > 0:
        return output.strip()
    except OSError:
      discard
    return "Apple Silicon"
  else:
    return ""

proc detectNvencEngineCount(gpuName: string): int =
  let u = gpuName.toUpperAscii()
  if "5090" in u:
    return 3
  for pat in ["4070 TI", "4080", "4090", "5070 TI", "5080", "L40", "6000 ADA", "A6000"]:
    if pat in u:
      return 2
  return 2 # Modern NVIDIA drivers allow 5-8 concurrent sessions; 2 parallel sessions still boost single-NVENC cards

proc testEncoderArgs(ffmpegPath, codec: string, extraPre: seq[string], extraPost: seq[string]): bool =
  var args = @["-nostdin", "-hide_banner", "-loglevel", "error"]
  args.add(extraPre)
  args.add(["-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.05", "-frames:v", "1", "-c:v", codec])
  args.add(extraPost)
  args.add(["-f", "null", "-"])
  let (_, code) = runAndCapture(ffmpegPath, args)
  return code == 0

proc testEncoderWorks(ffmpegPath, codec: string, vaapiDev = ""): bool =
  if codec.endsWith("_vaapi"):
    if vaapiDev.len == 0:
      return false
    return testEncoderArgs(
      ffmpegPath, codec,
      @["-vaapi_device", vaapiDev],
      @["-vf", "format=nv12,hwupload"]
    )
  return testEncoderArgs(ffmpegPath, codec, @[], @[])

proc probeNvencCaps(ffmpegPath, codec, gpuName: string): EncoderCaps =
  result.maxSessions = detectNvencEngineCount(gpuName)
  if codec in ["av1_nvenc", "hevc_nvenc"]:
    result.supports10Bit = testEncoderArgs(ffmpegPath, codec, @[], @["-pix_fmt", "p010le"])
  result.supportsUhq = testEncoderArgs(ffmpegPath, codec, @[], @["-tune", "uhq"])
  result.supportsLookahead = testEncoderArgs(ffmpegPath, codec, @[], @["-rc-lookahead", "16"])
  result.supportsMultipass = testEncoderArgs(ffmpegPath, codec, @[], @["-multipass", "fullres"])
  result.supportsTemporalFilter = testEncoderArgs(ffmpegPath, codec, @[], @["-tf_level", "4"])
  if codec in ["hevc_nvenc", "h264_nvenc"]:
    result.supportsBRef = testEncoderArgs(ffmpegPath, codec, @[], @["-b_ref_mode", "middle"])

proc probeSimple10BitCaps(ffmpegPath, codec: string, pixFmt = "p010le", vaapiDev = ""): EncoderCaps =
  result.maxSessions = 2
  if codec.endsWith("_vaapi"):
    if vaapiDev.len > 0:
      result.supports10Bit = testEncoderArgs(
        ffmpegPath, codec,
        @["-vaapi_device", vaapiDev],
        @["-vf", "format=p010le,hwupload"]
      )
  else:
    result.supports10Bit = testEncoderArgs(ffmpegPath, codec, @[], @["-pix_fmt", pixFmt])

proc benchmarkEngineFps(ffmpegPath, codec: string, extraPre: seq[string], extraPost: seq[string]): float =
  var args = @["-nostdin", "-hide_banner", "-loglevel", "error"]
  args.add(extraPre)
  args.add(["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=30:d=1.5", "-c:v", codec])
  args.add(extraPost)
  args.add(["-f", "null", "-"])
  let t0 = epochTime()
  let (_, code) = runAndCapture(ffmpegPath, args)
  let dt = max(0.05, epochTime() - t0)
  if code != 0:
    return 0.0
  return 45.0 / dt

proc hwCachePaths(): seq[string] =
  when defined(windows):
    let localApp = getEnv("LOCALAPPDATA")
    if localApp.len > 0:
      result.add(localApp / "VidTool" / "hw_profile_v2.json")
    result.add(getTempDir() / "VidTool" / "hw_profile_v2.json")
  elif defined(macosx):
    result.add(getHomeDir() / "Library" / "Caches" / "VidTool" / "hw_profile_v2.json")
    result.add(getTempDir() / "VidTool" / "hw_profile_v2.json")
  else:
    let xdg = getEnv("XDG_CACHE_HOME")
    if xdg.len > 0: result.add(xdg / "vidtool" / "hw_profile_v2.json")
    else: result.add(getHomeDir() / ".cache" / "vidtool" / "hw_profile_v2.json")
    result.add(getTempDir() / "vidtool" / "hw_profile_v2.json")

proc capsToJson(c: EncoderCaps): JsonNode =
  %*{
    "b10": c.supports10Bit,
    "uhq": c.supportsUhq,
    "la": c.supportsLookahead,
    "bref": c.supportsBRef,
    "tf": c.supportsTemporalFilter,
    "mp": c.supportsMultipass,
    "sess": c.maxSessions
  }

proc jsonToCaps(n: JsonNode): EncoderCaps =
  if n == nil or n.kind != JObject:
    return EncoderCaps(maxSessions: 2)
  result.supports10Bit = n.getOrDefault("b10").getBool(false)
  result.supportsUhq = n.getOrDefault("uhq").getBool(false)
  result.supportsLookahead = n.getOrDefault("la").getBool(false)
  result.supportsBRef = n.getOrDefault("bref").getBool(false)
  result.supportsTemporalFilter = n.getOrDefault("tf").getBool(false)
  result.supportsMultipass = n.getOrDefault("mp").getBool(false)
  result.maxSessions = max(1, n.getOrDefault("sess").getInt(2))

proc loadCachedProfile(fp: string): tuple[found: bool, prof: HwProfile] =
  for p in hwCachePaths():
    if not fileExists(p):
      continue
    try:
      let node = parseJson(readFile(p))
      if node.getOrDefault("schemaVersion").getInt(0) == HwSchemaVersion and
         node.getOrDefault("fingerprint").getStr("") == fp:
        var wc: seq[string] = @[]
        let wcNode = node.getOrDefault("workingCodecs")
        if wcNode != nil and wcNode.kind == JArray:
          for item in wcNode: wc.add(item.getStr(""))
        let ad = node.getOrDefault("adapters")
        var adInfo = D3dAdaptersInfo(nvidiaIdx: -1, amdIdx: -1, intelIdx: -1)
        if ad != nil and ad.kind == JObject:
          adInfo.nvidiaIdx = ad.getOrDefault("nvidiaIdx").getInt(-1)
          adInfo.nvidiaName = ad.getOrDefault("nvidiaName").getStr("")
          adInfo.amdIdx = ad.getOrDefault("amdIdx").getInt(-1)
          adInfo.amdName = ad.getOrDefault("amdName").getStr("")
          adInfo.intelIdx = ad.getOrDefault("intelIdx").getInt(-1)
          adInfo.intelName = ad.getOrDefault("intelName").getStr("")
          adInfo.vaapiDevice = ad.getOrDefault("vaapiDevice").getStr("")
        return (true, HwProfile(
          schemaVersion: HwSchemaVersion,
          fingerprint: fp,
          adapters: adInfo,
          workingCodecs: wc,
          nvencFps: node.getOrDefault("nvencFps").getFloat(0.0),
          nvencAv1Fps: node.getOrDefault("nvencAv1Fps").getFloat(0.0),
          nvencHevcFps: node.getOrDefault("nvencHevcFps").getFloat(0.0),
          qsvFps: node.getOrDefault("qsvFps").getFloat(0.0),
          amfFps: node.getOrDefault("amfFps").getFloat(0.0),
          vtFps: node.getOrDefault("vtFps").getFloat(0.0),
          vaapiFps: node.getOrDefault("vaapiFps").getFloat(0.0),
          cpuFps: node.getOrDefault("cpuFps").getFloat(0.0),
          svtAv1Fps: node.getOrDefault("svtAv1Fps").getFloat(0.0),
          nvencAv1Caps: jsonToCaps(node.getOrDefault("nvencAv1Caps")),
          nvencHevcCaps: jsonToCaps(node.getOrDefault("nvencHevcCaps")),
          nvencH264Caps: jsonToCaps(node.getOrDefault("nvencH264Caps")),
          qsvAv1Caps: jsonToCaps(node.getOrDefault("qsvAv1Caps")),
          qsvHevcCaps: jsonToCaps(node.getOrDefault("qsvHevcCaps")),
          amfAv1Caps: jsonToCaps(node.getOrDefault("amfAv1Caps")),
          amfHevcCaps: jsonToCaps(node.getOrDefault("amfHevcCaps")),
          vtHevcCaps: jsonToCaps(node.getOrDefault("vtHevcCaps")),
          vaapiAv1Caps: jsonToCaps(node.getOrDefault("vaapiAv1Caps")),
          vaapiHevcCaps: jsonToCaps(node.getOrDefault("vaapiHevcCaps"))
        ))
    except CatchableError:
      discard
  return (false, HwProfile())

proc saveCachedProfile(prof: HwProfile) =
  var wcArr = newJArray()
  for c in prof.workingCodecs: wcArr.add(%c)
  let node = %*{
    "schemaVersion": HwSchemaVersion,
    "fingerprint": prof.fingerprint,
    "workingCodecs": wcArr,
    "adapters": {
      "nvidiaIdx": prof.adapters.nvidiaIdx,
      "nvidiaName": prof.adapters.nvidiaName,
      "amdIdx": prof.adapters.amdIdx,
      "amdName": prof.adapters.amdName,
      "intelIdx": prof.adapters.intelIdx,
      "intelName": prof.adapters.intelName,
      "vaapiDevice": prof.adapters.vaapiDevice
    },
    "nvencFps": prof.nvencFps,
    "nvencAv1Fps": prof.nvencAv1Fps,
    "nvencHevcFps": prof.nvencHevcFps,
    "qsvFps": prof.qsvFps,
    "amfFps": prof.amfFps,
    "vtFps": prof.vtFps,
    "vaapiFps": prof.vaapiFps,
    "cpuFps": prof.cpuFps,
    "svtAv1Fps": prof.svtAv1Fps,
    "nvencAv1Caps": capsToJson(prof.nvencAv1Caps),
    "nvencHevcCaps": capsToJson(prof.nvencHevcCaps),
    "nvencH264Caps": capsToJson(prof.nvencH264Caps),
    "qsvAv1Caps": capsToJson(prof.qsvAv1Caps),
    "qsvHevcCaps": capsToJson(prof.qsvHevcCaps),
    "amfAv1Caps": capsToJson(prof.amfAv1Caps),
    "amfHevcCaps": capsToJson(prof.amfHevcCaps),
    "vtHevcCaps": capsToJson(prof.vtHevcCaps),
    "vaapiAv1Caps": capsToJson(prof.vaapiAv1Caps),
    "vaapiHevcCaps": capsToJson(prof.vaapiHevcCaps)
  }
  for p in hwCachePaths():
    try:
      createDir(parentDir(p))
      writeFile(p, $node)
      return
    except CatchableError:
      discard

proc optimalSvtWorkers*(): int =
  let cores = max(1, countProcessors())
  if cores >= 24: 4
  elif cores >= 12: 3
  elif cores >= 6: 2
  else: 1

proc calibrateHardware(
  ffmpegPath, fp, nvidiaName, amdName, vaapiDev: string,
  working: seq[EncoderBackend],
  forceRecalibrate: bool
): HwProfile =
  if not forceRecalibrate:
    let cached = loadCachedProfile(fp)
    if cached.found:
      return cached.prof

  result.schemaVersion = HwSchemaVersion
  result.fingerprint = fp

  if ebNvencH264 in working:
    result.nvencH264Caps = probeNvencCaps(ffmpegPath, "h264_nvenc", nvidiaName)
    result.nvencFps = benchmarkEngineFps(ffmpegPath, "h264_nvenc", @[], @["-preset", "p1", "-bf", "0", "-rc", "constqp", "-qp", "28", "-pix_fmt", "yuv420p"])
  if ebNvencHevc in working:
    result.nvencHevcCaps = probeNvencCaps(ffmpegPath, "hevc_nvenc", nvidiaName)
    result.nvencHevcFps = benchmarkEngineFps(ffmpegPath, "hevc_nvenc", @[], @["-preset", "p4", "-rc", "vbr", "-cq", "28", "-b:v", "0", "-pix_fmt", "yuv420p"])
  if ebNvencAv1 in working:
    result.nvencAv1Caps = probeNvencCaps(ffmpegPath, "av1_nvenc", nvidiaName)
    result.nvencAv1Fps = benchmarkEngineFps(ffmpegPath, "av1_nvenc", @[], @["-preset", "p4", "-rc", "vbr", "-cq", "30", "-b:v", "0", "-pix_fmt", "yuv420p"])
  if ebQsvH264 in working:
    result.qsvFps = benchmarkEngineFps(ffmpegPath, "h264_qsv", @[], @["-preset", "veryfast", "-bf", "0", "-global_quality", "28", "-pix_fmt", "nv12"])
  if ebQsvHevc in working:
    result.qsvHevcCaps = probeSimple10BitCaps(ffmpegPath, "hevc_qsv", "p010le")
  if ebQsvAv1 in working:
    result.qsvAv1Caps = probeSimple10BitCaps(ffmpegPath, "av1_qsv", "p010le")
  if ebAmfH264 in working:
    let rawAmf = benchmarkEngineFps(ffmpegPath, "h264_amf", @[], @["-quality", "speed", "-usage", "ultralowlatency", "-bf", "0", "-rc", "cqp", "-qp_i", "28", "-qp_p", "28", "-pix_fmt", "yuv420p"])
    let isDiscreteAmd = "RX " in amdName.toUpperAscii()
    result.amfFps = if isDiscreteAmd: rawAmf else: rawAmf * 0.45
  if ebAmfHevc in working:
    result.amfHevcCaps = probeSimple10BitCaps(ffmpegPath, "hevc_amf", "p010le")
  if ebAmfAv1 in working:
    result.amfAv1Caps = probeSimple10BitCaps(ffmpegPath, "av1_amf", "p010le")
  if ebVtHevc in working:
    result.vtHevcCaps = probeSimple10BitCaps(ffmpegPath, "hevc_videotoolbox", "p010le")
    result.vtFps = benchmarkEngineFps(ffmpegPath, "hevc_videotoolbox", @[], @["-q:v", "65"])
  if ebVaapiH264 in working and vaapiDev.len > 0:
    result.vaapiFps = benchmarkEngineFps(ffmpegPath, "h264_vaapi", @["-vaapi_device", vaapiDev], @["-vf", "format=nv12,hwupload"])
  if ebVaapiHevc in working and vaapiDev.len > 0:
    result.vaapiHevcCaps = probeSimple10BitCaps(ffmpegPath, "hevc_vaapi", "p010le", vaapiDev)
  if ebVaapiAv1 in working and vaapiDev.len > 0:
    result.vaapiAv1Caps = probeSimple10BitCaps(ffmpegPath, "av1_vaapi", "p010le", vaapiDev)
  if ebCpuX264 in working:
    result.cpuFps = benchmarkEngineFps(ffmpegPath, "libx264", @[], @["-preset", "ultrafast", "-bf", "0", "-crf", "28", "-pix_fmt", "yuv420p"])
  if ebCpuSvtAv1 in working:
    result.svtAv1Fps = benchmarkEngineFps(ffmpegPath, "libsvtav1", @[], @["-preset", "8", "-crf", "34", "-pix_fmt", "yuv420p10le"])

  saveCachedProfile(result)

proc capsForBackend(prof: HwProfile, b: EncoderBackend): EncoderCaps =
  case b
  of ebNvencAv1:  prof.nvencAv1Caps
  of ebNvencHevc: prof.nvencHevcCaps
  of ebNvencH264: prof.nvencH264Caps
  of ebQsvAv1:    prof.qsvAv1Caps
  of ebQsvHevc:   prof.qsvHevcCaps
  of ebAmfAv1:    prof.amfAv1Caps
  of ebAmfHevc:   prof.amfHevcCaps
  of ebVtHevc:    prof.vtHevcCaps
  of ebVaapiAv1:  prof.vaapiAv1Caps
  of ebVaapiHevc: prof.vaapiHevcCaps
  of ebCpuSvtAv1, ebCpuSvtAv1Ext, ebCpuVvenc, ebCpuX265:
    EncoderCaps(supports10Bit: true, maxSessions: optimalSvtWorkers())
  else:
    EncoderCaps(maxSessions: 1)

proc formatCapBadges(c: EncoderCaps): string =
  var parts: seq[string] = @[]
  if c.supports10Bit: parts.add("10-bit")
  if c.supportsUhq: parts.add("UHQ")
  if parts.len > 0: " [" & parts.join("+") & "]" else: ""

proc detectEncoders*(paths: FfmpegPaths, forceRecalibrate = false): seq[EncoderDevice] =
  let ffmpegPath = paths.ffmpeg
  let dbg = getEnv("VIDTOOL_DEBUG") == "1"
  let ffSize = try: getFileSize(ffmpegPath) except OSError: 0'i64
  let fastFp = &"{countProcessors()}|{ffmpegPath}|{ffSize}"

  var usedCache = false
  var prof: HwProfile
  var adapters: D3dAdaptersInfo
  var nvidiaName = ""
  var cachedWorking: seq[string] = @[]

  if not forceRecalibrate:
    let cached = loadCachedProfile(fastFp)
    if cached.found and cached.prof.workingCodecs.len > 0:
      usedCache = true
      prof = cached.prof
      adapters = prof.adapters
      nvidiaName = if adapters.nvidiaName.len > 0: adapters.nvidiaName else: "NVIDIA GPU"
      cachedWorking = prof.workingCodecs

  var availableInFfmpeg = ""
  if not usedCache:
    if dbg: stderr.writeLine("[debug] detectEncoders: querying -encoders"); stderr.flushFile()
    let (avail, encCode) = runAndCapture(ffmpegPath, @["-nostdin", "-hide_banner", "-encoders"])
    if encCode != 0:
      return @[]
    availableInFfmpeg = avail
    adapters = detectAdapters(ffmpegPath)
    nvidiaName = queryNvidiaGpuName(adapters.nvidiaName)
    adapters.nvidiaName = nvidiaName

  let amdLabel = if adapters.amdName.len > 0: adapters.amdName else: "AMD Radeon"
  let intelLabel = if adapters.intelName.len > 0: adapters.intelName else: "Intel iGPU/Arc"
  let appleLabel = queryAppleChipName()
  let vaapiLabel = if adapters.vaapiDevice.len > 0: "VA-API (" & extractFilename(adapters.vaapiDevice) & ")" else: "VA-API"
  let cpuLabel = "CPU (" & $countProcessors() & "T)"

  type Candidate = tuple[backend: EncoderBackend, codec, label, devLabel: string, isGpu, isCuda: bool]
  var candidates: seq[Candidate] = @[]

  when defined(macosx):
    candidates.add([
      (ebVtHevc,    "hevc_videotoolbox", "Apple VideoToolbox HEVC", appleLabel, true, false),
      (ebVtH264,    "h264_videotoolbox", "Apple VideoToolbox H.264", appleLabel, true, false),
    ])
  else:
    candidates.add([
      (ebNvencAv1,  "av1_nvenc",  "NVENC AV1 (Best GPU)", nvidiaName, true, true),
      (ebNvencHevc, "hevc_nvenc", "NVENC HEVC", nvidiaName, true, true),
      (ebNvencH264, "h264_nvenc", "NVENC H.264", nvidiaName, true, true),
      (ebQsvAv1,    "av1_qsv",    "Intel QSV AV1", intelLabel, true, false),
      (ebQsvHevc,   "hevc_qsv",   "Intel QSV HEVC", intelLabel, true, false),
      (ebQsvH264,   "h264_qsv",   "Intel QSV H.264", intelLabel, true, false),
    ])
    when defined(windows):
      candidates.add([
        (ebAmfAv1,    "av1_amf",    "AMD AMF AV1", amdLabel, true, false),
        (ebAmfHevc,   "hevc_amf",   "AMD AMF HEVC", amdLabel, true, false),
        (ebAmfH264,   "h264_amf",   "AMD AMF H.264", amdLabel, true, false),
      ])
    elif defined(linux):
      candidates.add([
        (ebVaapiAv1,  "av1_vaapi",  "VA-API AV1", vaapiLabel, true, false),
        (ebVaapiHevc, "hevc_vaapi", "VA-API HEVC", vaapiLabel, true, false),
        (ebVaapiH264, "h264_vaapi", "VA-API H.264", vaapiLabel, true, false),
      ])

  candidates.add([
    (ebCpuSvtAv1, "libsvtav1", "CPU SVT-AV1 10-bit (Archival)", cpuLabel, false, false),
    (ebCpuVvenc,  "libvvenc",  "CPU VVenC H.266/VVC (Max Ratio)", cpuLabel, false, false),
    (ebCpuX265,   "libx265",   "CPU x265 HEVC", cpuLabel, false, false),
    (ebCpuX264,   "libx264",   "CPU x264 H.264", cpuLabel, false, false),
  ])

  var working: seq[EncoderBackend] = @[]
  var workingNames: seq[string] = @[]
  var singleMap: seq[tuple[c: Candidate]] = @[]

  if usedCache:
    for c in candidates:
      if c.codec in cachedWorking:
        working.add(c.backend)
        workingNames.add(c.codec)
        singleMap.add((c: c))
  else:
    for c in candidates:
      if (" " & c.codec & " ") in availableInFfmpeg or c.codec in availableInFfmpeg:
        if dbg: stderr.writeLine("[debug] testing codec: ", c.codec); stderr.flushFile()
        if testEncoderWorks(ffmpegPath, c.codec, adapters.vaapiDevice):
          if dbg: stderr.writeLine("[debug] codec OK: ", c.codec); stderr.flushFile()
          working.add(c.backend)
          workingNames.add(c.codec)
          singleMap.add((c: c))

  # Optional external SVT-AV1 drop-in (e.g. SVT-AV1-PSYEX / SVT-AV1-HDR)
  let hasExtSvt = paths.svtAv1EncApp.len > 0 and fileExists(paths.svtAv1EncApp)
  if hasExtSvt:
    working.add(ebCpuSvtAv1Ext)
    workingNames.add("svtav1_ext")

  if not usedCache:
    prof = calibrateHardware(
      ffmpegPath, fastFp, nvidiaName, adapters.amdName, adapters.vaapiDevice,
      working, true
    )
    prof.adapters = adapters
    prof.workingCodecs = workingNames
    saveCachedProfile(prof)

  var singles: seq[EncoderDevice] = @[]
  var av1Gpus: seq[EncoderBackend] = @[]
  var hevcGpus: seq[EncoderBackend] = @[]
  var h264Gpus: seq[EncoderBackend] = @[]

  for item in singleMap:
    let c = item.c
    let caps = capsForBackend(prof, c.backend)
    let badge = formatCapBadges(caps)
    singles.add(EncoderDevice(
      backend: c.backend,
      codecName: c.codec,
      displayName: c.label & badge,
      deviceLabel: c.devLabel,
      isGpu: c.isGpu,
      supportsCudaPipeline: c.isCuda,
      isTurbo: false,
      isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: caps,
      workerBackends: @[c.backend],
      workerWeights: @[1.0],
      workerCaps: @[caps]
    ))
    if c.backend in [ebNvencAv1, ebQsvAv1, ebAmfAv1, ebVaapiAv1]: av1Gpus.add(c.backend)
    if c.backend in [ebNvencHevc, ebQsvHevc, ebAmfHevc, ebVtHevc, ebVaapiHevc]: hevcGpus.add(c.backend)
    if c.backend in [ebNvencH264, ebQsvH264, ebAmfH264, ebVtH264, ebVaapiH264]: h264Gpus.add(c.backend)

  if hasExtSvt:
    let extCaps = EncoderCaps(supports10Bit: true, maxSessions: optimalSvtWorkers())
    singles.add(EncoderDevice(
      backend: ebCpuSvtAv1Ext,
      codecName: "svtav1_ext",
      displayName: "Drop-In SVT-AV1 (" & extractFilename(paths.svtAv1EncApp) & ") [10-bit]",
      deviceLabel: cpuLabel,
      isGpu: false,
      supportsCudaPipeline: false,
      isTurbo: false,
      isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: extCaps,
      workerBackends: @[ebCpuSvtAv1Ext],
      workerWeights: @[1.0],
      workerCaps: @[extCaps]
    ))

  # 1. AUTO OPTIMAL (#1 default): Best homogeneous modern 10-bit encoder for speed + quality ceiling
  var optBackend = ebCpuX264
  var optWorkers: seq[EncoderBackend] = @[]
  var optWeights: seq[float] = @[]
  var optCaps: seq[EncoderCaps] = @[]
  var optLabel = ""
  var optIsGpu = false
  var optCuda = false

  if ebNvencAv1 in working:
    optBackend = ebNvencAv1
    let c = prof.nvencAv1Caps
    let n = clamp(c.maxSessions, 1, 3)
    for _ in 0 ..< n:
      optWorkers.add(ebNvencAv1); optWeights.add(1.0); optCaps.add(c)
    optLabel = &"{nvidiaName} AV1 x{n}{formatCapBadges(c)}"
    optIsGpu = true; optCuda = true
  elif ebQsvAv1 in working:
    optBackend = ebQsvAv1
    let c = prof.qsvAv1Caps
    optWorkers = @[ebQsvAv1, ebQsvAv1]; optWeights = @[1.0, 1.0]; optCaps = @[c, c]
    optLabel = &"{intelLabel} AV1 x2{formatCapBadges(c)}"
    optIsGpu = true
  elif ebAmfAv1 in working:
    optBackend = ebAmfAv1
    let c = prof.amfAv1Caps
    optWorkers = @[ebAmfAv1]; optWeights = @[1.0]; optCaps = @[c]
    optLabel = &"{amdLabel} AV1{formatCapBadges(c)}"
    optIsGpu = true
  elif ebNvencHevc in working:
    optBackend = ebNvencHevc
    let c = prof.nvencHevcCaps
    let n = clamp(c.maxSessions, 1, 3)
    for _ in 0 ..< n:
      optWorkers.add(ebNvencHevc); optWeights.add(1.0); optCaps.add(c)
    optLabel = &"{nvidiaName} HEVC x{n}{formatCapBadges(c)}"
    optIsGpu = true; optCuda = true
  elif ebVtHevc in working:
    optBackend = ebVtHevc
    let c = prof.vtHevcCaps
    optWorkers = @[ebVtHevc, ebVtHevc]; optWeights = @[1.0, 1.0]; optCaps = @[c, c]
    optLabel = &"{appleLabel} HEVC x2{formatCapBadges(c)}"
    optIsGpu = true
  elif ebVaapiAv1 in working:
    optBackend = ebVaapiAv1
    let c = prof.vaapiAv1Caps
    optWorkers = @[ebVaapiAv1]; optWeights = @[1.0]; optCaps = @[c]
    optLabel = &"{vaapiLabel} AV1{formatCapBadges(c)}"
    optIsGpu = true
  elif ebQsvHevc in working:
    optBackend = ebQsvHevc
    let c = prof.qsvHevcCaps
    optWorkers = @[ebQsvHevc]; optWeights = @[1.0]; optCaps = @[c]
    optLabel = &"{intelLabel} HEVC{formatCapBadges(c)}"
    optIsGpu = true
  elif ebCpuSvtAv1Ext in working or ebCpuSvtAv1 in working:
    let b = if ebCpuSvtAv1Ext in working: ebCpuSvtAv1Ext else: ebCpuSvtAv1
    optBackend = b
    let n = optimalSvtWorkers()
    let c = EncoderCaps(supports10Bit: true, maxSessions: n)
    for _ in 0 ..< n:
      optWorkers.add(b); optWeights.add(1.0); optCaps.add(c)
    optLabel = &"SVT-AV1 10-bit x{n} Workers ({countProcessors()}T)"
    optIsGpu = false
  elif working.len > 0:
    optBackend = working[0]
    let c = capsForBackend(prof, optBackend)
    optWorkers = @[optBackend]; optWeights = @[1.0]; optCaps = @[c]
    optLabel = $optBackend

  if optWorkers.len > 0:
    result.add(EncoderDevice(
      backend: ebAutoOptimal,
      codecName: "auto_optimal",
      displayName: "AUTO OPTIMAL (Best 10-bit Quality + Speed)",
      deviceLabel: optLabel,
      isGpu: optIsGpu,
      supportsCudaPipeline: optCuda,
      isTurbo: optWorkers.len >= 2,
      isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: optCaps[0],
      workerBackends: optWorkers,
      workerWeights: optWeights,
      workerCaps: optCaps
    ))

  # 2. Parallel 10-bit SVT-AV1 (Scene-chunked CPU Archival King!)
  if ebCpuSvtAv1Ext in working or ebCpuSvtAv1 in working:
    let b = if ebCpuSvtAv1Ext in working: ebCpuSvtAv1Ext else: ebCpuSvtAv1
    let n = max(2, optimalSvtWorkers())
    let c = EncoderCaps(supports10Bit: true, maxSessions: n)
    var w: seq[EncoderBackend] = @[]
    var wt: seq[float] = @[]
    var wc: seq[EncoderCaps] = @[]
    for _ in 0 ..< n:
      w.add(b); wt.add(1.0); wc.add(c)
    let tag = if b == ebCpuSvtAv1Ext: "Drop-In PSY/HDR " else: ""
    result.add(EncoderDevice(
      backend: ebTurboSvtAv1,
      codecName: "turbo_svtav1",
      displayName: &"PARALLEL {tag}SVT-AV1 10-bit ({n}x Scene Workers - Archival)",
      deviceLabel: &"{cpuLabel} x{n} chunks",
      isGpu: false,
      supportsCudaPipeline: false,
      isTurbo: true,
      isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: c,
      workerBackends: w,
      workerWeights: wt,
      workerCaps: wc
    ))

  # 3. Parallel 10-bit VVenC (H.266/VVC Raw Compression Ceiling!)
  if ebCpuVvenc in working:
    let n = max(2, optimalSvtWorkers())
    let c = EncoderCaps(supports10Bit: true, maxSessions: n)
    var w: seq[EncoderBackend] = @[]
    var wt: seq[float] = @[]
    var wc: seq[EncoderCaps] = @[]
    for _ in 0 ..< n:
      w.add(ebCpuVvenc); wt.add(1.0); wc.add(c)
    result.add(EncoderDevice(
      backend: ebTurboVvenc,
      codecName: "turbo_vvenc",
      displayName: &"PARALLEL VVenC H.266/VVC 10-bit ({n}x Workers - Max Ratio)",
      deviceLabel: &"{cpuLabel} x{n} chunks (MKV)",
      isGpu: false,
      supportsCudaPipeline: false,
      isTurbo: true,
      isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: c,
      workerBackends: w,
      workerWeights: wt,
      workerCaps: wc
    ))

  # 4. Homogeneous Multi-Session NVENC AV1 / HEVC / H.264
  if ebNvencAv1 in working:
    let c = prof.nvencAv1Caps
    let n = clamp(c.maxSessions, 2, 3)
    var w: seq[EncoderBackend] = @[]; var wt: seq[float] = @[]; var wc: seq[EncoderCaps] = @[]
    for _ in 0 ..< n: w.add(ebNvencAv1); wt.add(1.0); wc.add(c)
    result.add(EncoderDevice(
      backend: ebTurboNvencAv1,
      codecName: "turbo_nvenc_av1",
      displayName: &"TURBO NVENC AV1 ({n}x GPU Sessions){formatCapBadges(c)}",
      deviceLabel: &"{nvidiaName} x{n}",
      isGpu: true, supportsCudaPipeline: true, isTurbo: true, isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: c, workerBackends: w, workerWeights: wt, workerCaps: wc
    ))

  if ebNvencHevc in working:
    let c = prof.nvencHevcCaps
    let n = clamp(c.maxSessions, 2, 3)
    var w: seq[EncoderBackend] = @[]; var wt: seq[float] = @[]; var wc: seq[EncoderCaps] = @[]
    for _ in 0 ..< n: w.add(ebNvencHevc); wt.add(1.0); wc.add(c)
    result.add(EncoderDevice(
      backend: ebTurboNvencHevc,
      codecName: "turbo_nvenc_hevc",
      displayName: &"TURBO NVENC HEVC ({n}x GPU Sessions){formatCapBadges(c)}",
      deviceLabel: &"{nvidiaName} x{n}",
      isGpu: true, supportsCudaPipeline: true, isTurbo: true, isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: c, workerBackends: w, workerWeights: wt, workerCaps: wc
    ))

  # 5. AUTO MAX SPEED (All-Hardware Heterogeneous Blast)
  var autoBackends: seq[EncoderBackend] = @[]
  var autoWeights: seq[float] = @[]
  var autoCaps: seq[EncoderCaps] = @[]
  var autoNames: seq[string] = @[]

  let primaryFps = max(prof.nvencFps, max(prof.qsvFps, max(prof.amfFps, max(prof.vtFps, max(prof.vaapiFps, prof.cpuFps)))))
  let minIncludeFps = primaryFps * 0.20

  if ebNvencH264 in working:
    let n = if detectNvencEngineCount(nvidiaName) >= 2 and ("4080" in nvidiaName.toUpperAscii() or "4090" in nvidiaName.toUpperAscii() or "50" in nvidiaName): 2 else: 1
    let w = max(10.0, prof.nvencFps * (if n > 1: 0.85 else: 1.0))
    for _ in 0 ..< n:
      autoBackends.add(ebNvencH264); autoWeights.add(w); autoCaps.add(prof.nvencH264Caps)
    autoNames.add(if n > 1: nvidiaName & " x" & $n else: nvidiaName)

  if ebQsvH264 in working and prof.qsvFps >= minIncludeFps:
    autoBackends.add(ebQsvH264); autoWeights.add(prof.qsvFps); autoCaps.add(EncoderCaps(maxSessions: 1))
    autoNames.add("Intel QSV")
  if ebAmfH264 in working and prof.amfFps >= minIncludeFps:
    autoBackends.add(ebAmfH264); autoWeights.add(prof.amfFps); autoCaps.add(EncoderCaps(maxSessions: 1))
    autoNames.add("AMD AMF")
  if ebVaapiH264 in working and prof.vaapiFps >= minIncludeFps:
    autoBackends.add(ebVaapiH264); autoWeights.add(prof.vaapiFps); autoCaps.add(EncoderCaps(maxSessions: 1))
    autoNames.add("VA-API")
  if ebCpuX264 in working and prof.cpuFps >= minIncludeFps:
    autoBackends.add(ebCpuX264); autoWeights.add(prof.cpuFps); autoCaps.add(EncoderCaps(maxSessions: 1))
    autoNames.add(&"CPU {countProcessors()}T")

  if autoBackends.len >= 2:
    result.add(EncoderDevice(
      backend: ebAutoMax,
      codecName: "auto_max",
      displayName: "AUTO MAX SPEED (All Hardware H.264 Blast)",
      deviceLabel: autoNames.join(" + "),
      isGpu: true,
      supportsCudaPipeline: ebNvencH264 in autoBackends,
      isTurbo: true,
      isHomogeneous: false,
      amdAdapterIdx: adapters.amdIdx,
      vaapiDevice: adapters.vaapiDevice,
      caps: autoCaps[0],
      workerBackends: autoBackends,
      workerWeights: autoWeights,
      workerCaps: autoCaps
    ))

  if ebNvencH264 in working:
    let c = prof.nvencH264Caps
    result.add(EncoderDevice(
      backend: ebTurboNvenc,
      codecName: "turbo_nvenc",
      displayName: "TURBO NVENC H.264 (2x GPU Sessions)",
      deviceLabel: &"{nvidiaName} x2",
      isGpu: true, supportsCudaPipeline: true, isTurbo: true, isHomogeneous: true,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: c, workerBackends: @[ebNvencH264, ebNvencH264],
      workerWeights: @[1.0, 1.0], workerCaps: @[c, c]
    ))

  if av1Gpus.len >= 2:
    var names: seq[string] = @[]; var wts: seq[float] = @[]; var cps: seq[EncoderCaps] = @[]
    for b in av1Gpus:
      names.add($b)
      let w = case b
        of ebNvencAv1: max(10.0, prof.nvencAv1Fps)
        of ebQsvAv1:   max(10.0, prof.qsvFps)
        of ebAmfAv1:   max(10.0, prof.amfFps)
        of ebVaapiAv1: max(10.0, prof.vaapiFps)
        else: 10.0
      wts.add(w); cps.add(capsForBackend(prof, b))
    result.add(EncoderDevice(
      backend: ebTurboAv1Gpu, codecName: "turbo_av1_gpu",
      displayName: "TURBO Parallel AV1 (All GPUs)", deviceLabel: names.join(" + "),
      isGpu: true, supportsCudaPipeline: ebNvencAv1 in av1Gpus, isTurbo: true, isHomogeneous: false,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: cps[0], workerBackends: av1Gpus, workerWeights: wts, workerCaps: cps
    ))

  if hevcGpus.len >= 2:
    var names: seq[string] = @[]; var wts: seq[float] = @[]; var cps: seq[EncoderCaps] = @[]
    for b in hevcGpus:
      names.add($b)
      let w = case b
        of ebNvencHevc: max(10.0, prof.nvencHevcFps)
        of ebQsvHevc:   max(10.0, prof.qsvFps)
        of ebAmfHevc:   max(10.0, prof.amfFps)
        of ebVaapiHevc: max(10.0, prof.vaapiFps)
        of ebVtHevc:    max(10.0, prof.vtFps)
        else: 10.0
      wts.add(w); cps.add(capsForBackend(prof, b))
    result.add(EncoderDevice(
      backend: ebTurboHevcGpu, codecName: "turbo_hevc_gpu",
      displayName: "TURBO Parallel HEVC (All GPUs)", deviceLabel: names.join(" + "),
      isGpu: true, supportsCudaPipeline: ebNvencHevc in hevcGpus, isTurbo: true, isHomogeneous: false,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: cps[0], workerBackends: hevcGpus, workerWeights: wts, workerCaps: cps
    ))

  if h264Gpus.len >= 2:
    var names: seq[string] = @[]; var wts: seq[float] = @[]; var cps: seq[EncoderCaps] = @[]
    for b in h264Gpus:
      names.add($b)
      let w = case b
        of ebNvencH264: max(10.0, prof.nvencFps)
        of ebQsvH264:   max(10.0, prof.qsvFps)
        of ebAmfH264:   max(10.0, prof.amfFps)
        of ebVaapiH264: max(10.0, prof.vaapiFps)
        of ebVtH264:    max(10.0, prof.vtFps)
        else: 10.0
      wts.add(w); cps.add(capsForBackend(prof, b))
    result.add(EncoderDevice(
      backend: ebTurboGpu, codecName: "turbo_gpu",
      displayName: "TURBO Parallel H.264 (All GPUs)", deviceLabel: names.join(" + "),
      isGpu: true, supportsCudaPipeline: ebNvencH264 in h264Gpus, isTurbo: true, isHomogeneous: false,
      amdAdapterIdx: adapters.amdIdx, vaapiDevice: adapters.vaapiDevice,
      caps: cps[0], workerBackends: h264Gpus, workerWeights: wts, workerCaps: cps
    ))

  for s in singles:
    result.add(s)

proc findEncoderByBackend*(encoders: seq[EncoderDevice], target: EncoderBackend): int =
  for i, e in encoders:
    if e.backend == target:
      return i
  return 0

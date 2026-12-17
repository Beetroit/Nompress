import std/[os, osproc, streams, strutils]
import types

proc queryNvidiaGpuName(): string =
  try:
    let (output, code) = execCmdEx("nvidia-smi -L", options = {poUsePath, poStdErrToStdOut})
    if code == 0:
      for line in output.splitLines():
        let trimmed = line.strip()
        if trimmed.startsWith("GPU "):
          # Format: "GPU 0: NVIDIA GeForce RTX 3060 Laptop GPU (UUID: ...)"
          let colonIdx = trimmed.find(':')
          if colonIdx >= 0:
            var name = trimmed[colonIdx + 1 .. ^1].strip()
            let uuidIdx = name.find("(UUID:")
            if uuidIdx > 0:
              name = name[0 ..< uuidIdx].strip()
            return name
  except OSError:
    discard
  return "NVIDIA GPU"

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

proc testEncoderWorks(ffmpegPath, codec: string): bool =
  let (_, code) = runAndCapture(ffmpegPath, @[
    "-nostdin",
    "-hide_banner",
    "-loglevel", "error",
    "-f", "lavfi",
    "-i", "color=c=black:s=256x256:d=0.05",
    "-frames:v", "1",
    "-c:v", codec,
    "-f", "null",
    "-"
  ])
  return code == 0

proc detectEncoders*(ffmpegPath: string): seq[EncoderDevice] =
  let dbg = getEnv("VIDTOOL_DEBUG") == "1"
  if dbg: stderr.writeLine("[debug] detectEncoders: querying -encoders"); stderr.flushFile()
  let (availableInFfmpeg, encCode) = runAndCapture(ffmpegPath, @["-nostdin", "-hide_banner", "-encoders"])
  if encCode != 0:
    return @[]

  if dbg: stderr.writeLine("[debug] detectEncoders: querying nvidia-smi"); stderr.flushFile()
  let nvidiaName = queryNvidiaGpuName()
  if dbg: stderr.writeLine("[debug] detectEncoders: nvidiaName=", nvidiaName); stderr.flushFile()

  let candidates = [
    (ebNvencH264, "h264_nvenc", "NVIDIA NVENC H.264 (Fastest, Best Compatibility)", nvidiaName, true, true),
    (ebNvencHevc, "hevc_nvenc", "NVIDIA NVENC HEVC/H.265 (Smaller Files)", nvidiaName, true, true),
    (ebQsvH264,   "h264_qsv",   "Intel QuickSync H.264", "Intel iGPU", true, false),
    (ebQsvHevc,   "hevc_qsv",   "Intel QuickSync HEVC", "Intel iGPU", true, false),
    (ebAmfH264,   "h264_amf",   "AMD AMF H.264", "AMD GPU", true, false),
    (ebAmfHevc,   "hevc_amf",   "AMD AMF HEVC", "AMD GPU", true, false),
    (ebCpuX264,   "libx264",    "CPU x264 (Software)", "CPU", false, false),
    (ebCpuX265,   "libx265",    "CPU x265 (Software, Slow)", "CPU", false, false),
  ]

  for (backend, codec, label, devLabel, isGpu, isCuda) in candidates:
    if codec in availableInFfmpeg:
      if dbg: stderr.writeLine("[debug] testing codec: ", codec); stderr.flushFile()
      if testEncoderWorks(ffmpegPath, codec):
        if dbg: stderr.writeLine("[debug] codec OK: ", codec); stderr.flushFile()
        result.add(EncoderDevice(
          backend: backend,
          codecName: codec,
          displayName: label,
          deviceLabel: devLabel,
          isGpu: isGpu,
          supportsCudaPipeline: isCuda
        ))

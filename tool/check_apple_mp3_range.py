#!/usr/bin/env python3
"""Offline validation of Apple MP3 stream metadata against independent files."""
import argparse
import json
import math
import subprocess
import tempfile
import wave
from array import array
from collections import Counter
from stream_audio_source import stream_audio_root
from pathlib import Path

from align_mimo_mp3 import ROOT, decode, prepare_capture, samples

FRAME = 576  # 本探针仅处理 24 kHz 单声道 MPEG-2 Layer III。
HEADER = 192
WRITES = ("65536", "1", "225,65536", "1,7,31,193,521")


def stream_range(report, byte_count, pcm_count):
    """仅在已知为单个完整文件、收到 EOF 后调用。None 表示原样保留。"""
    first = report.get("first", {})
    end = report.get("end", {})
    table = end.get("table", {})
    sizes = report.get("sizes", [])
    fields = [end.get("bytes"), end.get("count"), table.get("valid"),
              table.get("leading"), table.get("trailing")]
    if not all(type(v) is int and v > 0 for v in fields):
        return None
    audio_bytes, packets, valid, leading, trailing = fields
    if first != end or end.get("leading") != 0 or end.get("trailing") != 0:
        return None
    if not report.get("contiguous") or byte_count - audio_bytes != HEADER:
        return None
    start = report.get("firstByte")
    if start != end.get("offset") or start not in (0, HEADER):
        return None
    if not sizes or not all(type(n) is int and n > 0 for n in sizes):
        return None
    # 有些文件的系统流解析器会把头包也交给转换器，文件帧表不包含它。
    prefix = int(start == 0)
    if prefix and sizes[0] != HEADER:
        return None
    if sum(sizes[prefix:]) != audio_bytes or len(sizes) != packets + prefix:
        return None
    if report.get("packets") != len(sizes) or pcm_count != len(sizes) * FRAME:
        return None
    if report.get("frames") != pcm_count or leading + valid + trailing != packets * FRAME:
        return None
    return slice(prefix * FRAME + leading, pcm_count - trailing)


def controls(root):
    # 非周期扫频，两端刻意保留静音，避免把静音检测误当成编码延迟。
    known = {}
    wav = root / "input.wav"
    for n in (3840, 7680, 9912, 11520):
        source = array("h", (
            0 if i < 103 or i >= n - 137 else
            round(12000 * math.sin(2 * math.pi * (260 * i + 1200 * i * i / n) / 24000))
            for i in range(n)
        ))
        with wave.open(str(wav), "wb") as out:
            out.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
            out.writeframes(source.tobytes())
        for mode, flags in (("cbr", ["-b", "64"]), ("vbr", ["-V", "4"])):
            path = root / f"{mode}-{n}.mp3"
            subprocess.run(["lame", "--silent", "--resample", "24", *flags, wav, path],
                           check=True)
            known[path] = source
    untagged = root / "untagged.mp3"
    subprocess.run(["lame", "--silent", "--resample", "24", "-b", "64", "-t", wav, untagged],
                   check=True)
    # 沿用上轮 9912 点对照，区分独立 LAME 和 FFmpeg 封装的文件。
    tone = "sine=frequency=741:sample_rate=24000:duration=0.413"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", tone, wav],
                   check=True)
    with wave.open(str(wav), "rb") as src:
        source = samples(src.readframes(src.getnframes()))
    vbr = root / "tone-lame.mp3"
    subprocess.run(["lame", "--silent", "--resample", "24", "-V", "4", wav, vbr],
                   check=True)
    known[vbr] = source
    rejected = [untagged]
    for mode, flags in (("cbr", ["-b:a", "64k"]), ("vbr", ["-q:a", "4"])):
        path = root / f"tone-lavc-{mode}.mp3"
        subprocess.run(["ffmpeg", "-v", "error", "-i", wav, "-c:a", "libmp3lame",
                        *flags, "-id3v2_version", "0", path], check=True)
        rejected.append(path)
    return known, rejected


def verify_source(source, pcm):
    # 只在已算出的窗口上比较原始波形，不对齐后再作验收。
    if len(source) != len(pcm):
        raise ValueError("Incorrect source length")
    norm = math.sqrt(sum(x*x for x in source) * sum(x*x for x in pcm))
    score = sum(x*y for x, y in zip(source, pcm)) / norm if norm else 0
    if score < 0.99:
        raise ValueError(f"Source mismatch: {score}")
    return score


def check_short(root, exporter, observations):
    # 额外两份合法文件分别超过 PCM 和编码容量，均应与未裁剪的解码逐字节一致。
    expected = {}
    for path, (row, raw) in observations.items():
        window = stream_range(row, path.stat().st_size, len(raw))
        expected[path] = (window is not None, (raw[window] if window else raw).tobytes())
    for seconds in (1, 3):
        path = root / f"limit-{seconds}.mp3"
        wav = root / "limit.wav"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
                        f"sine=frequency=741:sample_rate=24000:duration={seconds}", wav], check=True)
        subprocess.run(["lame", "--silent", "-b", "64", wav, path], check=True)
        result = subprocess.run([exporter, "--metadata", path], capture_output=True,
                                check=True, timeout=60)
        output = path.with_suffix(".mp3.s16le")
        raw = output.read_bytes()
        output.unlink()
        size = path.stat().st_size
        if ((size > 16384) != (seconds == 3) or len(raw) <= 32768 or
                stream_range(json.loads(result.stdout), size, len(raw) // 2) is None):
            raise ValueError(f"Invalid capacity control: {path.name}")
        expected[path] = False, raw
    peaks = {}
    for writes in WRITES:
        result = subprocess.run([exporter, "--short", "--writes=" + writes, *expected],
                                stdout=subprocess.PIPE, text=True, check=True, timeout=60)
        lines = result.stdout.splitlines()
        if len(lines) != len(expected):
            raise ValueError(f"{writes}: incomplete short MP3 output")
        for path, line in zip(expected, lines):
            row = json.loads(line)
            trim, pcm = expected[path]
            output = path.with_suffix(".mp3.s16le")
            peak = row["peak"]
            if (row["name"] != path.name or row["trimmed"] != trim or
                    output.read_bytes() != pcm or not 0 <= peak <= 32768 or
                    (peak == 0) != (path.stat().st_size > 16384)):
                raise ValueError(f"{path.name} writes={writes}: short MP3 mismatch {row}")
            output.unlink()
            peaks[path.name] = max(peaks.get(path.name, 0), peak)
    first, second = list(observations)[1:3]
    result = subprocess.run([exporter, "--cancel-first", "--writes=1", first, second],
                            stdout=subprocess.PIPE, check=True, timeout=60)
    row = json.loads(result.stdout)
    if (first.with_suffix(".mp3.s16le").exists() or row["name"] != second.name or
            not row["trimmed"] or second.with_suffix(".mp3.s16le").read_bytes() != expected[second][1]):
        raise ValueError("Cancelled file leaked into the next decode")
    return dict(files=len(expected), trimmed=sum(trim for trim, _ in expected.values()),
                cancelRecovery=True,
                peakBytes=max(peaks.values()), limits={k: v for k, v in peaks.items()
                                                     if k.startswith("limit-")})


def evaluate(root, exporter, short=False):
    capture = prepare_capture(root)
    known, rejected = controls(root)
    truncated = root / "truncated.mp3"
    joined = root / "joined.mp3"
    # 用 FFprobe 定位最后一包，构造刚好少一整包的反例。
    last = decode(capture[1])[3][-1]
    truncated.write_bytes(capture[1].read_bytes()[:int(last["pos"])])
    joined.write_bytes(capture[1].read_bytes() + capture[5].read_bytes())
    rejected.extend([truncated, joined])
    paths = [*capture, *known, *rejected]
    # 在整块与不同分块下重复采集，参考解码只做一次。
    observations = {}
    for writes in WRITES:
        result = subprocess.run([exporter, "--metadata", "--writes=" + writes, *paths],
                                stdout=subprocess.PIPE, text=True, timeout=60)
        lines = result.stdout.splitlines()
        if result.returncode or len(lines) != len(paths):
            raise ValueError(f"{writes}: incomplete probe output: {len(lines)} of {len(paths)}")
        for path, line in zip(paths, lines):
            row = json.loads(line)
            if row["name"] != path.name:
                raise ValueError("Unexpected decoder order")
            output = path.with_suffix(".mp3.s16le")
            observation = row, samples(output.read_bytes())
            output.unlink()
            if observations.setdefault(path, observation) != observation:
                raise ValueError(f"{path.name}: metadata or samples changed with writes={writes}")
    rows = []
    offsets = Counter()
    scores = []
    total = 0
    max_error = 0
    for path, (row, raw) in observations.items():
        rows.append(row)
        window = stream_range(row, path.stat().st_size, len(raw))
        if (window is None) != (path in rejected):
            raise ValueError(f"Unexpected trim decision: {row}")
        if window is None:
            continue
        # 独立文件 API 和参考解码器仅用于验收，不参与区间选择。
        table = row["end"]["table"]
        expected = dict(table, offset=HEADER, count=row["end"]["count"], bytes=row["end"]["bytes"])
        if expected != row["file"]:
            raise ValueError(f"File and stream metadata disagree: {row}")
        pcm = raw[window]
        row["range"] = [window.start, window.stop]
        if path in known:
            row["sourceCorrelation"] = verify_source(known[path], pcm)
            scores.append(row["sourceCorrelation"])
        else:
            reference = decode(path)[0]
            if len(pcm) != len(reference):
                raise ValueError(f"{path.name}: reference length mismatch")
            error = max(abs(a - b) for a, b in zip(pcm, reference))
            if error > 1:
                raise ValueError(f"{path.name}: maximum sample error {error}")
            max_error = max(max_error, error)
            total += len(pcm)
            offsets[row["firstByte"]] += 1
    summary = dict(capture=len(capture), frames=total, firstBytes=dict(offsets),
                   maxError=max_error, known=len(known), minCorrelation=min(scores),
                   preserved=[p.name for p in rejected])
    if short:
        summary["prototype"] = check_short(root, exporter, observations)
    return dict(summary=summary, events=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exporter", type=Path, default=stream_audio_root() / 'build/validation/pcm_sequence/ExportMp3')
    parser.add_argument("--report", type=Path)
    parser.add_argument("--short", action="store_true", help="Compare bounded Swift output with raw PCM and verified ranges")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        result = evaluate(Path(tmp), args.exporter, args.short)
    if args.report:
        with args.report.open("x") as out:
            json.dump(result, out, indent=2)
    print(json.dumps(result["summary"], indent=2))


if __name__ == "__main__":
    main()

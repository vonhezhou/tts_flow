#!/usr/bin/env python3
"""Exercise file-level MP3 trimming hypotheses, never modify playback or fixtures."""
import argparse
import json
import math
import subprocess
import tempfile
from stream_audio_source import stream_audio_root
from pathlib import Path

from align_mimo_mp3 import ROOT, decode, prepare_capture, samples

# AppleStreamParser 非 EOF 时保留 32 字节，单次最多提交 512 字节。
WRITES = ["65536", "1", "17", "64", "389", "1,7,31,193,521"]
WRITES += [f"{n},65536" for n in (191, 192, 193, 223, 224, 225, 543, 544, 545)]


def candidate(pcm, first, sizes, skip, discard, packets):
    """仅用于这类独立文件。529 是上轮实测的解码器相对偏移，不是通用裁剪量。"""
    if not packets or skip < 529 or discard <= 0:
        raise ValueError("Missing or incompatible trim metadata")
    expected = [int(p["size"]) for p in packets]
    offset = int(packets[0]["pos"])
    if offset != 192:
        raise ValueError("Unverified metadata layout")
    if first == offset and sizes == expected:
        extra = 0
    elif first == 0 and sizes == [offset, *expected]:
        extra = 576
    else:
        raise ValueError("Unexpected packet boundaries")
    if len(pcm) != len(sizes) * 576:
        raise ValueError("Unexpected native frame count")
    start = extra + skip - 529
    end = len(pcm) - discard - 529
    if start >= end:
        raise ValueError("Invalid trim range")
    return pcm[start:end]


def run(exporter, paths, references, writes, baseline):
    result = subprocess.run([exporter, "--writes=" + writes, *paths],
                            stdout=subprocess.PIPE, text=True, timeout=60)
    if result.returncode:
        raise RuntimeError(f"Native export failed for {writes}: {result.returncode}")
    lines = result.stdout.splitlines()
    if len(lines) != len(paths):
        raise ValueError("Missing decoder observations")
    starts = {}
    max_error = 0
    for i, (path, line) in enumerate(zip(paths, lines)):
        index, first, sizes = line.split()
        if int(index) != i:
            raise ValueError("Unexpected decoder order")
        first = int(first)
        sizes = list(map(int, sizes.split(",")))
        pcm_path = path.with_suffix(".mp3.s16le")
        pcm = samples(pcm_path.read_bytes())
        pcm_path.unlink()
        ref, skip, discard, packets = references[i]
        try:
            trimmed = candidate(pcm, first, sizes, skip, discard, packets)
        except ValueError as exc:
            raise ValueError(f"{writes} {path.name}: {exc}") from exc
        if len(trimmed) != len(ref):
            raise ValueError(f"{writes} {path.name}: reference duration mismatch")
        error = max(abs(a - b) for a, b in zip(trimmed, ref))
        if error > 1:
            raise ValueError(f"{writes} {path.name}: max sample error {error}")
        max_error = max(max_error, error)
        starts.setdefault(first, []).append(path.stem)
        original, raw, expected = baseline.setdefault(i, (first, pcm, trimmed))
        if raw != pcm or first != original:
            raise ValueError(f"{writes} {path.name}: native output depends on write boundaries")
        if trimmed != expected:
            raise ValueError(f"{writes} {path.name}: PCM differs from whole-file trimming")
    return dict(writes=writes, starts=starts, max_error=max_error)


def matrix(exporter, paths, references):
    baseline = {}
    rows = []
    for writes in WRITES:
        row = run(exporter, paths, references, writes, baseline)
        counts = {k: len(v) for k, v in row["starts"].items()}
        print(f"{writes:20} offsets={counts} max_error={row['max_error']}",
              flush=True)
        rows.append(row)
    return rows


def source_position(source, reference):
    # 有损编码后按整段相关度估算位置。只作独立诊断，不参与候选裁剪。
    n = len(source)
    if len(reference) < n:
        raise ValueError("Shorter than the known source")
    energy = sum(x * x for x in source)
    best, offset = -1, 0
    for start in range(len(reference) - n + 1):
        window = reference[start:start + n]
        norm = math.sqrt(energy * sum(x * x for x in window))
        score = sum(x * y for x, y in zip(source, window)) / norm if norm else 0
        if score > best:
            best, offset = score, start
    if best < 0.99:
        raise ValueError(f"Cannot locate source: {best}")
    return offset, best


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exporter", type=Path, default=stream_audio_root() / 'build/validation/pcm_sequence/ExportMp3')
    parser.add_argument("--report", type=Path, help="New JSON file with event groups per split")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        paths = prepare_capture(root)
        print("MiMo capture")
        capture = matrix(args.exporter, paths, [decode(p) for p in paths])
        # 已知源长度的独立对照，避免只与同一份解码参考比较。
        tone = "sine=frequency=741:sample_rate=24000:duration=0.413"
        source = samples(subprocess.check_output([
            "ffmpeg", "-v", "error", "-f", "lavfi", "-i", tone, "-f", "s16le", "-",
        ]))
        controls = []
        for mode, options in [("cbr", ["-b:a", "64k"]), ("vbr", ["-q:a", "4"])]:
            path = root / f"{mode}.mp3"
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                            tone,
                            "-c:a", "libmp3lame", *options, "-id3v2_version", "0", path],
                           check=True)
            controls.append(path)
        references = [decode(p) for p in controls]
        checks = {}
        for path, (ref, skip, discard, _) in zip(controls, references):
            offset, similarity = source_position(source, ref)
            checks[path.stem] = dict(source=len(source), reference=len(ref), skip=skip,
                                     discard=discard, offset=offset, similarity=similarity)
        print("Synthetic controls", checks)
        control = matrix(args.exporter, controls, references)
    if args.report:
        with args.report.open("x") as out:
            json.dump(dict(capture=capture, control=control, source=checks), out, indent=2)


if __name__ == "__main__":
    main()

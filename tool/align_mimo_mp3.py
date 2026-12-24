#!/usr/bin/env python3
"""Compare the archived MiMo capture with stream_audio's macOS decode-only output."""
import argparse
import hashlib
import json
import math
import sys
from array import array
import subprocess
import tempfile
from collections import Counter
from stream_audio_source import stream_audio_root
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "apps/tts_flow_flutter_example/assets/fixtures/mimo_mp3/long_continuous"


def samples(raw):
    result = array("h", raw)
    if sys.byteorder != "little":
        result.byteswap()
    return result


def align(reference, pcm):
    """先找峰值候选，再逐点核对完整窗口。只允许 s16le 舍入误差。"""
    n = len(reference)
    if not n or len(pcm) < n or not any(reference):
        raise ValueError("Missing audio or silent reference")
    anchor = max(range(n), key=lambda i: abs(reference[i]))
    match = None
    for start in range(len(pcm) - n + 1):
        if abs(pcm[start + anchor] - reference[anchor]) > 1:
            continue
        if any(abs(x - pcm[start + i]) > 1 for i, x in enumerate(reference)):
            continue
        if match is not None:
            raise ValueError("Ambiguous waveform match")
        match = start
    if match is None:
        raise ValueError("No full waveform match within one LSB")
    window = pcm[match:match + n]
    magnitude = math.sqrt(sum(x*x for x in reference) * sum(y*y for y in window))
    score = sum(x*y for x, y in zip(reference, window)) / magnitude if magnitude else 0
    if score < 0.999:
        raise ValueError(f"Low waveform correlation: {score:.8f}")
    return match, score, max(abs(x-y) for x, y in zip(reference, window))


def decode(path):
    info = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-show_streams", "-show_packets", "-show_entries",
        "stream=sample_rate,channels:packet=pos,size:packet_side_data=skip_samples,discard_padding",
        "-of", "json", path,
    ]))
    stream, = info["streams"]
    if (int(stream["sample_rate"]), stream["channels"]) != (24000, 1):
        raise ValueError(f"Unexpected format in {path.name}")
    side = [s for p in info["packets"] for s in p.get("side_data_list", [])]
    skip = sum(s.get("skip_samples", 0) for s in side)
    discard = sum(s.get("discard_padding", 0) for s in side)
    raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, "-f", "s16le", "-"])
    return samples(raw), skip, discard, info["packets"]


def stats(parts):
    total = sum(map(len, parts))
    return dict(samples=total, seconds=total / 24000,
                nonzero=sum(bool(x) for part in parts for x in part),
                peak=max((abs(x) for part in parts for x in part), default=0))


def compare(paths, joined, packets):
    continuous = samples(joined.with_suffix(".mp3.s16le").read_bytes())
    cursor = 0
    heads, tails, gaps = [], [], []
    rows = []
    for i, path in enumerate(paths):
        ref, skip, discard, ff = decode(path)
        first, count = packets[i]
        pcm = samples(path.with_suffix(".mp3.s16le").read_bytes())
        try:
            head, score, error = align(ref, pcm)
            # 从上一个匹配末尾单向查找，限制搜索范围，避免匹配到后续重复语音。
            gap, joined_score, joined_error = align(ref, continuous[cursor:cursor + len(ref) + 4096])
        except ValueError as exc:
            raise ValueError(f"{path.name}: {exc}") from exc
        # 该样本为 24 kHz MPEG-2 Layer III，每包 576 个采样点。
        if len(pcm) != count * 576 or len(ref) + skip + discard != len(ff) * 576:
            raise ValueError(f"{path.name}: packet durations do not account for PCM")
        heads.append(pcm[:head])
        tails.append(pcm[head + len(ref):])
        gaps.append(continuous[cursor:cursor + gap])
        cursor += gap + len(ref)
        rows.append(dict(event=path.stem, reference=len(ref), native=len(pcm),
                         skip=skip, discard=discard, head=head, tail=len(tails[-1]),
                         native_first=first, ff_first=int(ff[0]["pos"]),
                         native_packets=count, ff_packets=len(ff),
                         correlation=score, max_error=error, joined_gap=gap,
                         joined_correlation=joined_score, joined_max_error=joined_error))
    gaps.append(continuous[cursor:])
    counts = Counter((r["head"], r["tail"], r["skip"], r["discard"], r["native_first"],
                      r["ff_first"], r["native_packets"] - r["ff_packets"]) for r in rows)
    return dict(events=len(rows), reference=sum(r["reference"] for r in rows),
                native=sum(r["native"] for r in rows), joined=len(continuous),
                metadata_trim=sum(r["skip"] + r["discard"] for r in rows),
                extra_packet_samples=sum((r["native_packets"] - r["ff_packets"]) * 576
                                         for r in rows),
                heads=stats(heads), tails=stats(tails), joined_unmatched=stats(gaps),
                min_correlation=min(r["correlation"] for r in rows),
                max_error=max(r["max_error"] for r in rows),
                min_joined_correlation=min(r["joined_correlation"] for r in rows),
                max_joined_error=max(r["joined_max_error"] for r in rows),
                groups=[dict(head=h, tail=t, skip=s, discard=d, count=n,
                             native_first=a, ff_first=b, extra_packets=k)
                        for (h, t, s, d, a, b, k), n in counts.items()], segments=rows)


def prepare_capture(directory):
    manifest = json.loads((FIXTURE / "manifest.json").read_text())
    paths = []
    digest = hashlib.sha256()
    for i, chunk in enumerate(manifest["chunks"]):
        path = directory / f"{i:03}.mp3"
        data = (FIXTURE / chunk["file"]).read_bytes()
        digest.update(data)
        path.write_bytes(data)
        paths.append(path)
    if digest.hexdigest() != manifest["provenance"]["audioSha256"]:
        raise ValueError("Capture digest mismatch")
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exporter", type=Path, default=stream_audio_root() / 'build/validation/pcm_sequence/ExportMp3')
    parser.add_argument("--report", type=Path, help="New JSON file with per-event measurements")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        paths = prepare_capture(Path(tmp))
        joined = Path(tmp) / "joined.mp3"
        joined.write_bytes(b"".join(path.read_bytes() for path in paths))
        lines = subprocess.check_output([args.exporter, *paths, joined], timeout=60, text=True)
        packets = {}
        for line in lines.splitlines():
            index, first, count = map(int, line.split())
            packets[index] = first, count
        result = compare(paths, joined, packets)
    if args.report:
        with args.report.open("x") as out:
            json.dump(result, out, indent=2)
    del result["segments"]
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()

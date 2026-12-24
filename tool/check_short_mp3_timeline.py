#!/usr/bin/env python3
"""按采集时间线与合成短段突发回放，检查 macOS 共享输出。"""
import argparse
import json
import math
import subprocess
import tempfile
import wave
from array import array
from stream_audio_source import stream_audio_root
from pathlib import Path

from align_mimo_mp3 import FIXTURE, ROOT, prepare_capture

EXPORTER = stream_audio_root() / 'build/validation/pcm_sequence/ExportMp3'
LIMIT = 16 * 1024


def short_burst(root):
    paths = []
    for i in range(48):
        wav = root / "short.wav"
        path = root / f"burst-{i}.mp3"
        # 每段 80 ms，频率不同，保持首尾有信号以暴露间隙或误拼。
        pcm = array("h", (round(8000 * math.cos(2 * math.pi * (320 + i * 13) * n / 24000))
                          for n in range(1920)))
        with wave.open(str(wav), "wb") as out:
            out.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
            out.writeframes(pcm.tobytes())
        subprocess.run(["lame", "--silent", "-b", "64", wav, path], check=True)
        paths.append(path)
    return paths


def check_cancel(paths):
    # 首段大于输出容量。保持暂停，让编码上游和原生写入同时阻塞。
    used = 0
    for count, path in enumerate(paths):
        if used + path.stat().st_size > LIMIT:
            break
        used += path.stat().st_size
    else:
        raise ValueError("Cancellation control cannot fill the queue")
    flag = "--timeline=" + ",".join("0" for _ in paths)
    result = subprocess.run([EXPORTER, "--cancel-backlog", flag, *paths],
                            stdout=subprocess.PIPE, text=True, check=True, timeout=10)
    expected = f"PASS cancel reads={count} peak={used} remaining=0"
    if expected not in result.stdout.splitlines():
        raise ValueError(f"Cancellation mismatch: {result.stdout}")
    print(expected, flush=True)


def replay(paths, offsets, frames, burst=False, bounded=False):
    if len(paths) != len(offsets) or offsets[0] != 0 or offsets != sorted(offsets):
        raise ValueError("Invalid arrival timeline")
    options = ["--bounded"] if bounded else []
    flag = "--timeline=" + ",".join(map(str, offsets))
    result = subprocess.run(["/usr/bin/time", "-l", EXPORTER, *options, flag, *paths],
                            capture_output=True, text=True,
                            timeout=offsets[-1] / 1000 + frames / 24000 + 15)
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    stats, = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    rss, = [int(line.split()[0]) for line in result.stderr.splitlines()
            if "maximum resident set size" in line]
    stats["processPeakRssBytes"] = rss
    if (stats["marks"] != len(paths) or stats["frames"] != frames or
            f"PASS player node: {frames} exact samples," not in result.stdout or
            not 0 < stats["boundaries"] <= 2 or not 0 < stats["stageBytes"] <= 32768 or
            not 0 < stats["bufferedFrames"] <= 4800 or stats["waitingFiles"] < 2 or
            (burst and (stats["boundaries"] != 2 or not stats["boundaryWaits"]))):
        raise ValueError(f"Unexpected playback: {stats}")
    if bounded and (not 0 < stats["waitingBytes"] <= stats["encodedPeak"] <= LIMIT or
                    stats["reads"] != len(paths) or not stats["pauses"] or
                    stats["pauses"] != stats["resumes"]):
        raise ValueError(f"Unexpected encoded backpressure: {stats}")
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bounded", action="store_true", help="按 16 KiB 预算实际读取编码载荷")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        capture = prepare_capture(root)
        if args.bounded:
            check_cancel(capture[1:13])
        paths = short_burst(root)
        print("burst", replay(paths, [i * 12 for i in range(len(paths))],
                              1920 * len(paths), burst=True, bounded=args.bounded), flush=True)
        events = json.loads((FIXTURE / "manifest.json").read_text())["chunks"]
        print("capture", replay(capture, [e["arrivalOffsetMs"] for e in events],
                                1052160, bounded=args.bounded))


if __name__ == "__main__":
    main()

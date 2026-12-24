#!/usr/bin/env python3
"""在 macOS 播放本地独立短文件，核对交付顺序和节点回采。"""
import json
import subprocess
import tempfile
from stream_audio_source import stream_audio_root
from pathlib import Path
from statistics import median

from align_mimo_mp3 import ROOT, prepare_capture


def measure(exporter, paths, mode):
    result = subprocess.run([exporter, mode, *paths], stdout=subprocess.PIPE,
                            text=True, check=True, timeout=15)
    rows = []
    for line in result.stdout.splitlines():
        if not line.startswith("file="):
            continue
        row = {key: float(value) for key, value in
               (field.split("=") for field in line.split())}
        if not (0 <= row["rawMs"] <= row["submitMs"] and
                0 <= row["eofMs"] <= row["submitMs"] and row["ackWaitMs"] >= 0):
            raise ValueError(f"{mode}: invalid timing {row}")
        rows.append(row)
    cancelled = int(mode == "--cancel-delivery")
    if [row["file"] for row in rows] != list(range(cancelled, len(paths))):
        raise ValueError(f"{mode}: unexpected handoff order\n{result.stdout}")
    frames = len(rows) * 7680  # 固定夹具 001–008 每份有效 320 ms。
    if f"PASS player node: {frames} exact samples," not in result.stdout:
        raise ValueError(f"{mode}: incomplete capture\n{result.stdout}")
    before_eof = sum(row["rawMs"] < row["eofMs"] for row in rows)
    if mode == "--hold-eof" and not before_eof:
        raise ValueError("Delayed EOF did not exercise pre-EOF PCM staging")
    return dict(frames=frames, rawBeforeEof=before_eof,
                medianMs={key: round(median(row[key] for row in rows), 2)
                          for key in ("rawMs", "eofMs", "submitMs", "ackWaitMs")})


def main():
    exporter = stream_audio_root() / 'build/validation/pcm_sequence/ExportMp3'
    with tempfile.TemporaryDirectory() as tmp:
        paths = prepare_capture(Path(tmp))[1:9]
        results = {mode: measure(exporter, paths, mode)
                   for mode in ("--series", "--hold-eof", "--cancel-delivery")}
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()

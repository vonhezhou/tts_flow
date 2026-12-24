"""Run the offline Flutter suite and archive device measurements."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "apps/tts_flow_flutter_example"
CASES = {"12ms", "24ms", "30ms", "60ms", "300ms", "mixed", "cancel"}
READER = {
    "READER_CONTROLS": {"actions", "requests", "failures"},
    "READER_RECOVERY": {"actionsMs", "durationsUs", "sends", "errors"},
    "READER_NAV": {"opened", "sends", "offset"},
    "READER_LONG": {"peak", "completed", "highlights", "pending", "errors"},
}
PCM = {"completed", "peaks", "elapsedUs", "firstPlayingUs", "startup",
       "boundary", "rebuffer", "rssBytes"}


def device_info(devices, device_id, allow_simulator):
    for device in devices:
        if device["id"] != device_id:
            continue
        platform = device["targetPlatform"]
        if not device["isSupported"] or not (
            platform == "ios" or platform.startswith("android-")
        ):
            raise ValueError("需要受支持的 Android 或 iOS 设备")
        if device["emulator"] and not allow_simulator:
            raise ValueError("设备是模拟器，预演需显式传入 --allow-simulator")
        return {k: device[k] for k in ("name", "targetPlatform", "sdk", "emulator")}
    raise ValueError("设备 ID 未匹配，请核对 flutter devices 和 flutter config --list")


def collect(lines):
    samples = {}
    errors = []
    review = []
    for line in lines:
        # 示例页沿用已有的键值日志格式。
        app = re.search(r"\b(APP_REPLAY|APP_READER) (.*)", line)
        if app:
            tag, values = app.groups()
            data = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", values)}
            count = "mp3Bytes" if tag == "APP_REPLAY" else "sentences"
            if tag in samples or not {"elapsedMs", count} <= data.keys():
                errors.append(f"{tag} 指标重复或不完整")
            samples[tag] = data
            continue
        match = re.search(r"\b(FLOW_ADAPTIVE|READER_[A-Z]+) (\{.*)", line)
        if not match:
            continue
        tag, payload = match.groups()
        try:
            row = json.loads(payload)
            key = row["case"] if tag == "FLOW_ADAPTIVE" else tag
            if tag == "FLOW_ADAPTIVE":
                required = {"released", "replay", "rssBytes"} if key == "cancel" else PCM
            else:
                required = READER[tag]
            if not isinstance(row, dict) or not required <= row.keys():
                raise ValueError("missing fields")
            if key in samples:
                errors.append(f"重复记录 {key}")
            samples[key] = row
            if tag == "FLOW_ADAPTIVE" and key != "cancel":
                if row["boundary"] or row["rebuffer"]:
                    review.append(f"{key} 出现边界或段内缓冲快照")
                if row["firstPlayingUs"] is None:
                    review.append(f"{key} 未观察到起播状态")
        except (ValueError, KeyError, TypeError):
            errors.append(f"{tag} 指标不完整")
    missing = sorted((CASES | READER.keys() | {"APP_REPLAY", "APP_READER"}) - samples.keys())
    if missing:
        errors.append(f"缺少指标 {missing}")
    return samples, errors, review


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", help="flutter devices 列出的完整设备 ID")
    parser.add_argument("--allow-simulator", action="store_true")
    args = parser.parse_args()
    devices = subprocess.check_output(["flutter", "devices", "--machine"], cwd=ROOT)
    try:
        device = device_info(json.loads(devices), args.device, args.allow_simulator)
    except ValueError as error:
        parser.error(str(error))
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    folder = ROOT / "build/mobile-acceptance" / stamp
    folder.mkdir(parents=True)
    print(f"输出目录 {folder}", flush=True)
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True)
    flutter = json.loads(subprocess.check_output(["flutter", "--version", "--machine"]))
    command = ["flutter", "test", "-d", args.device, "-r", "expanded",
               "integration_test/mobile_acceptance.dart"]
    log = folder / "flutter.log"
    with log.open("w", encoding="utf-8", buffering=1) as out, subprocess.Popen(
        command, cwd=APP, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding="utf-8", errors="replace",
    ) as process:
        for line in process.stdout:
            print(line, end="", flush=True)
            out.write(line)
    with log.open(encoding="utf-8") as lines:
        samples, errors, review = collect(lines)
    if process.returncode:
        errors.append(f"Flutter 退出码 {process.returncode}")
    status = "failed" if errors else "review" if review else "passed"
    report = {
        "utc": stamp, "commit": commit.strip(), "device": device,
        "flutter": flutter["frameworkVersion"], "mode": "debug-offline",
        "status": status, "errors": errors, "review": review, "samples": samples,
    }
    (folder / "report.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(status, *errors, *review, folder, sep="\n")
    return 1 if errors else 2 if review else 0


if __name__ == "__main__":
    sys.exit(main())

"""给 iOS 模拟器 Flutter 混合长播日志配对宿主物理占用，或离线复核。"""
import argparse
import json
from pathlib import Path
from statistics import median
import subprocess
import sys


def capture(lines, probe):
    for line in lines:
        print(line, end='', flush=True)
        if line.startswith('FLOW_SAMPLE '):
            event = json.loads(line.split(' ', 1)[1])
            value = subprocess.run([probe, str(int(event['pid']))], capture_output=True, text=True)
            # 进程消失时保留失败位置，继续收集 Flutter 的退出信息。
            print('FOOTPRINT', event['completed'], value.stdout.strip() or 'unavailable', flush=True)


def report(lines, total):
    if total < 3 or total % 3:
        raise ValueError('Expected complete MP3/ADTS/Ogg cycles')
    samples = []
    passed = False
    for line in lines:
        if line.startswith('FLOW_SAMPLE '):
            samples.append(json.loads(line.split(' ', 1)[1]))
        elif line.startswith('FOOTPRINT '):
            _, count, value = line.split()
            if (not samples or samples[-1]['completed'] != int(count) or
                    'footprint' in samples[-1] or int(value) <= 0):
                raise ValueError('Unpaired resource sample')
            samples[-1]['footprint'] = int(value)
        elif 'All tests passed!' in line:
            passed = True
    if (not passed or [s['completed'] for s in samples] != list(range(20, total, 20)) + [total]
            or len({s['pid'] for s in samples}) != 1):
        raise ValueError('Missing playback results or mixed processes')
    previous = 0
    for s in samples:
        if (not s.get('footprint') or s['rssBytes'] <= 0 or s['elapsedMs'] <= previous or
                s['bufferingSnapshots'] or s['states'].get('completed') != s['completed']):
            raise ValueError(f"Invalid sample at request {s['completed']}")
        previous = s['elapsedMs']
    interval = 300 if total * 384 >= 3600000 else 60
    windows = []
    for start in range(0, total * 384 // 1000 - interval + 1, interval):
        group = [s for s in samples if start <= s['elapsedMs']/1000 < start+interval]
        windows.append(dict(startSeconds=start, samples=len(group),
                            medianFootprintBytes=median(s['footprint'] for s in group),
                            medianRssBytes=median(s['rssBytes'] for s in group)))
    return dict(final=samples[-1], samples=len(samples), windowSeconds=interval, windows=windows,
                peakFootprintBytes=max(s['footprint'] for s in samples))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--probe', type=Path)
    source.add_argument('--log', type=Path)
    parser.add_argument('--requests', type=int)
    args = parser.parse_args()
    if args.probe:
        capture(sys.stdin, args.probe.resolve())
    elif args.requests is None:
        parser.error('--log requires --requests')
    else:
        print(json.dumps(report(args.log.read_text().splitlines(), args.requests), indent=2))

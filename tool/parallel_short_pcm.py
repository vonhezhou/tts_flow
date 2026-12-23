"""Linux 无界面短句双进程压力。各子进程使用独立的私有服务、录音和统计。"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def summarize(log):
    rows = [json.loads(line) for line in log.splitlines() if line.startswith('{')]
    samples = [r for r in rows if 'completed' in r]
    if ('All tests passed!' not in log or
            [s['completed'] for s in samples] != list(range(20, 2401, 20)) or
            any(b['elapsedMs'] <= a['elapsedMs'] for a, b in zip(samples, samples[1:]))):
        raise ValueError('Incomplete playback samples')
    timing, = [r for r in rows if 'startNs' in r]
    wave, = [r for r in rows if 'seams' in r]
    if wave['seams'] != 2399 or any(not 1 <= int(k) <= 2399 or v <= 0
                                    for k, v in wave['gapsAfter'].items()):
        raise ValueError('Invalid seam counts')
    if (timing['stopNs'] - timing['startNs'] < samples[-1]['elapsedMs'] * 1000000 or
            timing['userUs'] <= 0 or timing['systemUs'] < 0):
        raise ValueError('Invalid process timing')
    return dict(**timing, **wave, elapsedMs=samples[-1]['elapsedMs'],
                maxRssBytes=max(s['maxRssBytes'] for s in samples))


def overlap_ms(pair):
    # 播放计时完全包含在进程区间内。扣除两端未知的准备、清理时间。
    first, second = pair
    span = max(r['stopNs'] for r in pair) - min(r['startNs'] for r in pair)
    overlap = first['elapsedMs'] + second['elapsedMs'] - (span + 999999)//1000000
    if overlap <= 0:
        raise ValueError('Concurrent playback not established')
    return overlap


def main():
    if sys.platform != 'linux' or not os.environ.get('TTS_FLOW_PULSE_BUNDLE'):
        raise ValueError('Expected a Linux SOAK3 bundle')
    command = [sys.executable, '-B', str(Path(__file__).with_name('check_pulse_route.py'))]
    env = dict(os.environ, TTS_FLOW_LOOKAHEAD='soak3', FLOW_PREFETCH_THIRD_PCM='1')
    with tempfile.TemporaryDirectory() as tmp:
        logs = [Path(tmp)/str(i) for i in range(2)]
        with logs[0].open('w') as a, logs[1].open('w') as b, \
                subprocess.Popen(command, env=env, stdout=a, stderr=subprocess.STDOUT) as first, \
                subprocess.Popen(command, env=env, stdout=b, stderr=subprocess.STDOUT) as second:
            codes = [first.wait(), second.wait()]
        pair = []
        for log, code in zip(logs, codes):
            text = log.read_text()
            if code:
                print(text[-1500:], file=sys.stderr)
            pair.append(dict(exitCode=code, **summarize(text)))
        print(json.dumps(dict(minOverlapMs=overlap_ms(pair), clients=pair)), flush=True)
        return int(any(codes) or any(r['gapsAfter'] for r in pair))


if __name__ == '__main__':
    sys.exit(main())

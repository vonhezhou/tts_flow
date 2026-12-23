"""在独立的私有输出上并行运行 Flow 混排，核对同时播放、波形和采样峰值。"""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from flow_memory_report import progress_events, report


def common_ms(rows):
    # 每路的请求计时在该子进程的存活区间内。扣除两端未知的准备与清理时间。
    if len(rows) < 2 or len({r['pid'] for r in rows}) != len(rows):
        raise ValueError('Expected distinct players')
    starts, ends = [], []
    for r in rows:
        duration = r['elapsedMs'] * 1000000
        if not 0 < duration <= r['stopNs'] - r['startNs']:
            raise ValueError('Invalid process timing')
        starts.append(r['stopNs'] - duration)
        ends.append(r['startNs'] + duration)
    overlap = (min(ends) - max(starts)) // 1000000
    if overlap <= 0:
        raise ValueError('No established common playback interval')
    return overlap


def summarize(root):
    rows = []
    for path in sorted(root.glob('client-*/timing.json')):
        d = path.parent
        timing = json.loads(path.read_text())
        if not (d/'wave.json').is_file():
            raise ValueError(f'Incomplete client: {d}')
        if timing['exitCode']:
            if json.loads((d/'wave.json').read_text()).get('passed') is False:
                raise ValueError(f'Waveform mismatch, inspect with mixed_gaps.py: {root}')
            raise ValueError(f'Playback process failed: {d}')
        metrics = report(d, timing['count'], expected_mixed=True)
        events = progress_events((d/'flutter.log').read_text())
        if any(e.get('capacityMs') != timing.get('capacityMs') for e in events):
            raise ValueError('Unexpected decoded capacity')
        rows.append(dict(**timing, pid=events[-1]['pid'], elapsedMs=metrics['elapsedMs'],
                         verifiedFrames=metrics['verifiedFrames'], samples=metrics['samples'],
                         peakFootprintBytes=metrics['peakFootprintBytes'],
                         peakProgressRssBytes=max(e['rssBytes'] for e in events)))
    if len(rows) != 3 or len({(r['count'], r.get('capacityMs')) for r in rows}) != 1:
        raise ValueError('Expected three complete runs')
    return dict(commonMs=common_ms(rows), clients=rows)


def run(root, count, capacity):
    command = [sys.executable, '-B', str(Path(__file__).with_name('check_pulse_route.py'))]
    env = dict(os.environ, TTS_FLOW_PULSE_SOAK=str(count), TTS_FLOW_MIXED='1',
               TTS_FLOW_WAVE='1', TTS_FLOW_VM='0')
    if not env.get('TTS_FLOW_FOOTPRINT') or count < 60 or count % 60:
        raise ValueError('Set TTS_FLOW_FOOTPRINT and use complete groups of 60 requests')
    env.pop('FLOW_SOAK_CAPACITY_MS', None)
    if capacity is not None:
        env['FLOW_SOAK_CAPACITY_MS'] = str(capacity)
    root.mkdir()
    jobs = []
    with ExitStack() as stack:
        for i in range(3):
            log = root/f'run-{i}.log'
            stream = stack.enter_context(log.open('w'))
            directory = root/f'client-{i}'
            env['TTS_FLOW_SOAK_RESULTS'] = str(directory.resolve())
            if env.get('TTS_FLOW_NATIVE_TRACE') == '1':
                env['SA_TIMELINE'] = str(directory.resolve()/'native.txt')
                env['SA_PRIVATE_TIMES'] = str(directory.resolve()/'server.txt')
                env['SA_CODEC_TRACE'] = '1'
            start = time.monotonic_ns()
            proc = stack.enter_context(subprocess.Popen(command, env=env, stdout=stream,
                                                        stderr=subprocess.STDOUT))
            jobs.append((proc, directory, start))
            # 同一个 Flutter 项目串行完成编译，上一播放器开始交付请求后再启动下一路。
            if i < 2:
                while proc.poll() is None:
                    progress = directory/'flutter.log'
                    if progress.exists() and '"completed":' in progress.read_text():
                        break
                    time.sleep(.25)
                if proc.poll() is not None:
                    raise RuntimeError(f'Early exit, inspect {log}')
        while jobs:
            for job in jobs.copy():
                proc, dest, start = job
                if proc.poll() is None:
                    continue
                stop = time.monotonic_ns()
                jobs.remove(job)
                if not dest.exists():
                    raise RuntimeError(f'No output for {dest}')
                (dest/'timing.json').write_text(json.dumps(dict(
                    startNs=start, stopNs=stop, count=count, capacityMs=capacity, exitCode=proc.returncode)) + '\n')
            time.sleep(.1)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--count', type=int, default=180)
    parser.add_argument('--capacity-ms', type=int, choices=(15, 20, 40, 120))
    parser.add_argument('--report', action='store_true')
    args = parser.parse_args()
    if not args.report:
        run(args.directory, args.count, args.capacity_ms)
    print(json.dumps(summarize(args.directory), indent=2))

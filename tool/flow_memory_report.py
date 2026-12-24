"""复核 TtsFlow 私有空输出长播的请求进度和进程内存。"""
import json
from stream_audio_source import stream_audio_root
from pathlib import Path
import sys

sys.path.insert(0, str(stream_audio_root() / 'tool/pcm_sequence'))
from pulse_memory_report import memory_windows, resource_samples


def vm_summary(events):
    fields = ('footprint', 'resident', 'internal', 'external', 'compressed',
              'reusable', 'compressedLifetime')
    previous = None
    rise = None
    inverse = []
    for event in events:
        vm = event.get('vmBytes')
        if (not isinstance(vm, dict) or
                not all(type(vm.get(k)) is int and vm[k] >= 0 for k in fields) or
                not vm['footprint'] or not vm['resident']):
            raise ValueError('Incomplete VM sample')
        if previous:
            delta = {k: vm[k]-previous['vmBytes'][k] for k in fields}
            if delta['compressedLifetime'] < 0:
                raise ValueError('VM lifetime counter moved backwards')
            if delta['footprint'] > 0:
                # 只比较同一次内核查询得到的字段，不拼接不同采样时钟。
                step = dict(fromRequest=previous['completed'], toRequest=event['completed'],
                            deltaBytes=delta)
                if not rise or delta['footprint'] > rise['deltaBytes']['footprint']:
                    rise = step
                if delta['resident'] < 0:
                    inverse.append(step)
        previous = event
    # 只报告实测差额，不假设所有系统上物理占用都只含这两项。
    drops = [step['deltaBytes'] for step in inverse]
    return dict(samples=len(events), largestFootprintRise=rise,
                risesWithResidentDrop=len(drops),
                withCompressedGrowth=sum(d['compressed'] > 0 for d in drops),
                maxUnexplainedBytes=max((abs(d['footprint']-d['internal']-d['compressed'])
                                         for d in drops), default=None),
                largestResidentDropDuringRise=min(inverse, default=None,
                                                  key=lambda s: s['deltaBytes']['resident']),
                largestRiseWithResidentDrop=max(inverse, default=None,
                                                key=lambda s: s['deltaBytes']['footprint']))


def progress_events(log):
    events = []
    for line in log.splitlines():
        value = line.removeprefix('Shell: ').strip()
        if value.startswith('{'):
            event = json.loads(value)
            if 'completed' in event:
                events.append(event)
    return events


def report(directory, count, *, require_vm=False, expected_mixed=None):
    if count < 40 or count % 20:
        raise ValueError('Expected at least two complete groups of 20 requests')
    log = directory / 'flutter.log'
    if not log.exists():
        log = directory / 'progress.txt'
    log = log.read_text()
    events = progress_events(log)
    if ('All tests passed!' not in log or len({e['pid'] for e in events}) != 1 or
            [e['completed'] for e in events] != list(range(20, count+1, 20))):
        raise ValueError('Incomplete playback or mixed processes')
    mixed = events[0].get('mixed', False)
    if (type(mixed) is not bool or (mixed and count % 3) or
            (expected_mixed is not None and mixed != expected_mixed) or
            any(e.get('mixed', False) is not mixed for e in events)):
        raise ValueError('Inconsistent playback formats')
    elapsed = 0
    for event in events:
        if event['elapsedMs'] <= elapsed or event['rssBytes'] <= 0:
            raise ValueError('Invalid progress sample')
        elapsed = event['elapsedMs']
    rows = resource_samples(directory, elapsed, first_deadline=15)
    # ps 从进程启动计时。按完整窗口比较，短尾采样仍计入总数及峰值。
    duration_ms = count * (384 if mixed else 300)
    interval = 300 if duration_ms >= 3600000 else 120
    stop = duration_ms // 1000 // interval * interval
    changes = [dict(startSeconds=a[0], endSeconds=b[0], rssDeltaBytes=b[2]-a[2],
                    footprintDeltaBytes=b[3]-a[3]) for a, b in zip(rows, rows[1:])]
    result = dict(requests=count, elapsedMs=elapsed, progress=len(events), samples=len(rows),
                  largestFootprintRise=max((c for c in changes if c['footprintDeltaBytes'] > 0),
                                           default=None, key=lambda c: c['footprintDeltaBytes']),
                  peakFootprintBytes=max(r[3] for r in rows), windowSeconds=interval,
                  windows=memory_windows(rows, 0, stop, interval))
    if mixed:
        result['requestsPerFormat'] = count // 3
        wave = directory / 'wave.json'
        if wave.exists():
            signal = json.loads(wave.read_text())
            if (signal['passed'] is not True or signal['start'] is None or
                    signal['frames'] != count*18432 or signal['covered'] < signal['frames'] or
                    signal['different'] != [0, 0] or len(signal['maxError']) != 2 or
                    max(signal['maxError']) > 1 or signal['first'] is not None):
                raise ValueError('Invalid mixed capture')
            result['verifiedFrames'] = signal['frames']
    if require_vm or any('vmBytes' in event for event in events):
        result['vm'] = vm_summary(events)
    return result


if __name__ == '__main__':
    print(json.dumps(report(Path(sys.argv[1]), int(sys.argv[2])), indent=2))

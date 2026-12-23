"""从本轮 iOS 模拟器混合播放进程采集原生对象计数和内存区域汇总。"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

from ios_flow_profile import ROOT, LocalVm, simulator_command

CLASSES = {'PlayerEvents', 'PcmOutput', 'CompressedOutput', 'AVAudioEngine',
           'AVAudioPlayerNode', 'AVAudioPCMBuffer', 'AVAudioConverter', 'AVAudioSession'}
REGIONS = {'Untagged', 'Stack', 'TOTAL'}
ZONES = {'DefaultMallocZone', 'caulk::audio_buffer_resource', 'TOTAL'}


def heap_counts(text):
    counts = dict.fromkeys(sorted(CLASSES), 0)
    for line in text.splitlines():
        fields = line.split()
        # 严格匹配类名，排除 ._impl、Swift 容器和 C++ 内部类型。
        if len(fields) >= 6 and fields[3] in counts and fields[4] in ('Swift', 'ObjC'):
            counts[fields[3]] += int(fields[0])
    if not counts['AVAudioSession']:
        raise ValueError('Missing AVAudioSession sentinel in heap summary')
    return counts


def vm_summary(text):
    regions, zones = {}, {}
    header, separator, body = text.partition('\nMALLOC ZONE ')
    if not separator or 'REGION TYPE' not in header or 'PAGES' not in header:
        raise ValueError('Missing vmmap page summary')
    for line in header.splitlines():
        fields = line.split()
        if len(fields) == 9 and fields[0] in REGIONS:
            regions[fields[0]] = dict(dirtyPages=float(fields[3]), swappedPages=float(fields[4]),
                                      regions=int(fields[8]))
    for line in body.splitlines():
        fields = line.split()
        if len(fields) != 10:
            continue
        key = fields[0].split('_0x')[0]
        if key in ZONES:
            if key in zones:
                raise ValueError('Duplicate malloc zone')
            zones[key] = dict(dirtyPages=int(fields[3]), swappedPages=int(fields[4]),
                              objects=int(fields[5]), allocated=fields[6])
    if regions.keys() != REGIONS or zones.keys() != ZONES:
        raise ValueError('Incomplete vmmap summary')
    return dict(regions=regions, zones=zones)


def snapshot(pid):
    start = time.monotonic()
    vm = subprocess.check_output(['vmmap', '-summary', '-pages', str(pid)], text=True, timeout=10)
    if (not re.search(r'^Platform:\s+iOS Simulator$', vm, re.M) or
            not re.search(r'^Identifier:\s+com\.github\.vonhezhou\.ttsFlowFlutterExample$', vm, re.M)):
        raise ValueError('Unexpected simulator process')
    result = vm_summary(vm)
    heap = subprocess.check_output(['heap', '--noContent', '-s', '-q', str(pid)],
                                   text=True, timeout=10)
    return dict(**result, native=heap_counts(heap), durationMs=round((time.monotonic()-start)*1000))


def checkpoints(total):
    return sorted({20, *range(800, total, 800), total-20})


def verify(rows, total):
    if [r['completed'] for r in rows] != [*checkpoints(total), 'disposed']:
        raise ValueError('Incomplete native observations')
    if len({r['pid'] for r in rows}) != 1:
        raise ValueError('Mixed simulator processes')
    for row in rows[:-1]:
        if not all(row['native'][k] > 0 for k in ('PcmOutput', 'AVAudioEngine', 'PlayerEvents')):
            raise ValueError('Missing active shared output')
    if not any(r['native']['CompressedOutput'] for r in rows[:-1]):
        raise ValueError('No active decoder observed')
    if any(rows[-1]['native'][k] for k in CLASSES - {'AVAudioSession'}):
        raise ValueError('Native playback objects still live after disposal')


def switching(mark, total):
    return total == 60 or mark % 1600 == 0 or mark == total-20


def timeline_intervals(active, total):
    first = active[0].get('timeline', {})
    original = first.get('before')
    if not original or not first.get('recorder'):
        raise ValueError('Missing initial timeline flags')
    expected = original
    intervals = []
    start = active[0]
    for row in active:
        settings = row.get('timeline', {})
        if settings.get('recorder') != first['recorder'] or settings.get('before') != expected:
            raise ValueError('Discontinuous timeline flags')
        if switching(row['completed'], total):
            if row is not start:
                count = row['completed'] - start['completed']
                delta = row['zones']['TOTAL']['objects'] - start['zones']['TOTAL']['objects']
                intervals.append(dict(start=start['completed'], end=row['completed'],
                                      enabled=bool(expected), mallocObjectDelta=delta,
                                      perRequest=round(delta/count, 3),
                                      footprintDeltaBytes=row['footprintBytes']-start['footprintBytes']))
            start = row
            expected = [] if expected else original
        if settings.get('after') != expected:
            raise ValueError('Unexpected timeline readback')
    if expected != original:
        raise ValueError('Timeline not restored')
    return intervals


def report(rows, total):
    verify(rows, total)
    if len({r['pageBytes'] for r in rows}) != 1 or rows[0]['pageBytes'] <= 0:
        raise ValueError('Invalid page size')
    for r in rows:
        if (r['footprintBytes'] <= 0 or r['native']['AVAudioSession'] < 1 or
                set(r['native']) != CLASSES or set(r['regions']) != REGIONS or set(r['zones']) != ZONES):
            raise ValueError('Incomplete native sample')

    def metrics(row):
        # 分区统计和物理占用分别取样，不相减推算未知内存。
        def pages(group):
            return round((group['dirtyPages'] + group['swappedPages']) * row['pageBytes'])
        return dict(completed=row['completed'], footprintBytes=row['footprintBytes'],
                    untaggedBytes=pages(row['regions']['Untagged']),
                    mallocBytes=pages(row['zones']['TOTAL']),
                    mallocObjects=row['zones']['TOTAL']['objects'],
                    audioAllocated=row['zones']['caulk::audio_buffer_resource']['allocated'],
                    audioObjects=row['zones']['caulk::audio_buffer_resource']['objects'])

    active = rows[:-1]
    counts = {k: sorted({r['native'][k] for r in active}) for k in sorted(CLASSES)}
    result = dict(activeSamples=len(active), activeCounts=counts, disposedCounts=rows[-1]['native'],
                  samples=[metrics(r) for r in rows])
    if any('timeline' in row for row in active):
        result['timelineIntervals'] = timeline_intervals(active, total)
    return result


def timeline_step(query, pid, original, toggle):
    if query('getVM')['pid'] != pid:
        raise ValueError('VM process differs from simulator test')
    flags = query('getVMTimelineFlags')
    before = sorted(flags['recordedStreams'])
    if original is None:
        if not before:
            raise ValueError('No initial VM timeline streams')
        original = before
    if before and before != original:
        raise ValueError('Unexpected VM timeline streams')
    after = before
    if toggle:
        expected = [] if before else original
        query('setVMTimelineFlags', recordedStreams='[' + ','.join(expected) + ']')
        after = sorted(query('getVMTimelineFlags')['recordedStreams'])
        if after != expected:
            raise ValueError('Timeline change not applied')
    return original, dict(recorder=flags['recorderName'], before=before, after=after)


def run(udid, total, alternate):
    command, probe = simulator_command(udid, total, verbose=alternate)
    vm = LocalVm()
    original = None
    pid = None
    completed = 0
    rows = []
    passed = False
    error = None
    with subprocess.Popen(command, cwd=ROOT/'apps/tts_flow_flutter_example', stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True) as proc:
        for line in proc.stdout:
            if 'All tests passed!' in line:
                passed = True
            if error:
                continue
            try:
                vm.observe(line)
                sample = re.search(r'FLOW_SAMPLE (\{.*\})', line)
                disposed = re.search(r'FLOW_DISPOSED (\d+)', line)
                if sample:
                    event = json.loads(sample[1])
                    if event['completed'] == completed:
                        continue
                    pid = pid or event['pid']
                    if (pid != event['pid'] or event['completed'] != completed + 20 or
                            event['bufferingSnapshots'] or event['states']['completed'] != event['completed']):
                        raise ValueError('Unexpected application progress')
                    completed = event['completed']
                    if completed not in checkpoints(total):
                        continue
                    mark = completed
                elif disposed and int(disposed[1]) == pid and completed == total:
                    if rows and rows[-1]['completed'] == 'disposed':
                        continue
                    mark = 'disposed'
                else:
                    continue
                fp = int(subprocess.check_output([probe, str(pid)]))
                row = dict(pid=pid, completed=mark, pageBytes=os.sysconf('SC_PAGE_SIZE'),
                           footprintBytes=fp, **snapshot(pid))
                if alternate and sample:
                    # 在采样完成后切换，下一窗口使用新设置。仅影响本次模拟器测试进程。
                    toggle = switching(completed, total)
                    original, row['timeline'] = timeline_step(vm.query, pid, original, toggle)
                    if completed == total-20 and row['timeline']['after'] != original:
                        raise ValueError('Timeline not restored')
                rows.append(row)
                print(json.dumps(row), flush=True)
            except (ValueError, KeyError, subprocess.SubprocessError) as exc:
                # 保留失败，让已经启动的播放自然结束。
                error = exc
                print(type(exc).__name__, completed, file=sys.stderr, flush=True)
    if error:
        raise error
    if proc.returncode or not passed:
        raise SystemExit(f'Flutter exit={proc.returncode}, passed={passed}')
    verify(rows, total)
    if alternate:
        timeline_intervals(rows[:-1], total)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('udid', nargs='?')
    parser.add_argument('--log', type=Path)
    parser.add_argument('--alternate-timeline', action='store_true')
    parser.add_argument('--requests', type=int, default=60)
    args = parser.parse_args()
    if args.requests < 60 or args.requests % 60:
        parser.error('Expected a positive multiple of 60 requests')
    if bool(args.udid) == bool(args.log):
        parser.error('Specify one simulator UDID or --log')
    if args.log:
        rows = [json.loads(line) for line in args.log.read_text().splitlines()]
        print(json.dumps(report(rows, args.requests), indent=2))
    else:
        if args.alternate_timeline and args.requests not in (60, 9600):
            parser.error('Use 60 or 9600 requests for timeline comparison')
        run(args.udid, args.requests, args.alternate_timeline)

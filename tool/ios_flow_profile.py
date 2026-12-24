"""仅对本次启动的 iOS 模拟器测试采集 GC 后的 Dart 类实例数。"""
import argparse
import json
from stream_audio_source import stream_audio_root
from pathlib import Path
import re
import subprocess
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
REQUESTS = {'TtsRequest', 'TtsRequestHandle', 'QueuedRequest', 'SequenceStream'}
CLASSES = REQUESTS | {'TtsFlow', 'StreamAudioOutput', 'AudioSequence', 'AudioStream',
                      'StreamAudioPlayer', 'TtsAudioChunk', 'TtsRequestEvent'}


def live_counts(members):
    counts = {}
    for member in members:
        name = member['class']['name']
        if name in CLASSES:
            counts[name] = counts.get(name, 0) + member['instancesCurrent']
    if not CLASSES.issubset(counts):
        raise ValueError(f'Missing classes: {sorted(CLASSES - counts.keys())}')
    return dict(sorted(counts.items()))


def profile(query, pid, isolate_id):
    vm = query('getVM')
    if vm['pid'] != pid:
        raise ValueError('VM process differs from simulator test')
    isolates = vm['isolates']
    if len(isolates) != 1 or (isolate_id and isolates[0]['id'] != isolate_id):
        raise ValueError('Expected one unchanged application isolate')
    isolate_id = isolates[0]['id']
    data = query('getAllocationProfile', isolateId=isolate_id, gc='true')
    sizes = {}
    for member in data['members']:
        name = member['class']['name']
        sizes[name] = sizes.get(name, 0) + member['bytesCurrent']
    return isolate_id, dict(memory=data['memoryUsage'], live=live_counts(data['members'])), sizes


def check(rows, checkpoints):
    if [r['completed'] for r in rows] != [*sorted(checkpoints), 'disposed']:
        raise ValueError('Incomplete GC checkpoints')
    for row in rows[:-1]:
        if not all(row['live'][key] > 0 for key in ('TtsFlow', 'TtsRequestHandle', 'SequenceStream')):
            raise ValueError('Missing active playback objects')
    if any(rows[-1]['live'][key] for key in CLASSES):
        raise ValueError('Tracked objects still live after disposal')


def checkpoints_for(total):
    return {20, total-20, *range(200, total, 200)}


def report(rows, total):
    check(rows, checkpoints_for(total))
    previous = 0
    for row in rows:
        if (row['footprintBytes'] <= 0 or
                not 0 < row['memory']['heapUsage'] <= row['memory']['heapCapacity'] or
                not all(type(row['live'][k]) is int and row['live'][k] >= 0 for k in CLASSES)):
            raise ValueError('Invalid memory or live count')
        if row['completed'] != 'disposed':
            if row['elapsedMs'] <= previous:
                raise ValueError('Non-monotonic playback sample')
            previous = row['elapsedMs']
    active = rows[:-1]
    later = [r for r in active if r['completed'] >= total//2]

    def span(values):
        return dict(first=values[0], last=values[-1], minimum=min(values), maximum=max(values))

    def summary(group):
        return dict(samples=len(group), firstRequest=group[0]['completed'],
                    lastRequest=group[-1]['completed'],
                    footprintBytes=span([r['footprintBytes'] for r in group]),
                    heapUsage=span([r['memory']['heapUsage'] for r in group]),
                    heapCapacity=span([r['memory']['heapCapacity'] for r in group]),
                    externalUsage=span([r['memory']['externalUsage'] for r in group]),
                    live={k: span([r['live'][k] for r in group]) for k in sorted(CLASSES)})

    return dict(active=summary(active), secondHalf=summary(later), disposed=rows[-1])


def simulator_command(udid, total, *, verbose=False):
    devices = json.loads(subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'booted', '-j']))
    if not any(d['udid'] == udid for runtime, group in devices['devices'].items()
               if '.iOS-' in runtime for d in group):
        raise ValueError('Expected a booted iOS simulator UDID')
    tools = stream_audio_root() / 'build/validation/m6'
    fixtures = tools/'sequence-fixtures.json'
    probe = tools/'ios_footprint'
    if not probe.is_file() or not fixtures.is_file():
        raise ValueError('Build ios_footprint and sequence-fixtures.json first')
    options = ['-v'] if verbose else []
    command = ['flutter', 'test', '--no-pub', *options, '-r', 'expanded', '-d', udid,
               '--dart-define=FLOW_PROFILE=true', f'--dart-define=FLOW_REQUESTS={total}',
               f'--dart-define-from-file={fixtures}', 'integration_test/mixed_soak.dart']
    return command, probe


class LocalVm:
    """只使用本次 flutter test 输出的本机 VM 地址，不转发代理或保存详细日志。"""
    def __init__(self):
        self.client = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        self.base = None

    def observe(self, line):
        uri = re.search(r'VM Service uri is available at (http://127\.0\.0\.1:\d+/\S*)', line)
        if uri:
            self.base = uri[1].rstrip('/')

    def query(self, method, **params):
        if not self.base:
            raise ValueError('Missing local VM service')
        url = self.base + '/' + method + '?' + urllib.parse.urlencode(params)
        try:
            with self.client.open(url, timeout=5) as response:
                result = json.load(response)
        except (OSError, ValueError) as error:
            raise ValueError(f'{method}: {type(error).__name__}') from None
        if 'result' not in result:
            code = result.get('error', {}).get('code')
            raise ValueError(f'{method} failed ({code})')
        return result['result']


def run(udid, total):
    command, probe = simulator_command(udid, total, verbose=True)
    vm = LocalVm()
    checkpoints = checkpoints_for(total)
    midpoint = min(n for n in checkpoints if n >= total//2)
    rows = []
    baseline = None
    pid = isolate_id = None
    completed = 0
    passed = False
    error = None
    with subprocess.Popen(command, cwd=ROOT/'apps/tts_flow_flutter_example',
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
        # 详细日志可能包含 VM 地址，只输出采样与校验结果。
        for line in proc.stdout:
            if 'All tests passed!' in line:
                passed = True
            vm.observe(line)
            sample = re.search(r'FLOW_SAMPLE (\{.*\})', line)
            disposed = re.search(r'FLOW_DISPOSED (\d+)', line)
            if error or not (sample or disposed):
                continue
            try:
                if sample:
                    event = json.loads(sample[1])
                    if event['completed'] == completed:
                        continue
                    pid = pid or event['pid']
                    if event['pid'] != pid or event['completed'] != completed + 20:
                        raise ValueError('Unexpected application progress')
                    completed = event['completed']
                    if completed not in checkpoints:
                        continue
                elif int(disposed[1]) != pid or completed != total:
                    raise ValueError('Unexpected disposal')
                elif rows and rows[-1]['completed'] == 'disposed':
                    continue
                isolate_id, data, sizes = profile(vm.query, pid, isolate_id)
                data['footprintBytes'] = int(subprocess.check_output([probe, str(pid)]))
                data['elapsedMs'] = event['elapsedMs'] if sample else None
                if baseline is None or (sample and completed == midpoint):
                    baseline = sizes
                else:
                    delta = {k: v-baseline.get(k, 0) for k, v in sizes.items()
                             if v > baseline.get(k, 0)}
                    data['largestIncreasesBytes'] = dict(sorted(
                        delta.items(), key=lambda pair: -pair[1])[:8])
                row = dict(completed=completed if sample else 'disposed', **data)
                rows.append(row)
                print(json.dumps(row), flush=True)
            except Exception as exc:
                # 采样失败仍让播放自然结束，不保存含地址的网络异常。
                error = str(exc) if isinstance(exc, ValueError) else type(exc).__name__
                print(f'Profile failed at {completed}: {error}', flush=True)
    if proc.returncode or not passed or error:
        raise SystemExit(f'Flutter exit={proc.returncode}, passed={passed}, profile={error}')
    check(rows, checkpoints)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('udid', nargs='?')
    parser.add_argument('--log', type=Path)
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
        run(args.udid, args.requests)

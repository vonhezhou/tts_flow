"""Linux 三核来宾独立唤醒对照。只绑定观测进程，混排及音频服务仍按默认方式调度。"""
from bisect import bisect_left, bisect_right
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time
import tempfile


def observe(cpu):
    os.sched_setaffinity(0, {cpu})
    if os.sched_getaffinity(0) != {cpu}:
        raise RuntimeError('Observer affinity mismatch')
    print('ready', flush=True)
    delays = []
    count = 0
    last = time.time_ns()//1000
    start = last
    while not select.select([sys.stdin], [], [], .001)[0]:
        now = time.time_ns()//1000
        count += 1
        if now < last:
            raise RuntimeError('Guest clock moved backwards')
        if now-last >= 3000:
            delays.append([last, now])
        last = now
    print(json.dumps(dict(cpu=cpu, count=count, start=start, stop=last, delays=delays)))


def overlap(watches):
    # 每次预期睡眠 1 ms，只有超出部分能用于判断共同延迟。
    spans = [(a+1000, b) for a, b in watches[0]['delays']]
    for watch in watches[1:]:
        common = []
        i = 0
        for a, b in watch['delays']:
            while i < len(spans) and spans[i][1] <= a+1000:
                i += 1
            j = i
            while j < len(spans) and spans[j][0] < b:
                left, right = spans[j]
                common.append((max(left, a+1000), min(right, b)))
                j += 1
        spans = common
    return spans


def queue_samples(lines, total, handoffs=(), credits=()):
    # R 在协议线程记录，Q、D、U 在同一输出线程按事件顺序记录。
    times, remaining = [], []
    queued = taken = 0
    empty = {}
    dry_since = None
    fills = {}
    last_take = None
    dry = []
    packets = 0
    refills = []
    takes = []
    for line in lines:
        kind, stamp, size, _ = line.split()
        if kind == 'R':
            continue
        stamp, size = int(stamp), int(size)
        frames = size//2
        if size % 2 or (times and stamp < times[-1]):
            raise ValueError('Invalid output timing')
        if kind == 'Q' and queued < frames <= total:
            packets += 1
            # 首次入队含下一块数据时，记录本包生效前尚未被取走的帧。
            while len(refills) < len(handoffs) and handoffs[len(refills)][0] < frames:
                pos, accepted, received = handoffs[len(refills)]
                if not (queued <= pos and accepted <= received <= stamp and
                        (not refills or pos > refills[-1]['blockEnd'])):
                    raise ValueError('Invalid handoff cursor or clock')
                refills.append(dict(blockEnd=pos, deliveryUs=received-accepted,
                                    toQueueUs=stamp-received, beforeFrames=queued-taken,
                                    mergedFrames=pos-queued))
            if dry_since is not None:
                dry.append(stamp-dry_since)
                dry_since = None
            queued = frames
        elif kind == 'D' and taken < frames <= queued:
            taken = frames
            if credits:
                takes.append((frames, stamp))
            last_take = stamp
            if taken == queued and taken < total:
                dry_since = stamp
        elif kind == 'U' and frames == taken == queued:
            empty.setdefault(frames, stamp)
        elif kind == 'F' and frames > 0 and taken == queued:
            if 0 < taken < total:
                entry = fills.setdefault(taken, dict(lastTakeUs=last_take, firstMissUs=stamp,
                                                      requestedFrames=0, misses=0))
                entry['requestedFrames'] += frames
                entry['misses'] += 1
        elif kind == 'H' and size > 0 and size % 4 == 0 and taken in fills:
            entry = fills[taken]
            if queued <= taken or 'resumeUs' in entry or entry['requestedFrames'] != size//4:
                raise ValueError('Inconsistent mixer silence')
            entry.update(resumeUs=stamp, sinkFrames=size//4)
        else:
            raise ValueError('Invalid queue transition')
        times.append(stamp)
        remaining.append(queued-taken)
    if queued != total or taken != total:
        raise ValueError('Incomplete queue')
    if any('resumeUs' not in entry for entry in fills.values()):
        raise ValueError('Missing mixer recovery')

    def at(t):
        if t < times[0] or t > times[-1]:
            return None
        return remaining[bisect_right(times, t)-1]
    # 输出线程取完已有数据后仍可能有混音余量。空队列时间单独统计。
    stats = dict(packets=packets, drained=len(dry), totalDryUs=sum(dry),
                 longestDryUs=max(dry, default=0), dryOverMs=sum(t >= 1000 for t in dry))
    if handoffs:
        if len(refills) != len(handoffs):
            raise ValueError('Incomplete handoff trace')
        if credits:
            if len(credits) != len(handoffs):
                raise ValueError('Incomplete credit trace')
            for row, (_, accepted, received), (target, credit, returned) in zip(
                    refills, handoffs, credits):
                # 同一微秒内的跨线程事件不可排序，保留前后所有可能的余量。
                i = bisect_left(takes, (target,))
                if (i == len(takes) or takes[i][1] > credit or credit > accepted
                        or target > returned or accepted < times[0]):
                    raise ValueError('Inconsistent server and client credit')
                lo = bisect_left(times, accepted)-1
                hi = bisect_right(times, accepted)
                levels = remaining[max(0, lo):hi]
                row.update(takeToCreditUs=credit-takes[i][1], creditToAcceptUs=accepted-credit,
                           extraCredit=returned-target, acceptMin=min(levels), acceptMax=max(levels),
                           atReceipt=at(received))
        stats['handoffs'] = dict(
            count=len(refills), first=refills[0],
            empty=sum(r['beforeFrames'] == 0 for r in refills),
            below5ms=sum(r['beforeFrames'] < 240 for r in refills),
            lowest=min(refills, key=lambda r: r['beforeFrames']),
            slowest=max(refills, key=lambda r: r['deliveryUs']+r['toQueueUs']))
        if credits:
            stats['handoffs'].update(
                lateCredit=max(refills, key=lambda r: r['takeToCreditUs']),
                lowAtAccept=sum(r['acceptMax'] < 240 for r in refills),
                lowRefills=[r for r in refills if r['beforeFrames'] < 240])
    return empty, at, stats, fills


def compare_queues(result, directory):
    queues = []
    snapshots = set()
    for a, b in result['commonLateUs']:
        snapshots.update([a, b])
    for row in result['clients']:
        with (directory/str(row['serverId'])).open() as lines:
            handoffs = row.get('pump', {}).pop('handoffs', ())
            credits = row.get('pump', {}).pop('handoffCredits', ())
            empty, at, stats, fills = queue_samples(lines, row['wave']['frames'], handoffs, credits)
        queues.append(at)
        row['serverQueue'] = stats
        row['mixer'] = fills
        windows = row.get('pump', {}).get('windows', [])
        expected = {w['submitted']: w['silence'] for w in windows}
        actual = {pos: entry['sinkFrames'] for pos, entry in fills.items()}
        if row.get('pump', {}).get('unaligned') and row['wave'].get('passed') is False:
            # 保留整组失败记录。未定位的静音没有对应的 pump 窗口。
            row['mixerComparison'] = 'unresolved'
        elif 'pump' in row and expected != actual:
            raise ValueError('Mixer fill differs from monitor')
        row['emptyCount'] = sum(0 < pos < row['wave']['frames'] for pos in empty)
        for window in windows:
            t = empty.get(window['submitted'])
            if t is not None:
                window['server']['emptyUs'] = t
                snapshots.update([t-5000, t, t+5000])
    result['queueFrames'] = [[t, *(at(t) for at in queues)] for t in sorted(snapshots)]


def main(args, directory=None):
    jobs = []
    try:
        for cpu in range(3):
            child = subprocess.Popen([sys.executable, '-B', __file__, '--cpu', str(cpu)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            jobs.append(child)
            if child.stdout.readline().strip() != 'ready':
                raise RuntimeError('Observer failed to start')
        cmd = [sys.executable, '-B', Path(__file__).with_name('linux_mixed.py'), *args]
        env = os.environ.copy()
        if directory:
            env['FLOW_SERVER_RESULTS'] = str(directory)
        run = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, env=env)
    finally:
        for child in jobs:
            child.stdin.close()
        logs = [child.stdout.read() for child in jobs]
        codes = [child.wait() for child in jobs]
    if any(codes):
        raise RuntimeError('Observer failed')
    rows = [json.loads(line) for line in logs]
    result = json.loads(run.stdout)
    if run.returncode != int(any(not c['wave']['passed'] for c in result['clients'])):
        raise RuntimeError('Unexpected mixed playback status')
    result.update(observers=rows, commonLateUs=overlap(rows))
    if directory:
        compare_queues(result, directory)
    print(json.dumps(result), flush=True)
    return run.returncode


if __name__ == '__main__':
    if sys.argv[1:2] == ['--cpu']:
        observe(int(sys.argv[2]))
    elif sys.argv[1:2] == ['--server']:
        with tempfile.TemporaryDirectory() as tmp:
            sys.exit(main(sys.argv[2:], Path(tmp)))
    else:
        sys.exit(main(sys.argv[1:]))

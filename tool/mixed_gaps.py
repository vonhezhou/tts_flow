"""定位三编码回采中的插入静音。保留原始逐帧验收结果。"""
import json
from pathlib import Path
import sys

import numpy as np

from check_pulse_route import SIGNALS
from flow_memory_report import progress_events, report, resource_samples
from parallel_mixed import common_ms
from pulse_signal import FRAMES, decode


def gaps(samples, reference):
    # 只在两路都保留同一非零样本序列时归因。参考中原有的静音不能缩短。
    source = np.flatnonzero(reference)
    captured = np.flatnonzero(np.any(samples != 0, axis=1))
    if len(source) != len(captured) or not len(source) or source[-1] != len(reference)-1:
        raise ValueError('Ambiguous nonzero sequence or tail')
    delta = samples[captured].astype(np.int32) - reference[source, None].astype(np.int32)
    if np.any(np.abs(delta) > 1):
        raise ValueError('Non-silent content mismatch')
    extra = np.diff(captured - source, prepend=0)
    if np.any(extra < 0):
        raise ValueError('Missing source silence')
    return [(int(source[i]), int(extra[i])) for i in np.flatnonzero(extra)]


def pump_windows(trace, data, total, capacity, reference=None, *, unaligned=None):
    # 每行在 pump 结束前记录。相邻行之间的时间涵盖等待调度和其他工作。
    start, collect, end, sent, played, queued, held, pending = trace.T
    if (not len(sent) or sent[-1] != total or played[-1] != total or
            np.any(start > collect) or np.any(collect > end) or np.any(end[:-1] > start[1:]) or
            np.any(np.diff(sent) < 0) or np.any(np.diff(played) < 0) or np.any(played > sent) or
            np.any(held > queued) or np.any(sent - played + queued > capacity)):
        raise ValueError('Invalid pump timing or frame budget')
    collect_us = collect - start
    refill_us = end - collect
    windows = []
    for pos, silence in data:
        # 原有零帧与插入静音不可区分。仅接受区间内唯一的提交边界。
        earliest = pos
        while reference is not None and earliest and reference[earliest-1] == 0:
            earliest -= 1
        left = int(np.searchsorted(sent, earliest))
        right = int(np.searchsorted(sent, pos, side='right'))
        if left == right or right == len(sent) or sent[left] != sent[right-1]:
            if unaligned is None:
                raise ValueError(f'Gap not aligned to a pump at {pos}')
            # 一轮可包含多次设备写入。无法唯一匹配时只保留证据，不猜测因果。
            unaligned.append(dict(pos=pos, earliest=earliest, silence=silence,
                                  previous=int(sent[left-1]) if left else None,
                                  following=int(sent[right]) if right < len(sent) else None))
            continue
        span = slice(left, right)
        windows.append(dict(
            pos=pos, submitted=int(sent[left]), silence=silence, pumps=right-left,
            maxHeld=int(max(held[span])), firstPending=bool(pending[left]),
            lastPending=bool(pending[right-1]), uncreditedBeforeNext=int(sent[left]-played[right-1]),
            nextCredit=int(played[right]-played[right-1]),
            elapsedUs=int(end[right]-end[left]),
            maxBetweenUs=int(max(start[left+1:right+1]-end[span])),
            maxCollectUs=int(max(collect_us[left+1:right+1])),
            maxRefillUs=int(max(refill_us[left+1:right+1]))))
    return windows


def native_windows(events, windows, total, capacity):
    # native.txt 的首列已按 W=1、其余=0 读取。异步回调属于发起查询的行，
    # 不能拿晚到的响应推断补写时已知的读位置。
    write, start, end, sent, returned, read, underflow = events[:, :7].T
    indices = np.flatnonzero(write)
    if (not len(indices) or sent[-1] != total or returned[-1] != total or
            np.any(start > end) or np.any(end[:-1] > start[1:]) or
            np.any(np.diff(sent) < 0) or np.any(np.diff(returned) < 0) or
            np.any(returned > sent) or np.any(sent - returned > capacity) or
            not np.array_equal(indices, np.flatnonzero(np.diff(sent, prepend=0)))):
        raise ValueError('Invalid native output trace')
    for window in windows:
        pos = window['submitted']
        after = int(np.searchsorted(sent, pos, side='right'))
        if not 0 < after < len(sent) or sent[after-1] != pos:
            raise ValueError('Missing native write boundary')
        prior = after - 1
        if pos-returned[prior] != window['uncreditedBeforeNext']-window['nextCredit']:
            raise ValueError('Native and Dart credits disagree at refill')
        observed = np.flatnonzero(underflow == pos)
        valid = events[prior, 9] and events[prior, 11] >= 0 and 0 <= read[prior] <= pos
        window['native'] = dict(
            uncredited=int(pos-returned[prior]),
            unreadAtSample=int(pos-read[prior]) if valid else None,
            sampleAgeUs=int(start[after]-end[prior]+events[prior, 11]) if valid else None,
            notificationRelativeUs=int(end[observed[0]]-start[after]) if len(observed) else None)


def shared_packets(rows, samples, received):
    from pulse_production import readable_times, sampled_readiness

    packets = {}
    offset = 0
    current = None
    for row in rows:
        kind, stamp, size = row.split()
        stamp, size = int(stamp), int(size)
        if kind == 'J' and current is None and size > 0:
            current = dict(headerUs=stamp, bytes=size)
        elif kind == 'W' and current and 'referenceUs' not in current and stamp >= current['headerUs']:
            current.update(referenceUs=stamp, audioBytes=size)
        elif kind == 'R':
            if (not current or size != current.get('audioBytes') or size <= 0 or size % 2 or
                    stamp < current['referenceUs'] or received.get(offset) != stamp):
                raise ValueError('Invalid shared audio reference')
            packets[offset] = current
            offset += size // 2
            current = None
        elif kind in ('J', 'W'):
            raise ValueError('Invalid shared reference order')
    if current or packets.keys() != received.keys():
        raise ValueError('Incomplete shared playback')
    blocks = list(packets.values())
    readable_times(rows, blocks, 0)
    sampled_readiness(samples, rows, blocks, 0)
    return packets


def server_windows(lines, events, windows):
    # 当前混排固定为 48 kHz 单声道 S16。R 是包长，Q、D、U 是累计字节位置。
    received, queued, empty = {}, {}, {}
    lines = list(lines)
    rows, samples = [], []
    total = written = read = 0
    for line in lines:
        kind, stamp, size, _ = line.split()
        if kind in ('P', 'I', 'V', 'J', 'W', 'R'):
            rows.append(line.rsplit(None, 1)[0])
        elif kind == 'Z':
            samples.append(line)
        if kind not in ('R', 'Q', 'D', 'U'):
            continue
        stamp, size = int(stamp), int(size)
        frames = size // 2
        if size < 0 or size % 2:
            raise ValueError('Invalid server frame')
        if kind == 'R' and frames:
            received[total] = stamp
            total += frames
        elif kind == 'Q' and written < frames <= total and written in received:
            queued[written] = stamp
            written = frames
        elif kind == 'D' and read < frames <= written:
            read = frames
        elif kind == 'U' and read == frames:
            empty.setdefault(read, stamp)
        else:
            raise ValueError('Invalid server cursor')
    if not total == written == read == events[-1, 3] or received.keys() != queued.keys():
        raise ValueError('Incomplete server trace')
    origins = events[:, 17] - events[:, 2]
    if np.any(np.diff(events[:, 17]) < 0):
        raise ValueError('Native wall clock moved backwards')
    packets = shared_packets(rows, samples, received) if any(r.startswith('J ') for r in rows) else {}
    if packets:
        from pulse_production import dispatch_trace, dispatch_window
        trace = dispatch_trace(lines, 0)
    for window in windows:
        pos = window['submitted']
        after = int(np.searchsorted(events[:, 3], pos, side='right'))
        if pos not in queued or received[pos] > queued[pos]:
            raise ValueError('Missing server refill')
        if pos not in empty:
            window['server'] = None
            continue
        t = empty[pos]
        if queued[pos] < t:
            raise ValueError('Refill queued before underrun')
        delta = int(events[after, 1])-t
        window['server'] = dict(writeMinUs=delta+int(origins.min()),
                                writeMaxUs=delta+int(origins.max()),
                                writeEndUs=int(events[after, 17])-t,
                                priorEndUs=int(events[after-1, 17])-t,
                                receiveUs=received[pos]-t, queueUs=queued[pos]-t)
        if window['server']['writeMinUs'] > 0:
            i = int(np.searchsorted(events[:, 17], t))
            if not 0 < i <= after:
                raise ValueError('Unordered underrun and refill')
            window['server']['crossing'] = dict(
                lastEndUs=int(events[i-1, 17])-t,
                startMinUs=int(events[i, 1]+origins.min())-t,
                startMaxUs=int(events[i, 1]+origins.max())-t,
                endUs=int(events[i, 17])-t,
                write=bool(events[i, 0]),
                uncredited=int(pos-events[i-1, 4]))
        if packets:
            packet = packets[pos]
            header = packet['headerUs'] - t
            # 首次可读观测是到达上界，缺失时不能判定包迟到。
            ready = [header-packet[k] for k in ('readyBeforeHeaderUs', 'sampledReadyUs')
                     if k in packet]
            window['server'].update(headerUs=header, referenceUs=packet['referenceUs']-t,
                                    observedReadyUs=min(ready, default=None))
            if ready and min(ready) < 0 < header:
                # 只统计整条引用已可读、输出尚未耗尽的时间。
                activity = dispatch_window(trace, t+min(ready), t)
                cover = activity.get('cover')
                window['server']['dispatch'] = dict(
                    controlUs=activity['controlUs'], observations=activity['observations'],
                    thread=activity.get('thread'),
                    coveringCpuUs=cover['cpuUs'] if cover else None)


def pump_summary(trace):
    sent, held = trace[:, 3], trace[:, 6]
    # 同一累计提交位置可跨多轮等待，只计一次，便于与缺口位置比较。
    active = (sent > 0) & (sent < sent[-1])
    return dict(positions=len(np.unique(sent[active])),
                heldPositions=len(np.unique(sent[active & (held > 0)])),
                maxBetweenUs=int(np.max(trace[1:, 0] - trace[:-1, 2], initial=0)))


def diagnose(directory, cycle):
    wave = json.loads((directory/'wave.json').read_text())
    samples = np.fromfile(directory/'monitor.s16le', '<i2').reshape(-1, 2)
    start = wave['start']
    if start is None or np.any(samples[:start]) or len(samples)-start != wave['covered']:
        raise ValueError('Invalid monitor timeline')
    if wave['frames'] % len(cycle):
        raise ValueError('Incomplete mixed cycle')
    reference = np.tile(cycle, wave['frames']//len(cycle))
    data = gaps(samples[start:], reference)
    details = {}
    if (directory/'pump.bin').exists():
        trace = np.fromfile(directory/'pump.bin', dtype=np.int64).reshape(-1, 8)
        limit = json.loads((directory/'timing.json').read_text())['capacityMs'] * 48
        unaligned = []
        details['windows'] = pump_windows(trace, data, wave['frames'], limit, reference,
                                          unaligned=unaligned)
        if unaligned:
            details['unaligned'] = unaligned
        details['summary'] = pump_summary(trace)
        if (directory/'native.txt').exists():
            events = np.loadtxt(directory/'native.txt', dtype=np.int64,
                                converters={0: lambda k: int(k in ('W', b'W'))}, ndmin=2)
            native_windows(events, details['windows'], wave['frames'], limit)
            if (directory/'server.txt').exists():
                with (directory/'server.txt').open() as lines:
                    server_windows(lines, events, details['windows'])
    return dict(**details, count=len(data), frames=sum(n for _, n in data),
                longest=max(data, key=lambda g: g[1], default=None), first=data[:4],
                byCodec=[sum(n for pos,n in data if pos//FRAMES%3 == k) for k in range(3)],
                nearBoundary=sum(min(pos%FRAMES, FRAMES-pos%FRAMES) <= 480 for pos,_ in data))


def summarize(root, cycle):
    rows = []
    for path in sorted(root.glob('client-*/timing.json')):
        directory = path.parent
        timing = json.loads(path.read_text())
        wave = json.loads((directory/'wave.json').read_text())
        log = (directory/'flutter.log').read_text()
        events = progress_events(log)
        if type(wave['passed']) is not bool or wave['passed'] != (timing['exitCode'] == 0):
            raise ValueError('Waveform and process status disagree')
        if wave['passed']:
            report(directory, timing['count'], expected_mixed=True)
        if ('All tests passed!' not in log or len({e['pid'] for e in events}) != 1 or
                [e['completed'] for e in events] != list(range(20, timing['count']+1, 20)) or
                not all(e.get('mixed') and e.get('capacityMs') == timing.get('capacityMs')
                        for e in events) or wave['frames'] != timing['count'] * FRAMES):
            raise ValueError('Incomplete playback')
        elapsed = events[-1]['elapsedMs']
        memory = resource_samples(directory, elapsed, first_deadline=15)
        if len(memory) < 2:
            raise ValueError('Need two samples for CPU time')
        cpu = 100 * (memory[-1][1] - memory[0][1]) / (memory[-1][0] - memory[0][0])
        rows.append(dict(**timing, client=directory.name, pid=events[-1]['pid'], elapsedMs=elapsed,
                         cpuPercentOfCore=round(cpu, 2), samples=len(memory),
                         peakFootprintBytes=max(r[3] for r in memory), wavePassed=wave['passed'],
                         gaps=None if wave['passed'] else diagnose(directory, cycle)))
    if len(rows) != 3 or len({(r['count'], r.get('capacityMs')) for r in rows}) != 1:
        raise ValueError('Expected three clients with matching count and capacity')
    return dict(commonMs=common_ms(rows), clients=rows)


if __name__ == '__main__':
    files = json.loads(SIGNALS.read_text())
    cycle = np.concatenate([decode(dict(audio=files[key])) for key in
                            ('MP3', 'ADTS', 'OGG')]).astype(np.int32)
    print(json.dumps(summarize(Path(sys.argv[1]), cycle), indent=2))

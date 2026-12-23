"""Linux ARM64 默认单路验收与三路混排。构建机准备参考波形，来宾只需 NumPy。"""
import argparse
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time

import numpy as np

from check_pulse_route import SIGNALS, capture_mixed
from flow_memory_report import progress_events
from linux_wave import headless_command, private_server
from mixed_gaps import gaps, native_windows, pump_summary, pump_windows, server_windows
from parallel_mixed import common_ms
from pulse_signal import FRAMES, decode

COUNT = 180


def prepare(bundle):
    files = json.loads(SIGNALS.read_text())
    refs = [decode(dict(audio=files[key])) for key in ('MP3', 'ADTS', 'OGG')]
    if any(len(ref) != FRAMES or not np.any(ref) for ref in refs):
        raise ValueError('Invalid reference')
    (bundle/'signals.json').write_bytes(SIGNALS.read_bytes())
    np.concatenate(refs).astype('<i2').tofile(bundle/'mixed.s16le')


def check_progress(log, ms, watermark=None, offset=0, deferred=False):
    events = progress_events(log)
    if ('All tests passed!' not in log or
            [e['completed'] for e in events] != list(range(20, COUNT+1, 20)) or
            len({e['pid'] for e in events}) != 1 or
            any(e.get('mixed') is not True or e.get('capacityMs') != ms or
                e.get('deferred', False) is not deferred or e.get('formatOffset', 0) != offset or
                e.get('watermarkMs') != watermark or e['rssBytes'] <= 0
                for e in events) or
            any(a['elapsedMs'] >= b['elapsedMs'] for a, b in zip(events, events[1:]))):
        raise ValueError('Invalid Linux mixed playback')
    result = dict(pid=events[-1]['pid'], elapsedMs=events[-1]['elapsedMs'],
                  peakProgressRssBytes=max(e['rssBytes'] for e in events))
    if ms is None:
        if watermark is not None or len({e.get('startedUs') for e in events}) != 1 or not events[0].get('startedUs'):
            raise ValueError('Invalid default playback timing')
        result.update(startedUs=events[0]['startedUs'], rssSamples=[
            [e['completed'], e['elapsedMs'], e['rssBytes']] for e in events])
    elif watermark is not None:
        if not 0 < watermark <= ms or len({e['startedUs'] for e in events}) != 1:
            raise ValueError('Invalid watermark timing')
        result.update(watermarkMs=watermark, startedUs=events[0]['startedUs'])
    return result


def gap_summary(extra):
    # 位置是静音后的首个非零源帧。首段起点和末段终点不属于请求交接。
    end = COUNT * FRAMES
    near = sum(480 < pos < end-480 and min(pos % FRAMES, FRAMES-pos % FRAMES) <= 480
               for pos, _ in extra)
    return dict(gapCount=len(extra), gapFrames=sum(n for _, n in extra),
                nearBoundary=near, longest=max(extra, key=lambda g: g[1], default=None),
                firstGaps=extra[:16])


def write_intervals(events, windows):
    # 每路单调时钟起点不同。只用同一 Linux 来宾内记录的墙钟比较写入区间。
    if events.shape[1] != 18 or np.any(np.diff(events[:, 17]) < 0):
        raise ValueError('Missing or non-monotonic native wall clock')
    for window in windows:
        first, after = np.searchsorted(events[:, 3], [window['submitted'], window['submitted']+1])
        window['native'].update(previousWriteEndUs=int(events[first, 17]),
                                refillWriteEndUs=int(events[after, 17]))


def long_intervals(events):
    # 上一次调用后仍有未归还帧。记录距下次调用至少 7.5 ms 的区间。
    elapsed = events[1:, 1] - events[:-1, 2]
    indices = np.flatnonzero((elapsed >= 7500) & (events[:-1, 3] > events[:-1, 4]))
    return [dict(sent=int(events[i, 3]), endUs=int(events[i, 17]),
                 untilNextUs=int(elapsed[i])) for i in indices]


def delivery_report(blocks, samples, windows, total):
    ends, received, accepted = blocks.T
    if (not len(ends) or ends[-1] != total or np.any(np.diff(ends, prepend=0) <= 0)
            or np.any(received > accepted) or np.any(accepted[:-1] > received[1:])
            or samples.shape != (COUNT//20, 2) or np.any(np.diff(samples.ravel()) < 0)
            or samples[0, 0] < received[0] or samples[-1, 1] < accepted[-1]):
        raise ValueError('Invalid delivery timeline')
    for w in windows:
        # 缺口位置是已提交的帧数。恰好落在块尾时，补写属于下一块。
        i = int(np.searchsorted(ends, w['submitted'], side='right'))
        start = w['native']['previousWriteEndUs']
        stop = w['native']['refillWriteEndUs']
        if received[i] > stop:
            raise ValueError('Write before block arrival')
        overlap = np.maximum(0, np.minimum(samples[:, 1], stop)-np.maximum(samples[:, 0], start))
        w['delivery'] = dict(blockEnd=int(ends[i]), receivedFromWriteUs=int(received[i]-start),
                             acceptedFromWriteUs=int(accepted[i]-start),
                             previousAcceptedFromWriteUs=int(accepted[i-1]-start) if i else None,
                             nextReceivedFromWriteUs=int(received[i+1]-start) if i+1 < len(ends) else None,
                             sampleOverlapUs=int(overlap.sum()))
    return dict(blocks=len(ends), samplesUs=samples.tolist(),
                maxSampleUs=int(max(samples[:, 1]-samples[:, 0])))


def first_completion(marks, completion, reply):
    # 段末进度和后继首块回执是不同消息，不能假定先后。
    if (len(marks) != 6 or len(completion) != 3 or marks[0] <= 0 or
            any(a > b for a, b in zip(marks, marks[1:] + completion[:1]))):
        raise ValueError('Invalid first completion order')
    return [t-reply['sentUs'] for t in marks]


def completion_overlap(times, sent, dispatch):
    # 终态断言中含异步等待，只统计区间交集，不能直接当作 CPU 耗时。
    if (times.shape != (COUNT, 3) or np.any(np.diff(times.ravel()) < 0)
            or dispatch < sent):
        raise ValueError('Invalid completion timeline')
    start, checked, end = times.T
    def overlap(a, b):
        return int(np.maximum(0, np.minimum(b, dispatch)-np.maximum(a, sent)).sum())
    return dict(checkUs=overlap(start, checked), enqueueUs=overlap(checked, end))


def reply_cpu(app, replies):
    # 发送前和分派后的 CPU 采样各用两次墙钟包围，扣除采样窗口得到保守下界。
    start, cpu0, sent = replies[:, 1:4].T
    dispatch, cpu1, end = app[:, 6:9].T
    if (not np.array_equal(app[:, 5], replies[:, 0]) or np.any(cpu0 < 0) or
            np.any(cpu1 < cpu0) or np.any(start > sent) or np.any(sent > dispatch)
            or np.any(dispatch > end)):
        raise ValueError('Invalid thread clock or reply pairing')
    elapsed = dispatch-sent
    cpu = cpu1-cpu0
    margin = end-dispatch + sent-start + 2
    return [dict(waitUs=int(t), cpuMinUs=int(max(0, c-m)), cpuMaxUs=int(min(t, c+1)),
                 sampleSpanUs=int(m-2)) for t, c, m in zip(elapsed, cpu, margin)]


def app_delivery(blocks, app, windows, replies=None, clocks=None, *, report=None, track_handoffs=False):
    # 混排样本为单声道 S16，每个文件独立建解码器。首块可能提前解码。
    ends, received, accepted = blocks.T
    keys, sizes, ack, callback, submit = app[:, :5].T
    first = np.diff(ends, prepend=0)
    boundary = (ends-first) % FRAMES == 0
    if (not np.array_equal(first*2, sizes) or np.any(callback > submit)
            or np.any(submit > received) or np.any(ack > callback)
            or not np.array_equal(ack == 0, boundary)
            or not np.array_equal(keys[1:] != keys[:-1], boundary[1:])
            or np.any((ack[1:] < accepted[:-1]) & ~boundary[1:])):
        raise ValueError('Inconsistent application delivery timings')

    if replies is not None:
        ids, sent = replies.T
        dispatched = app[:, 6]
        if (not np.array_equal(ids, app[:, 5]) or np.any(np.diff(ids, prepend=0) <= 0)
                or np.any(accepted > sent) or np.any(sent > dispatched)
                or np.any((dispatched[:-1] > ack[1:]) & ~boundary[1:])):
            raise ValueError('Inconsistent decoded write replies')

    def timing(i):
        stages = {}
        if replies is not None and not boundary[i]:
            j = i-1
            stages = dict(acceptToSendUs=int(sent[j]-accepted[j]),
                          sendToDispatchUs=int(dispatched[j]-sent[j]),
                          dispatchToAckUs=int(ack[i]-dispatched[j]))
        if clocks is not None and not boundary[i]:
            stages['replyCpu'] = clocks[i-1]
        return dict(**stages, blockStart=int(ends[i]-first[i]),
                    acceptToAckUs=None if boundary[i] else int(ack[i]-accepted[i-1]),
                    ackToCallbackUs=None if boundary[i] else int(callback[i]-ack[i]),
                    callbackToSubmitUs=int(submit[i]-callback[i]),
                    submitToWorkerUs=int(received[i]-submit[i]))

    for w in windows:
        i = int(np.searchsorted(ends, w['submitted'], side='right'))
        w['application'] = timing(i)
        if i+1 < len(ends):
            w['nextApplication'] = timing(i+1)
    # 即使不在最慢五条内，也保留首个后继段从首块接纳到第二块到达的全程。
    if report is not None:
        second = int(np.searchsorted(ends, FRAMES, side='right')) + 1
        if second < len(ends) and not boundary[second]:
            report['firstSuccessorDelivery'] = timing(second)
        if track_handoffs:
            starts = np.flatnonzero(boundary)[1:]
            if (len(starts) != COUNT-1 or starts[-1]+1 >= len(ends)
                    or np.any(boundary[starts+1])):
                raise ValueError('Missing second decoder block')
            report['handoffs'] = np.column_stack(
                (ends[starts], accepted[starts], received[starts+1])).tolist()
    same = np.flatnonzero(~boundary)
    delays = received[same]-accepted[same-1]
    return [timing(i) for i in same[np.argsort(delays)[-5:][::-1]]]


def handoff_credits(events, handoffs, capacity):
    # 输出环与已提交帧共用容量，累计归还量至少要覆盖首块末尾减容量。
    targets = np.array([row[0]-capacity for row in handoffs])
    credit = np.searchsorted(events[:, 4], targets)
    if np.any(targets <= 0) or np.any(credit == len(events)):
        raise ValueError('Missing handoff credit')
    result = []
    for (pos, accepted, received), target, i in zip(handoffs, targets, credit):
        stamp = int(events[i, 17])
        if stamp > accepted or events[i, 0]:
            raise ValueError('Invalid handoff credit order')
        result.append([int(target), stamp, int(events[i, 4])])
    return result


def credit_crossings(trace, total):
    # 首次回收越过段界时，前段完成可能唤醒上游。用同段中点的回收作对照。
    start, collect, end, sent, played = trace.T[:5]
    result = {}
    for name, shift in [('boundary', 0), ('middle', FRAMES//2)]:
        marks = np.arange(FRAMES, total, FRAMES) + shift
        idx = np.searchsorted(played, marks)
        if not len(idx):
            continue
        # 允许回收当轮未提交，计到本轮结束后首次新增提交。
        nxt = np.searchsorted(sent, sent[idx], side='right')
        if np.any(nxt >= len(sent)):
            raise ValueError('No refill after credit crossing')
        values = dict(collect=collect[idx]-start[idx], refill=end[idx]-collect[idx],
                      between=start[idx+1]-end[idx], nextWrite=end[nxt]-end[idx])
        def summary(v):
            return dict(medianUs=float(np.median(v)), p95Us=int(np.sort(v)[(len(v)*95-1)//100]),
                        maxUs=int(v.max()), over5ms=int(np.count_nonzero(v > 5000)))
        worst = int(np.argmax(values['nextWrite']))
        i = idx[worst]
        result[name] = dict(count=len(idx), **{k: summary(v) for k, v in values.items()},
                            worst=dict(mark=int(marks[worst]), played=int(played[i]),
                                       sent=int(sent[i]), betweenUs=int(values['between'][worst]),
                                       pumps=int(nxt[worst]-i)))
    return result


def pump_report(path, extra, reference, ms, native=False):
    trace = np.fromfile(path, dtype=np.int64).reshape(-1, 8)
    unaligned = []
    windows = pump_windows(trace, extra, len(reference), ms*48, reference, unaligned=unaligned)
    # 逐轮保留提交位置不变期间的回收与合并状态，最后一行是下一次补写。
    for window in windows:
        sent = window['submitted']
        first, after = np.searchsorted(trace[:, 3], [sent, sent+1])
        window['refills'] = [
            dict(elapsedUs=int(trace[i, 2]-trace[first, 2]),
                 credit=int(trace[i, 4]-trace[i-1, 4]) if i else int(trace[i, 4]),
                 held=int(trace[i, 6]), pending=bool(trace[i, 7]))
            for i in range(max(first, after-16), after+1)]
    delivery = {}
    if native:
        events = np.loadtxt(path.with_name('native.txt'), dtype=np.int64, ndmin=2,
                            converters={0: lambda k: int(k in ('W', b'W'))})
        native_windows(events, windows, len(reference), ms*48)
        write_intervals(events, windows)
        for gap in unaligned:
            left = np.searchsorted(events[:, 3], gap['earliest'])
            right = np.searchsorted(events[:, 3], gap['pos'], side='right')
            gap['nativeBoundaries'] = np.unique(events[left:right, 3]).tolist()
        if os.environ.get('FLOW_SERVER_RESULTS'):
            with Path(os.environ['SA_PRIVATE_TIMES']).open() as lines:
                server_windows(lines, events, windows)
        blocks = np.fromfile(path.with_name('blocks.bin'), dtype=np.int64).reshape(-1, 3)
        samples = np.array(json.loads(path.with_name('samples.json').read_text()), dtype=np.int64)
        delivery = delivery_report(blocks, samples.reshape(-1, 2), windows, len(reference))
        delivery['longIntervals'] = long_intervals(events)
        delivery['creditCrossings'] = credit_crossings(trace, len(reference))
        app = path.with_name('delivery.bin')
        cpu = path.with_name('delivery_cpu.bin')
        if cpu.exists():
            timings = np.fromfile(cpu, dtype=np.int64).reshape(-1, 9)
            replies = np.fromfile(path.with_name('reply_cpu.bin'), dtype=np.int64).reshape(-1, 4)
            clocks = reply_cpu(timings, replies)
            completion = path.with_name('completions.json')
            if completion.exists():
                times = np.array(json.loads(completion.read_text()), dtype=np.int64).reshape(-1, 3)
                successor = int(np.searchsorted(blocks[:, 0], FRAMES, side='right'))
                for i, clock in enumerate(clocks):
                    if clock['waitUs'] >= 3000 or i == successor:
                        clock.update(completion_overlap(times, replies[i, 3], timings[i, 6]))
                delivery['firstCompletion'] = times[0].tolist()
                delivery['firstSuccessorReply'] = dict(
                    clocks[successor], sentUs=int(replies[successor, 3]))
                first = path.with_name('first.json')
                if first.exists():
                    delivery['firstFromReplyUs'] = first_completion(
                        json.loads(first.read_text()), delivery['firstCompletion'],
                        delivery['firstSuccessorReply'])
            delivery['slowestDeliveries'] = app_delivery(
                blocks, timings[:, :7], windows, replies[:, [0, 3]], clocks, report=delivery,
                track_handoffs=bool(os.environ.get('FLOW_SERVER_RESULTS')))
            if 'handoffs' in delivery:
                delivery['handoffCredits'] = handoff_credits(events, delivery['handoffs'], ms*48)
            delivery['replyCount'] = len(clocks)
            delivery['slowReplies'] = [dict(id=int(row[0]), blockEnd=int(block[0]), **clock)
                                       for row, block, clock in zip(replies, blocks, clocks)
                                       if clock['waitUs'] >= 3000]
        elif app.exists():
            replies = np.fromfile(path.with_name('replies.bin'), dtype=np.int64).reshape(-1, 2)
            timings = np.fromfile(app, dtype=np.int64).reshape(-1, 7)
            delivery['slowestDeliveries'] = app_delivery(blocks, timings, windows, replies)
    if unaligned:
        delivery['unaligned'] = unaligned
    return dict(**delivery, **pump_summary(trace), rounds=len(trace), windows=windows)


def server_ticks(stat):
    # comm 可能带空格或括号。仅计服务本进程的 utime 和 stime。
    fields = stat.rsplit(')', 1)[1].split()
    return int(fields[11]) + int(fields[12])


def client(bundle, ms, watermark, offset=0):
    refs = np.fromfile(bundle/'mixed.s16le', '<i2').reshape(3, FRAMES)
    refs = np.roll(refs, -offset, axis=0)
    deferred = os.environ.get('FLOW_DEFER_LOG') == '1'
    result = dict(count=COUNT, capacityMs=ms, formatOffset=offset, deferred=deferred)
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp)
        os.environ['TTS_FLOW_SOAK_RESULTS'] = tmp

        native = os.environ.get('TTS_FLOW_NATIVE_TRACE') == '1'
        if directory := os.environ.get('FLOW_SERVER_RESULTS'):
            if not native:
                raise ValueError('Server timings require native trace')
            result['serverId'] = os.getpid()
            os.environ['SA_PRIVATE_TIMES'] = str(Path(directory)/str(os.getpid()))

        def play():
            env = dict(os.environ, FLUTTER_TEST='true', LD_LIBRARY_PATH=str(bundle),
                       FLOW_MIXED_OFFSET=str(offset))
            if ms is None:
                env.pop('FLOW_SOAK_CAPACITY_MS', None)
                env['FLOW_DEFAULT_TIMING'] = '1'
            else:
                env['FLOW_SOAK_CAPACITY_MS'] = str(ms)
            if native:
                env.update(SA_TIMELINE=str(out/'native.txt'), SA_CODEC_TRACE='1')
            env.pop('FLOW_SOAK_WATERMARK_MS', None)
            if watermark is not None:
                env['FLOW_SOAK_WATERMARK_MS'] = str(watermark)
            stat = Path('/proc')/str(server.pid)/'stat'
            initial = server_ticks(stat.read_text())
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            result['startNs'] = time.monotonic_ns()
            proc = subprocess.run(headless_command(bundle, 'MIXED'), cwd=bundle, env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            result['stopNs'] = time.monotonic_ns()
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
            ticks = server_ticks(stat.read_text()) - initial
            result['serverCpuUs'] = round(ticks*1000000/os.sysconf('SC_CLK_TCK'))
            result['cpuUs'] = round(1e6*((after.ru_utime-before.ru_utime) +
                                         (after.ru_stime-before.ru_stime)))
            if proc.returncode or 'All tests passed!' not in proc.stdout:
                raise RuntimeError(proc.stdout[-3000:])
            result.update(check_progress(proc.stdout, ms, watermark, offset, deferred))

        def on_start():
            # 同一来宾墙钟。包括录音分块和比较开销，不作为扬声器延迟。
            result['observedUs'] = time.time_ns() // 1000

        with private_server(out, tmp, no_rewinds=True) as server:
            wave = capture_mixed(out, COUNT, play, refs=refs,
                                 on_start=on_start if ms is None or watermark is not None else None)
        if 'startedUs' in result and wave['start'] is not None:
            result['onsetUs'] = result['observedUs'] - result['startedUs']
            if not 0 < result['onsetUs'] <= result['elapsedMs'] * 1000:
                raise ValueError('Invalid monitor onset')
        result['wave'] = wave
        extra = [] if wave['passed'] else None
        if not wave['passed'] and wave['start'] is not None:
            pcm = np.fromfile(out/'monitor.s16le', '<i2').reshape(-1, 2)
            try:
                extra = gaps(pcm[wave['start']:], np.tile(refs.ravel(), COUNT//3))
                result.update(gap_summary(extra))
            except ValueError as error:
                result['unmatched'] = str(error)
        # 仅临时计时内核生成此文件。失败波形必须先确认只插入了静音。
        if (native or (out/'pump.bin').exists()) and extra is not None:
            result['pump'] = pump_report(out/'pump.bin', extra, np.tile(refs.ravel(), COUNT//3), ms, native)
    return result


def parallel(bundle, ms, watermark, stagger_ms=0, rotate=False):
    cmd = [sys.executable, '-B', __file__, str(bundle), '--capacity-ms', str(ms), '--client']
    if watermark is not None:
        cmd.extend(['--watermark-ms', str(watermark)])
    jobs = []
    for i in range(3):
        if i and stagger_ms:
            time.sleep(stagger_ms/1000)
        command = [*cmd, '--offset', str(i if rotate else 0)]
        jobs.append(subprocess.Popen(command, stdout=subprocess.PIPE, text=True))
    logs = [job.communicate()[0] for job in jobs]
    if any(job.returncode for job in jobs):
        raise RuntimeError('Incomplete Linux playback')
    rows = [json.loads(log) for log in logs]
    print(json.dumps(dict(commonMs=common_ms(rows), staggerMs=stagger_ms, clients=rows)), flush=True)
    return int(not all(r['wave']['passed'] for r in rows))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--capacity-ms', type=int, choices=(15, 20, 40, 120), default=40)
    mode.add_argument('--defaults', action='store_true', help='单路播放，使用播放器默认缓冲和水位')
    parser.add_argument('--watermark-ms', type=int)
    parser.add_argument('--stagger-ms', type=int, default=0, choices=(0, 200))
    parser.add_argument('--rotate', action='store_true')
    parser.add_argument('--offset', type=int, choices=(0, 1, 2), default=0, help=argparse.SUPPRESS)
    parser.add_argument('--prepare', action='store_true')
    parser.add_argument('--client', action='store_true')
    args = parser.parse_args()
    bundle = args.bundle.resolve()
    if args.watermark_ms is not None and not 0 < args.watermark_ms <= args.capacity_ms:
        parser.error('Watermark must be positive and within capacity')
    if os.environ.get('FLOW_DEFER_LOG') == '1' and os.environ.get('TTS_FLOW_NATIVE_TRACE') != '1':
        parser.error('Deferred progress requires a native trace')
    if args.prepare:
        prepare(bundle)
    elif sys.platform != 'linux':
        parser.error('Linux guest required')
    elif args.defaults:
        if (args.watermark_ms is not None or args.stagger_ms or args.rotate or args.client or args.offset
                or os.environ.get('TTS_FLOW_NATIVE_TRACE') == '1'):
            parser.error('Default playback requires a single uninstrumented player')
        row = client(bundle, None, None)
        print(json.dumps(row), flush=True)
        sys.exit(int(not row['wave']['passed']))
    elif args.client:
        print(json.dumps(client(bundle, args.capacity_ms, args.watermark_ms, args.offset)))
    else:
        sys.exit(parallel(bundle, args.capacity_ms, args.watermark_ms, args.stagger_ms, args.rotate))

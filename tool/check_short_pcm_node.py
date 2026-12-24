"""按原生输出代检查短句封口和 macOS 混音前节点回采。"""
import argparse
from bisect import bisect_left
import gzip
import json
from stream_audio_source import stream_audio_root
from pathlib import Path
import sys

sys.path.insert(0, str(stream_audio_root() / 'tool/m6'))
from scheduler_overlap import activity_points, common_intervals, inside
from sequence_timing import main_cpu, node_clock, render_timing


def timer_activity(lines, delays, writes, rendered, submits):
    """定时器交叠不代表整段停顿。统计严格位于交集内的执行记录。"""
    spans = {name: [(a, b) for source, a, b in delays if source == name]
             for name in ('main', 'pcm')}
    # 排除诊断构建在内容末尾追加的静音，以及设备打开到首个写入之间的准备。
    content = [(next(iter(writes.values()))[0], rendered[next(reversed(rendered))][1])]
    shared = common_intervals([*spans.values(), content], minimum=20000)
    points = activity_points([], lines)
    for received, entered, ack in writes.values():
        points['main'].extend((received, ack))
        points['pcm'].append(entered)
    points['pcm'].extend(submits.values())
    points['render'] = []
    for scheduled, callback, queued, finish in rendered.values():
        points['pcm'].extend((scheduled, queued, finish))
        points['render'].append(callback)
    points = {key: sorted(set(points[key])) for key in ('main', 'pcm', 'render')}
    longest = None
    active = 0
    for start, stop in shared:
        hits = inside(points, start, stop)
        times = [start, *sorted(t for group in hits.values() for t in group), stop]
        active += len(times) > 2
        left, right = max(zip(times, times[1:]), key=lambda pair: pair[1]-pair[0])
        if longest is None or right-left > longest['noRecordUs']:
            longest = dict(overlapUs=stop-start, noRecordUs=right-left,
                           fromUs=left, toUs=right,
                           counts={name: len(ts) for name, ts in hits.items()})
    return dict(overlaps=len(shared), withActivity=active, longest=longest)


def delayed_write(lines, writes, request_frames):
    delays = [line.split() for line in lines if line.startswith('PCM_RAW_DELAY ')]
    if not delays:
        return None
    if len(delays) != 1:
        raise ValueError('Repeated delayed write')
    _, end, start = delays[0]
    end, start = int(end), int(start)
    ends = list(writes)
    index = ends.index(end)
    offset = ends[index-1] if index else 0
    _, entered, ack = writes[end]
    if offset % (request_frames * 2) or not entered <= start <= ack - 66000:
        raise ValueError('Invalid delayed write offset or time')
    following = writes[ends[index+1]][0] if index+1 < len(ends) else None
    return dict(request=offset//(request_frames*2)+1, bytes=end-offset,
                waitUs=ack-start, nextReceiveUs=following-ack if following else None)


def slot_timing(lines, slots, frames, changes):
    """从可释放名额的段末回调到后继首写。主线程记录对应快照转发前的采样。"""
    ends, states, writes, holds = {}, {}, {}, {}
    for row in lines:
        fields = row.split()
        if row.startswith('PCM_RENDER '):
            first, count, _, callback, queued, finish = map(int, fields[1:])
            ends[first+count] = callback, queued, finish
        elif row.startswith('PCM_TIMING '):
            position, seen, main = map(int, fields[2:5])
            states.setdefault(position, []).append((seen, main))
        elif row.startswith('PCM_RAW '):
            end, size, received = map(int, fields[1:4])
            writes[end-size] = received
        elif row.startswith('PCM_SLOT_DELAY '):
            end, start, stop = map(int, fields[1:])
            if end in holds or stop <= start or end % frames:
                raise ValueError('Invalid queue delay')
            holds[end] = start, stop
    gaps = {c['frame']: c['zeros'] for c in changes}
    # 首个可接入请求的起点，使用句长和播放容量推算，不用写入分块长度。
    targets = {first-(slots-1)*frames for first in gaps
               if first % frames == 0 and first >= frames*slots}
    results = []
    last = max(ends)
    for end in sorted(targets | holds.keys()):
        callback, queued, finish = ends[end]
        delay = None
        if end in holds:
            start, stop = holds[end]
            if start != queued or stop > finish:
                raise ValueError('Queue delay outside rendering task')
            delay = stop-start
        first = end+(slots-1)*frames
        if first >= last:
            # 末尾也可能触发注入，但已没有等待该名额的后继。
            results.append(dict(boundary=end//frames, injectedUs=delay, request=None))
            continue
        deadline = ends[first][0]
        received = writes[first*2]
        updates = [(t, main) for t, main in states.get(end*1000000//48000, ())
                   if queued <= t <= finish]
        row = dict(boundary=end//frames, request=first//frames+1,
                   injectedUs=delay, callbackWindowUs=deadline-callback,
                   queueWaitUs=queued-callback, receiveMarginUs=deadline-received,
                   zeros=gaps.get(first, 0))
        if len(updates) == 1:
            seen, main = updates[0]
            row.update(queueToStateUs=seen-queued, stateToMainUs=main-seen,
                       mainToReceiveUs=received-main)
        results.append(row)
    return results


def correlate_render(lines, length, changes, *, request_frames):
    """用累计字节关联跨帧写入。相对前块回调的负值代表提前交付。"""
    summary = render_timing(lines, length, [])
    writes = {}
    rendered = {}
    submits = {}
    delays = []
    admissions = {}
    end = last_ack = 0
    for line in lines:
        if line.startswith('PCM_RAW '):
            limit, size, received, queued, ack = map(int, line.split()[1:])
            if (size <= 0 or limit != end + size
                    or not last_ack <= received <= queued <= ack):
                raise ValueError('Invalid PCM write trace')
            writes[limit] = received, queued, ack
            end, last_ack = limit, ack
        elif line.startswith('PCM_RENDER '):
            first, count, scheduled, callback, queued, finish = map(int, line.split()[1:])
            rendered[first] = scheduled, callback, queued, finish
        elif line.startswith('PCM_SUBMIT '):
            first, submitted = map(int, line.split()[1:])
            if first in submits:
                raise ValueError('Repeated PCM submit')
            submits[first] = submitted
        elif line.startswith('PCM_TIMING '):
            admitted, replied = map(int, line.split()[-2:])
            if admitted and replied:
                admissions.setdefault(replied, set()).add(admitted)
        elif line.startswith('PCM_DELAY '):
            _, source, start, stop = line.split()
            delays.append((source, int(start), int(stop)))
    if end * 1000000 != length * 96000 or submits.keys() != rendered.keys():
        raise ValueError('Incomplete write or submit trace')
    cpu = (main_cpu(lines, paging=True)
           if any(s.startswith('PCM_CPU ') for s in lines) else [])
    ends = list(writes)
    previous = None
    joins = {kind: dict(total=0, afterCallback=0, zeros=0, zerosAfterCallback=0)
             for kind in ('boundary', 'within')}
    by_frame = {change['frame']: change for change in changes}
    for first, (scheduled, callback, queued, finish) in rendered.items():
        if submits[first] < scheduled:
            raise ValueError('Invalid PCM submit clock')
        if previous is not None:
            group = joins['within' if first % request_frames else 'boundary']
            late = scheduled >= previous[0]
            silent = by_frame.get(first, {}).get('zeros', 0) > 0
            group['total'] += 1
            group['afterCallback'] += late
            group['zeros'] += silent
            group['zerosAfterCallback'] += silent and late
        if first in by_frame:
            idx = bisect_left(ends, (first + 1) * 2)
            received, entered, ack = writes[ends[idx]]
            if entered > scheduled or previous is None:
                raise ValueError('Invalid PCM handoff clock')
            prev_callback, prev_queue = previous
            preceding = writes[ends[idx-1]] if idx else None
            # 串行写入须等前一块回执。覆盖前块入队到回执，避免把这段等待漏掉。
            begin = min(prev_callback, preceding[1] if preceding else received)
            # 快照可能复用旧回执或记录了更新的接纳时间。仅用精确回执且位于该次
            # 写入处理范围内的唯一时间戳。未命中的不估算。
            admitted_to_ack = None
            if preceding:
                _, entry, reply = preceding
                matches = [t for t in admissions.get(reply, ()) if entry <= t <= reply]
                if len(matches) == 1:
                    admitted_to_ack = reply - matches[0]
            by_frame[first]['handoff'] = dict(
                previousAdmittedToAckUs=admitted_to_ack,
                previousEnteredToAckUs=preceding[2]-preceding[1] if preceding else None,
                previousAckToReceiveUs=received-preceding[2] if preceding else None,
                previousQueueWaitUs=prev_queue-prev_callback,
                receivedUs=received-prev_callback, enteredUs=entered-prev_callback,
                ackUs=ack-prev_callback, scheduledUs=scheduled-prev_callback,
                submittedUs=submits[first]-prev_callback,
                callbackSpacingUs=callback-prev_callback,
                mainSamples=[{k: v for k, v in row.items() if k != 'betweenDelays'}
                             for row in cpu if row['startUs'] < callback and row['endUs'] > begin],
                timerGapsUs=[[source, start-prev_callback, stop-prev_callback]
                             for source, start, stop in delays
                             if start < callback and stop > begin])
        previous = callback, queued
    if by_frame.keys() - rendered.keys():
        raise ValueError('Node gap inside a submitted buffer')
    return dict(summary, writes=len(writes), cpuSamples=len(cpu), joins=joins,
                delayed=delayed_write(lines, writes, request_frames),
                timers=timer_activity(lines, delays, writes, rendered, submits))


def check(lines, slots, *, pause_mode=3):
    samples = [json.loads(s.split('FLOW_SHORT ')[1]) for s in lines if 'FLOW_SHORT ' in s]
    events = [json.loads(s.split('FLOW_BUFFER ')[1]) for s in lines if 'FLOW_BUFFER ' in s]
    if not samples:
        raise ValueError('Missing request samples')
    last = samples[-1]
    if (any(row['slots'] != slots for row in events + samples)
            or last['bufferingSnapshots'] != len(events)
            or sum(last['depths']) != last['completed']):
        raise ValueError('Incomplete request trace')
    # 旧记录没有阶段字段，保留逐帧结论，不推断其起播或交接状态。
    phases = last.get('bufferingByPhase')
    if phases is not None or any('phase' in event for event in events):
        counts = dict(startup=0, boundary=0, rebuffer=0)
        for event in events:
            phase = event.get('phase')
            if phase not in counts or (phase == 'startup' and (
                    event.get('request') != 1 or event.get('completed') != 0
                    or event.get('positionUs') != 0)):
                raise ValueError('Invalid buffering phase')
            counts[phase] += 1
        if phases != counts:
            raise ValueError('Incomplete buffering phases')
    duration = last['ms'] * 1000
    generations = []
    starts = [i for i, s in enumerate(lines) if s.startswith('PCM_TIMING buffering 0 ')]
    for start, end in zip(starts, starts[1:] + [len(lines)]):
        group = lines[start:end]
        tap, = [s for s in group if s.startswith('PCM_TAP ')]
        resume, = [s for s in group if s.startswith('PCM_RESUME ')]
        if (tap != f'PCM_TAP full {sum(s.startswith("PCM_NODE ") for s in group)}'
                or not resume.startswith(f'PCM_RESUME {pause_mode} ')):
            raise ValueError('Missing tap buffers or incorrect pause policy')
        states = [s.split() for s in group if s.startswith('PCM_TIMING ')]
        length = int(states[-1][2])
        if states[-1][1] != 'buffering' or length <= 0 or length % duration:
            raise ValueError('Missing terminal PCM boundary')
        result = node_clock(group, length, [], measure_span=True)
        if any(s.startswith(('PCM_RENDER ', 'PCM_SUBMIT ', 'PCM_RAW ')) for s in group):
            result['render'] = correlate_render(
                group, length, result['outsideGaps'], request_frames=last['ms'] * 48)
            result['slots'] = slot_timing(group, slots, last['ms']*48, result['outsideGaps'])
        result['warmStarts'] = int(resume.split()[2])
        expired = [int(s.split()[1]) for s in group if s.startswith('PCM_EXPIRED ')]
        if expired:
            result['expired'], = expired
        result['requests'] = length // duration
        result['maxMainDelayUs'] = max(int(s[4])-int(s[3]) for s in states)
        generations.append(result)
    if sum(g['requests'] for g in generations) != last['completed']:
        raise ValueError('Missing PCM generations')
    spans = [g['contentSpanUs'] for g in generations]
    return dict(slots=slots, events=events, generations=generations,
                bufferingByPhase=phases,
                playbackBuffering=None if phases is None else phases['boundary'] + phases['rebuffer'],
                restartIntervalsUs=[b[0]-a[1] for a, b in zip(spans, spans[1:])],
                continuous=len(generations) == 1 and generations[0]['continuous'])


def analyze(lines, *, pause_mode=3):
    reports = []
    for slots in (2, 3):
        start, = [i for i, s in enumerate(lines) if f'short PCM with {slots} playback slots' in s]
        end = next(i for i in range(start+1, len(lines))
                   if 'short PCM with ' in lines[i] or '(tearDownAll)' in lines[i])
        reports.append(check(lines[start:end], slots, pause_mode=pause_mode))
    return reports


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path', type=Path)
    parser.add_argument('--delay-request', type=int, help='核对每组唯一的延迟请求编号')
    parser.add_argument('--pause-mode', type=int, choices=(3, 4), default=3)
    parser.add_argument('--queue-stride', type=int, help='要求每隔指定帧数注入队列延迟，0 表示对照组')
    args = parser.parse_args()
    path = args.path
    with (gzip.open if path.suffix == '.gz' else open)(path, 'rt') as source:
        reports = analyze(source.read().splitlines(), pause_mode=args.pause_mode)
    if args.delay_request is not None:
        for report in reports:
            delayed = [g['render']['delayed'] for g in report['generations']]
            if len(delayed) != 1 or not delayed[0] or delayed[0]['request'] != args.delay_request:
                parser.error('Expected one generation with a delay at the specified request')
    if args.queue_stride is not None:
        for report in reports:
            if len(report['generations']) != 1 or args.queue_stride < 0:
                parser.error('Expected one generation and a non-negative queue stride')
            generation, = report['generations']
            total = generation['frames']
            frames = total // generation['requests']
            actual = [row['boundary']*frames for row in generation['slots']
                      if row['injectedUs'] is not None]
            expected = list(range(args.queue_stride, total+1, args.queue_stride)) if args.queue_stride else []
            if actual != expected or args.queue_stride > total:
                parser.error('Unexpected delayed queue boundaries')
    print(json.dumps(reports, indent=2))
    sys.exit(0 if all(r['continuous'] and not r['playbackBuffering'] for r in reports) else 1)

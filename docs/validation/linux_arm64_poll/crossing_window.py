"""将 repeat 的设备归还记录与每组三句的两处波形缺口配对。"""
import json
from pathlib import Path
import re
import sys


def parse_window(line):
    header, ordinal, total, size, count, submit, accepted, overflow, *raw = line.split()
    total, size, count, submit, accepted, overflow = map(
        int, (total, size, count, submit, accepted, overflow))
    if (header != 'CROSS' or total != 55296 or size not in (2304, 3840)
            or overflow or not 1 <= count <= 128 or len(raw) != count
            or not 0 <= submit <= accepted):
        raise ValueError('Invalid or incomplete three-request window')

    last_end, last_returned, last_drain = 0, 46080, 0
    empty = None
    for i, poll in enumerate(raw):
        start, end, returned, before, drained, read, sink = map(int, poll.split(','))
        if (not last_end <= start <= end <= submit
                or not last_returned <= returned <= 50688 or returned % 4
                or not last_drain <= before <= drained <= returned
                or (returned == 50688) != (drained == 50688)
                or read < -1 or sink < -1):
            raise ValueError(f'Invalid device sample {i}')
        if i == 0:
            cross, remaining = end, (50688 - returned) // 4
        if empty is None and drained == 50688:
            empty = dict(poll=i, afterCrossUs=end-cross, beforePoll=before == drained,
                         beforeSubmitUs=submit-end)
        last_end, last_returned, last_drain = end, returned, drained
    return dict(group=int(ordinal), polls=count, remainingFrames=remaining, submitUs=submit-cross,
                writeUs=accepted-submit, firstBytes=size, empty=empty)


def summarize(log, groups=12):
    # 每个延迟配置单独启动一次 Flutter，先输出播放器日志再打印所有波形。
    rows = []
    pending = []
    passes = 0
    pattern = r'secondDelayMs=(\d+) group=(\d+) joinFrames=(\d+) insideFrames=(\d+)'
    for line in log.splitlines():
        if line.startswith('CROSS '):
            row = parse_window(line)
            if row['group'] != len(pending) or len(pending) >= groups:
                raise ValueError('Unexpected device group')
            pending.append(row)
        elif 'All tests passed!' in line:
            passes += 1
        elif line.startswith('secondDelayMs='):
            match = re.fullmatch(pattern, line)
            if not match:
                raise ValueError('Invalid wave record')
            delay, group, join, inside = map(int, match.groups())
            batch, index = divmod(len(rows), groups)
            if (batch >= 2 or passes != batch + 1 or (delay, group) != (14*batch, index)
                    or len(pending) != groups-index):
                raise ValueError('Device and wave records are not aligned')
            rows.append(dict(delayMs=delay, joinFrames=join,
                             insideFrames=inside, **pending.pop(0)))
    if len(rows) != 2*groups or pending or passes != 2:
        raise ValueError('Incomplete repeat log')
    return rows


if __name__ == '__main__':
    print(json.dumps(summarize(Path(sys.argv[1]).read_text()), indent=2))

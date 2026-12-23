"""从单次 soak3 的探针日志提取所有提前排空和回采缺口，保留相邻轮询时序。"""
import json
import re
import sys
from pathlib import Path


def summarize(log, count=2400):
    headers = re.findall(r'^SHORT rows=(\d+) unknown=(\d+)(?: polls=(\d+))?$', log, re.M)
    waves = re.findall(r'^\{"seams":.*$', log, re.M)
    if len(headers) != 1 or len(waves) != 1 or 'All tests passed!' not in log:
        raise ValueError('Expected one successful playback trace and one wave report')
    n, unknown, polls = headers[0]
    wave = json.loads(waves[0])
    rows = [list(map(int, line.split()[1:])) for line in log.splitlines() if line.startswith('SEG ')]
    if (int(n) != count or len(rows) != count or wave['seams'] != count - 1 or
            any(len(r) != 8 or r[0] != i or not 0 <= r[1] <= r[2] <= r[3]
                or not 0 <= r[4] <= r[3] or r[5] not in (0, 1)
                for i, r in enumerate(rows, 1))):
        raise ValueError('Incomplete or invalid segment trace')
    gaps = {int(k): v for k, v in wave['gapsAfter'].items()}
    if any(not 0 < k < count or v <= 0 for k, v in gaps.items()):
        raise ValueError('Invalid gap index or length')
    events = []
    for i, row in enumerate(rows[:-1], 1):
        following = rows[i]
        if following[1] < row[2] or following[3] < row[3]:
            raise ValueError('Nonmonotonic playback')
        # 同轮归还多句时，仅最后一句可能是耗尽队列的接缝。
        empty = bool(row[5] and following[1] >= row[3])
        if empty or i in gaps or row[6]:
            events.append(dict(after=i, silenceFrames=gaps.get(i, 0), empty=empty,
                               returnedToWriteUs=following[1]-row[3],
                               # 记录本次和前两句的首次写入、封口及归还时序。
                               context=rows[max(0, i-3):i+1]))
    return dict(seams=count-1, polls=int(polls) if polls else None,
                unknownUnderflows=int(unknown), events=events)


if __name__ == '__main__':
    print(json.dumps(summarize(Path(sys.argv[1]).read_text()), indent=2))

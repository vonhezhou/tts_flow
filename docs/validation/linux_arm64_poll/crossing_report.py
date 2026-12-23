"""复核 240、24、24 ms 三段播放中，第二处接缝与提交顺序的关系。"""
import csv
from collections import defaultdict
from pathlib import Path


ROOT = Path(__file__).parent
RUNS = {'cursor': 3, 'clocks': 3, 'long-clocks': 6, 'refresh': 6, 'pace': 6}
FIRST = 11520 * 4
SECOND = 12672 * 4


def classify(crossed, first, second, submit):
    if not FIRST <= crossed <= SECOND or crossed % 4:
        raise ValueError('Invalid crossing position')
    if not 0 < first < second or submit < first or submit == second:
        raise ValueError('Ambiguous stage order')
    if crossed == SECOND:
        return 'drained at crossing'
    if submit < second:
        return 'submitted before second chunk'
    return 'submitted after second chunk'


def summarize(root=ROOT):
    counts = defaultdict(list)
    with (root / 'stages.csv').open() as source:
        stages = csv.DictReader(source)
        for name, runs in RUNS.items():
            with (root / (name + '.csv')).open() as source_rows:
                rows = csv.DictReader(source_rows)
                for i in range(runs * 16):
                    key = (str(i // 16), str(i % 16))
                    row = next(rows, None)
                    stage = next(stages, None)
                    if (not row or not stage or stage['trace'] != name
                            or any((r['run'], r['group']) != key for r in (stage, row))):
                        raise ValueError(f'Missing or misordered record {name} {key}')
                    first, second, submit = (int(stage[k]) for k in
                                             ('firstUs', 'secondUs', 'submitUs'))
                    if submit != int(row['handoffUs']):
                        raise ValueError(f'Inconsistent submit time {name} {key}')
                    crossed = int(row['crossedBytes'])
                    label = classify(crossed, first, second, submit)
                    gap = int(row['joinFrames'])
                    if gap < 0 or int(row['insideFrames']) != 0:
                        raise ValueError(f'Unexpected waveform {name} {key}')
                    counts[label].append(gap)
                    if gap:
                        print(name, *key, 'gapFrames', gap, 'remainingFrames',
                              (SECOND - crossed) // 4, 'firstUs', first,
                              'secondUs', second, 'submitUs', submit)
                if next(rows, None) is not None:
                    raise ValueError(f'Extra rows in {name}')
        if next(stages, None) is not None:
            raise ValueError('Extra stage rows')
    for label, values in counts.items():
        print(label, 'gaps', sum(v > 0 for v in values), '/', len(values))


if __name__ == '__main__':
    summarize()

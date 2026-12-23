"""核对 Linux 来宾调度快照和波形结果。"""
from pathlib import Path
from statistics import mean, median


def fields(line, prefix):
    if not line.startswith(prefix):
        raise ValueError(line)
    pairs = [field.split('=') for field in line[len(prefix):].split()]
    values = {key: int(value) for key, value in pairs}
    if not values or len(values) != len(pairs):
        raise ValueError(line)
    return values


def summarize(lines):
    results = {'PRIOR': [], 'AHEAD3': []}
    for index in range(10):
        modes = list(results)
        if index % 2:
            modes.reverse()
        for mode in modes:
            start = f'PAIR {index} {mode} '
            pair = next(lines)
            if not pair.startswith(start):
                raise ValueError(pair)
            gap = int(pair[len(start):])
            before = fields(next(lines), 'WAKE start ')
            after = fields(next(lines), 'WAKE end ')
            if before.keys() != after.keys() or any(after[k] < v for k, v in before.items()):
                raise ValueError(f'Inconsistent task snapshots: {pair}')
            cost = fields(next(lines), 'COST ')
            timing = next(lines)
            if (cost.pop('bytes') != 55296 or not timing.startswith('LOOKAHEAD limit=3 ')
                    or ' peakPendingBytes=2304 ' not in timing):
                raise ValueError(f'Inconsistent workload: {pair}')
            results[mode].append(dict(gap=gap, wakeups=sum(after.values()) - sum(before.values()),
                                      **cost))
    if list(lines) != ['EXIT=0']:
        raise ValueError('Expected clean guest shutdown after 20 captures')
    for mode, rows in results.items():
        print(mode, 'gaps', sum(row['gap'] > 0 for row in rows))
        for key in ('wakeups', 'cpuUs', 'wallUs', 'polls'):
            values = [row[key] for row in rows]
            print(key, 'mean', mean(values), 'median', median(values),
                  'range', min(values), max(values))
    for key in ('wakeups', 'cpuUs', 'wallUs', 'polls'):
        diffs = [b[key] - a[key] for a, b in zip(results['PRIOR'], results['AHEAD3'])]
        print(key, 'paired differences', diffs, 'mean', mean(diffs))


if __name__ == '__main__':
    summarize(iter(Path(__file__).with_name('pairs.txt').read_text().splitlines()))

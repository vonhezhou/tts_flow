"""本地文件引擎混排回采。用独立解码 PCM 生成同一时长的连续转换参考。"""
import json
import os
from stream_audio_source import stream_audio_root
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
AUDIO = stream_audio_root()
sys.path.insert(0, str(AUDIO / 'tool/pcm_sequence'))
from linux_wave import private_server, recording
from pulse_client_play import gap_evidence, locate_gaps, write_intervals
from pulse_production import fixtures, queue_diagnostic, reference, runner, save_failure


def check(command, cwd, env):
    result = subprocess.run(command, cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=45)
    if result.returncode or 'All tests passed!' not in result.stdout:
        raise RuntimeError(result.stdout[-2000:])


def inspect_trace(rows, result, active):
    if not rows or any(len(row) != 19 for row in rows):
        raise ValueError('Missing source trace')
    if rows[-1][3:5] != [result['target']] * 2 or rows[-1][18] != result['source']:
        raise ValueError('Incomplete output or source credit')
    capacity = (result['capacityUs'] or 500000) * 48000 // 1000000
    pending = [row[18] - min(result['source'], row[4]*160//147) for row in rows]
    if min(pending) < 0 or max(pending) > capacity:
        raise ValueError('Invalid scheduled source frames')
    events = [row[:17] for row in rows]
    windows = locate_gaps(events, result['gaps'] or [], [])
    for window in windows:
        window['evidence'] = gap_evidence(window)
        window['intervals'] = write_intervals(window)
    replies = sum(row[12] >= 0 for row in events)
    if active and not replies:
        raise ValueError('Missing service replies')
    return dict(peakScheduled=max(pending), windows=windows, replies=replies,
                writes=sum(row[0] == 'W' for row in rows))


def main(out):
    passed = True
    with tempfile.TemporaryDirectory() as root:
        tmp = Path(root)
        fixtures(tmp)
        with private_server(tmp, root, no_rewinds=True, fixed_rates=True, disable_shm=True):
            subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=converted',
                            'format=s16le', 'rate=44100', 'channels=2', 'norewinds=true'], check=True,
                           stdout=subprocess.DEVNULL)
            subprocess.run(['pactl', 'set-default-sink', 'converted'], check=True)
            env = dict(os.environ, CLIENT_ROOT=root, PULSE_SINK='converted',
                       CLIENT_FILES='a.mp3,a.aac,a.ogg', CLIENT_RATE='48000',
                       CLIENT_CHANNELS='2', CLIENT_CAPACITY_US='')
            command = runner(env, out.parent)
            check(command, AUDIO/'example', env)
            source = (tmp/'expected.pcm').read_bytes()
            expected = reference(out, source)
            first = next(i for i in range(0, len(expected), 4) if any(expected[i:i+4]))
            for capacity in (None, 120000, 20000):
                env['CLIENT_CAPACITY_US'] = str(capacity or '')
                trace = tmp / f'flow-{capacity}.trace'
                if '--trace' in sys.argv:
                    env.update(SA_TIMELINE=str(trace), SA_CODEC_TRACE='1')
                (tmp/'flow.json').unlink(missing_ok=True)
                with recording(tmp, 'flow', sink='converted', rate=44100):
                    check([*command[:-1], 'tool/pulse_codec_test.dart'],
                          ROOT/'packages/tts_flow_flutter', env)
                raw = (tmp/'flow.s16le').read_bytes()
                offset = next((i for i in range(0,len(raw),4) if any(raw[i:i+4])), -4) - first
                gaps, trailing = queue_diagnostic(raw, offset, expected)
                exact = (offset >= 0 and raw[offset:offset+len(expected)] == expected
                         and not any(raw[offset+len(expected):]) and trailing >= 8820)
                result = dict(capacityUs=capacity, positionsUs=json.loads((tmp/'flow.json').read_text()),
                              source=len(source)//4, target=len(expected)//4, gaps=gaps,
                              contentMatches=gaps is not None, trailing=trailing, exact=exact)
                if '--trace' in sys.argv:
                    rows = []
                    for line in trace.read_text().splitlines():
                        kind, *values = line.split()
                        rows.append([kind, *map(int, values)])
                    result.update(inspect_trace(rows, result, env.get('SA_SERVICE_TRACE') == 'active'))
                if not exact:
                    result['artifacts'] = save_failure(out, source, raw, expected, result).name
                print(json.dumps(result), flush=True)
                passed &= exact
    return int(not passed)


if __name__ == '__main__':
    sys.exit(main(Path(sys.argv[1]).resolve()))

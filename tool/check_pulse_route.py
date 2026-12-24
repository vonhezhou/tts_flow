"""Exercise TtsFlow with an isolated PulseAudio service and local PCM."""
from contextlib import ExitStack, nullcontext
import base64
import json
from itertools import product
import math
import os
from stream_audio_source import stream_audio_root
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
AUDIO = stream_audio_root()
SIGNALS = AUDIO / 'tool/m6/results/2026-12-22/pulse/signal9600/signals.json'
sys.path.insert(0, str(AUDIO / 'tool/pcm_sequence'))
from linux_wave import private_server, recording, wait_for


def check_soak_wave(path, count):
    # 独立重建单段 440 Hz 参考，只定位一次起点。逐段读文件，不累积整场 PCM。
    reference = b''.join(struct.pack('<h', round(16384*math.sin(2*math.pi*440*i/48000)))*2
                         for i in range(14400))
    with path.open('rb') as audio:
        while block := audio.read(len(reference)):
            first = next((i for i, value in enumerate(block) if value), None)
            if first is not None:
                # 首帧两声道均为零，第二帧左声道低字节非零。
                offset = audio.tell()-len(block)+first-4
                if offset < 0 or offset % 4:
                    raise ValueError('Missing or misaligned first frame')
                audio.seek(offset)
                break
        else:
            raise ValueError('Missing PCM signal')
        for index in range(count):
            actual = audio.read(len(reference))
            if actual != reference:
                byte = next((i for i, (a, b) in enumerate(zip(actual, reference)) if a != b),
                            len(actual))
                raise ValueError(f'PCM mismatch at request {index+1}, frame {byte//4}')
        while block := audio.read(len(reference)):
            if len(block) % 4 or any(block):
                raise ValueError('Unexpected audio after final request')
    return dict(frames=count*14400, seams=count-1, leadingFrames=offset//4,
                trailingFrames=(path.stat().st_size-offset-count*len(reference))//4)


def capture_mixed(out, count, play, *, refs=None, on_start=None):
    import numpy as np
    from pulse_signal import FRAMES, Timeline, capture_timeline, decode

    if refs is None:
        files = json.loads(SIGNALS.read_text())
        refs = [decode(dict(audio=files[key])) for key in ('MP3', 'ADTS', 'OGG')]
    if len(refs) != 3 or any(len(ref) != FRAMES or not np.any(ref) for ref in refs):
        raise ValueError('Invalid encoded reference')
    reference = np.concatenate(refs).astype(np.int32)
    record = bool(os.environ.get('TTS_FLOW_SOAK_RESULTS'))
    if not record and on_start is None:
        return capture_timeline(out, Timeline(reference, count), play)

    # 压力测试失败时保留双声道原始数据，后续能区分插入静音和缺帧。
    class RecordedTimeline(Timeline):
        def add(self, block):
            waiting = self.start is None
            if raw is not None:
                raw.write(block.astype('<i2').tobytes())
            super().add(block)
            if waiting and self.start is not None and on_start is not None:
                on_start()

    path = out/'monitor.s16le'
    with path.open('xb') if record else nullcontext() as raw:
        result = capture_timeline(out, RecordedTimeline(reference, count), play)
    if record and result['passed']:
        path.unlink()
    return result


def check_prefix_route(run):
    import numpy as np
    from decoded_wave import decode, ffmpeg
    from pulse_signal import FRAMES, Timeline, capture_timeline

    # 独立编码两种等长信号，错播前段不能靠相同时长通过。
    rng = np.random.default_rng(997)
    files, refs = {}, []
    for name in ('first', 'next'):
        samples = np.repeat(rng.integers(-4000, 4000, FRAMES // 8), 8).astype('<i2')
        audio = ffmpeg(samples.tobytes(), '-f', 's16le', '-ar', '48000', '-ac', '1',
                       '-i', 'pipe:0', '-c:a', 'libopus', '-b:a', '96k', '-f', 'ogg')
        files[name] = base64.b64encode(audio).decode()
        refs.append(decode(dict(audio=files[name])).astype(np.int32))
    if (any(len(ref) != FRAMES or not np.any(ref) for ref in refs)
            or np.max(np.abs(refs[0] - refs[1])) <= 2):
        raise ValueError('Invalid or indistinguishable Ogg references')
    for cancel in (False, True):
        with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
            out = Path(tmp)
            signals = out / 'signals.json'
            signals.write_text(json.dumps(files))
            subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=old',
                            'rate=48000', 'channels=2', 'norewinds=true'], check=True)
            subprocess.run(['pactl', 'set-default-sink', 'old'], check=True)
            # 默认录音源会随默认播放端点迁移，固定后再分别回采两个端点。
            subprocess.run(['pactl', 'set-default-source', 'sequence.monitor'], check=True)
            expected = refs[1:] if cancel else refs
            timeline = Timeline(np.concatenate(expected), len(expected))
            with recording(out, 'old', sink='old'):
                report = capture_timeline(
                    out, timeline, lambda: run('--dart-define=PULSE_PREFIX=true',
                                              f'--dart-define=FLOW_SIGNALS={signals}',
                                              f'--dart-define=CANCEL_PREFIX={str(cancel).lower()}'))
            old = (out / 'old.s16le').read_bytes()
            print(json.dumps(dict(cancel=cancel, oldSilent=not any(old), **report)), flush=True)
            if not report['passed'] or any(old):
                raise ValueError('Unexpected audio after partial Ogg header')


def lookahead_gap(reference, raw, short_ms=0):
    # 只允许第二、三段之间插入整帧静音。首尾额外静音来自监视器。
    last_size = (short_ms or 300) * 192
    boundary = (240 if short_ms else 600) * 192 + last_size
    if (len(reference) != boundary + last_size or len(raw) % 4 or
            not any(reference[:boundary]) or not any(reference[boundary:])):
        raise ValueError('Unexpected reference or monitor size')
    return monitor_gaps(raw, [reference[:boundary], reference[boundary:]])[0]


def monitor_gaps(raw, parts):
    # 各段必须连续完整，只有指定接缝和监视器首尾允许整帧静音。
    pos = 0
    gaps = []
    for part in parts:
        start = raw.find(part, pos)
        if (not any(part) or len(part) % 4 or start < pos or start % 4
                or any(raw[pos:start])):
            raise ValueError('Missing, reordered or changed PCM')
        gaps.append((start - pos) // 4)
        pos = start + len(part)
    if len(raw) % 4 or any(raw[pos:]):
        raise ValueError('Unexpected monitor tail')
    return gaps[1:]


def short_parts(first, count):
    for serial in range(first, first + count):
        yield b''.join(struct.pack('<hh', frame, serial) for frame in range(1, 1153))


def short_gaps(raw, count, *, first=1):
    parts = short_parts(first, count)
    return {i: gap for i, gap in enumerate(monitor_gaps(raw, parts), 1) if gap}


def active_pcm(raw, channels):
    # 仅去掉录音设备首尾的整帧静音，保留内部缺口及所有声道。
    width = channels * 2
    if not raw or len(raw) % width or not any(raw):
        raise ValueError('Missing or misaligned converted audio')
    start = (len(raw)-len(raw.lstrip(b'\0'))) // width * width
    end = (len(raw.rstrip(b'\0')) + width-1) // width * width
    return raw[start:end]


def tail_report(plain, short_pad, long_pad, channels):
    # 同一输入只改变结尾静音。禁止平移对齐或把对照差异用于修改播放内容。
    reference, short, long = (active_pcm(raw, channels) for raw in (plain, short_pad, long_pad))
    if short != long or not short.startswith(reference):
        raise ValueError('Padded controls differ or changed the original prefix')
    tail = short[len(reference):]
    peak = max((abs(s[0]) for s in struct.iter_unpack('<h', tail)), default=0)
    return dict(extraActiveFrames=len(tail)//(channels*2), extraPeak=peak)


def client_reference(out, cancel):
    # 生产路径已在客户端连续转换。用独立的离线程序一次转换整段，验证末帧。
    source = AUDIO / 'tool/pcm_sequence/pulse_client_tail.c'
    flags = subprocess.check_output(
        ['pkg-config', '--cflags', '--libs', 'libswresample', 'libavutil'], text=True)
    program = out / 'reference'
    subprocess.run(['cc', str(source), *flags.split(), '-o', program], check=True)
    pcm = b''.join(short_parts(5, 2) if cancel else short_parts(4, 3))
    size = ((len(pcm)//4*147+159)//160)*4
    a, b = [subprocess.run([program, '4096', 'flush'], input=pcm+bytes(n*4),
                           capture_output=True, check=True).stdout[:size] for n in (256, 512)]
    if len(a) != size or a != b or not any(a[-4:]):
        raise ValueError('Unstable offline conversion reference')
    return a


def direct_route(out, rate, channels, cancel, pad=0):
    pcm = b''.join(short_parts(5, 2) if cancel else short_parts(4, 3))
    with recording(out, 'direct', sink='replacement', rate=rate, channels=channels):
        subprocess.run(['pacat', '--playback', '--device=replacement', '--raw', '--format=s16le',
                        '--rate=48000', '--channels=2', '--latency-msec=40'], input=pcm+bytes(4*pad), check=True)
    return (out/'direct.s16le').read_bytes()


def verify_route_format(rate, channels):
    sinks = subprocess.check_output(['pactl', 'list', 'short', 'sinks'], text=True)
    formats = {row[1]: row[3] for row in (line.split('\t') for line in sinks.splitlines())}
    if formats != dict(sequence='s16le 2ch 48000Hz', replacement=f's16le {channels}ch {rate}Hz'):
        raise ValueError(f'Unexpected runtime formats: {formats}')


def monitor_bindings():
    rows = subprocess.check_output(['pactl', 'list', 'short', 'source-outputs'], text=True)
    bindings = dict(line.split('\t')[:2] for line in rows.splitlines())
    if len(bindings) != 2 or len(set(bindings.values())) != 2:
        raise ValueError(f'Expected two distinct monitor sources, got {bindings}')
    return bindings


def check_ogg_route(run):
    # 用同端点的独立播放作参考，避免把不同转换器的舍入误差归到路由恢复。
    for (target, origin), shared in product([('replacement', 'sequence'), ('sequence', 'replacement')], (True, False)):
        captures = []
        for switch in (False, True):
            with tempfile.TemporaryDirectory() as tmp, private_server(
                    Path(tmp), tmp, no_rewinds=True, fixed_rates=True, disable_shm=True):
                out = Path(tmp)
                subprocess.run(['pactl', 'load-module', 'module-null-sink',
                                'sink_name=replacement', 'format=s16le', 'rate=44100',
                                'channels=2', 'norewinds=true'], check=True)
                subprocess.run(['pactl', 'set-default-sink', origin if switch else target], check=True)
                subprocess.run(['pactl', 'set-default-source', target+'.monitor'], check=True)
                os.environ.update(FLOW_TARGET=target, FLOW_SWITCH_DEFAULT=str(int(switch)),
                                  FLOW_SHARED=str(int(shared)))
                with recording(out, 'sequence'), recording(
                        out, 'replacement', sink='replacement', rate=44100):
                    before = monitor_bindings()
                    verify_route_format(44100, 2)
                    run('--dart-define=FLOW_OGG_ROUTE=true', f'--dart-define=FLOW_SIGNALS={SIGNALS}')
                    verify_route_format(44100, 2)
                    if monitor_bindings() != before:
                        raise ValueError('Monitor moved during Ogg recovery')
                if any((out / f'{origin}.s16le').read_bytes()) != switch:
                    raise ValueError('Unexpected original endpoint activity')
                captures.append(active_pcm((out / f'{target}.s16le').read_bytes(), 2))
        reference, recovered = captures
        print(json.dumps(dict(target=target, shared=shared, referenceFrames=len(reference)//4,
                              recoveredFrames=len(recovered)//4, equal=reference == recovered)), flush=True)
        if reference != recovered:
            raise ValueError('Recovered Ogg differs from isolated playback')


def check_three_route(original, replacement, *, switch_default, cancel=False,
                      rate=48000, channels=2, direct=None):
    # 第一句最多 400 ms。暂停点取决于实际调度，只允许截断尾部。
    if not original or not replacement or len(original) % 4 or len(replacement) % (2*channels):
        raise ValueError('Missing or misaligned monitor')
    frames = struct.iter_unpack('<hh', original)
    start = next((i for i, frame in enumerate(frames) if frame != (0, 0)), None)
    if start is None:
        raise ValueError('Missing original playback')
    end = start
    while end < len(original)//4 and struct.unpack_from('<hh', original, 4*end)[1] == 1:
        if struct.unpack_from('<h', original, 4*end)[0] != end-start+1:
            raise ValueError('Original prefix is not continuous')
        end += 1
    if not 0 < end-start < 19200:
        raise ValueError('Expected a partial first request')
    remaining = original[4*end:]
    silent, resumed = (remaining, replacement) if switch_default else (replacement, remaining)
    if any(silent):
        raise ValueError('Audio on inactive output')
    count = 2 if cancel else 3
    result = dict(switchDefault=switch_default, cancelWaiter=cancel, rate=rate,
                  channels=channels, originalFrames=end-start, inputFrames=count*1152)
    if switch_default and (rate, channels) != (48000, 2):
        expected = active_pcm(direct, channels)
        actual = active_pcm(resumed, channels)
        result.update(directFrames=len(expected)//(2*channels),
                      recoveredFrames=len(actual)//(2*channels))
        if expected != actual:
            mismatch = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b),
                            min(len(expected), len(actual)))
            raise ValueError(f'Conversion mismatch at frame {mismatch//(2*channels)}: {result}')
        return result
    if short_gaps(resumed, count, first=5 if cancel else 4):
        raise ValueError('Silence between recovered requests')
    return dict(result, recoveredFrames=count*1152)


def group_gaps(ref, raw, groups):
    if len(ref) != 55296 or groups < 1:
        raise ValueError('Expected groups of 240 + 24 + 24 ms of stereo PCM')
    # 等上组全部完成后才入队下一组。组间静音仍校验内容，但不计入组内接缝。
    gaps = monitor_gaps(raw, [ref[:50688], ref[50688:52992], ref[52992:]] * groups)
    return list(zip(gaps[::3], gaps[1::3]))


def check_mixed_pressure(run):
    trace = os.environ.get('TTS_FLOW_TRACE_RENDER') == '1'
    ring = os.environ.get('TTS_FLOW_RING_LIBRARY')
    failures = []
    samples = [1 + (i * 317) % 8191 for i in range(1152 * 3)]
    expected = b''.join(struct.pack('<hh', s, s) for s in samples)
    for capacity, guard in product((8192, 16384), (False, True) if trace else (True,)):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out/'pcm.raw').write_bytes(struct.pack('<3456h', *samples))
            os.environ.update(FLOW_INPUT_CAPACITY=str(capacity), FLOW_GUARD_MONITOR=str(int(guard)))
            if ring:
                os.environ['FLOW_RING_REPORT'] = str(out/'ring.txt')
            if trace:
                os.environ['FLOW_NULL_RENDER'] = str(out/'render.s16le')
            with private_server(out, tmp, no_rewinds=True, disable_shm=True), recording(out, 'mixed'):
                run('--dart-define=FLOW_MIXED_PRESSURE=true')
            report = dict(capacity=capacity, guard=guard)
            if ring:
                row, = (out/'ring.txt').read_text().splitlines()
                limit, peak, fed, consumed, discarded, joined, polled = map(int, row.split())
                read, accepted, pending = map(int, (out/'provider.txt').read_text().split())
                report['ring'] = dict(peak=peak, fed=fed, consumed=consumed,
                                      discarded=discarded, joinStatus=joined, polledFrames=polled)
                report['upstream'] = dict(read=read, accepted=accepted, peakPending=pending)
                if not (limit == peak == capacity and 0 < discarded <= peak and
                        joined == 0 and polled > 0 and
                        fed == consumed + discarded and accepted <= fed < accepted + 997 and
                        0 < read - accepted <= pending <= 1994):
                    failures.append((capacity, guard, 'ring'))
            for name in (('mixed', 'render') if trace else ('mixed',)):
                raw = (out/f'{name}.s16le').read_bytes()
                start = next((i for i in range(0, len(raw), 4) if any(raw[i:i+4])), len(raw))
                end = next((i+4 for i in range(len(raw)-4, -1, -4) if any(raw[i:i+4])), 0)
                actual = raw[start:end]
                offsets = [actual.find(expected[i:i+4608]) for i in range(0, len(expected), 4608)]
                diff = next((i//4 for i,(x,y) in enumerate(zip(actual,expected)) if x!=y), None)
                exact = actual == expected and len(raw)%4 == 0
                report[name] = dict(frames=len(actual)//4, firstDiff=diff, exact=exact,
                                    starts=[i//4 for i in offsets], suffix=expected.endswith(actual))
                # 直接恢复时监视器可能漏掉首批，必须由同轮空输出的渲染数据验收。
                if not exact and (name == 'render' or guard or not actual or
                                  len(raw)%4 or not expected.endswith(actual)):
                    failures.append((capacity, guard, name))
            print(json.dumps(report), flush=True)
    if failures:
        raise ValueError(f'Unexpected retained PCM: {failures}')


def check_same_sink(command, bundle, cancel):
    from pulse_format import load, sink

    lib = load(str(bundle / 'libstream_audio_linux.so'))
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp), tmp, rate=44100, no_rewinds=True):
        out = Path(tmp)
        env = dict(os.environ, FLOW_SWITCH_DEFAULT='0', FLOW_SAME_FORMAT_CHANGE='1',
                   FLOW_CANCEL_WAITER=str(int(cancel)))
        log = out / 'flutter.log'
        with log.open('wb') as output, subprocess.Popen(
                command, stdout=output, stderr=subprocess.STDOUT, env=env) as client:
            try:
                wait_for(client, (out / 'paused').exists, 'Writer did not pause')
                before = sink()
                # 先由无数据的新连接协商采样率。提前启动监听会阻止端点变频。
                other = lib.sa_connect()
                if not other:
                    raise RuntimeError('Missing second connection')
                try:
                    if lib.sa_play(other, 48000, 2):
                        raise RuntimeError('Cannot negotiate alternate rate')
                    after = sink()
                    if (before[:2] != after[:2] or before[2] != 's16le 2ch 44100Hz' or
                            after[2] != 's16le 2ch 48000Hz'):
                        raise RuntimeError((before, after))
                    wait_for(client, (out / 'failed').exists, 'Missing paused failures')
                finally:
                    lib.sa_disconnect(other)
                with recording(out, 'resumed'):
                    (out / 'ready').touch()
                    if client.wait(timeout=15) or sink() != after:
                        raise RuntimeError('Recovery failed or sink changed again')
            finally:
                if client.poll() is None:
                    client.kill()
                    client.wait()
                print(log.read_text(), flush=True)
        if 'All tests passed!' not in log.read_text():
            raise RuntimeError('Missing Flutter recovery result')
        count = 2 if cancel else 3
        raw = (out / 'resumed.s16le').read_bytes()
        if short_gaps(raw, count, first=5 if cancel else 4):
            raise ValueError('Silence between recovered requests')
        print(json.dumps(dict(before=before, after=after, cancelWaiter=cancel,
                              recoveredFrames=count*1152)), flush=True)


def main():
    os.environ['STREAM_AUDIO_ROOT'] = str(AUDIO)
    command = ['flutter']
    options = []
    if sys.platform == 'darwin':
        # 直接启动 Flutter 工具，保留宿主临时编译的 Linux 动态库搜索路径。
        sdk = Path(os.environ['FLUTTER_ROOT']) / 'bin/cache'
        command = [sdk / 'dart-sdk/bin/dart', sdk / 'flutter_tools.snapshot']
        library = AUDIO / 'build/validation/pcm_sequence/libdesktop_sequence.dylib'
        if os.environ.get('TTS_FLOW_MIXED_PRESSURE') == '1' and os.environ.get('TTS_FLOW_RING_LIBRARY'):
            library = Path(os.environ['TTS_FLOW_RING_LIBRARY']).resolve(strict=True)
        options.append(f'--dart-define=STREAM_AUDIO_DESKTOP_TEST_LIBRARY={library}')
    app = ROOT / 'packages/tts_flow_flutter'
    bundle = os.environ.get('TTS_FLOW_PULSE_BUNDLE')
    if bundle:
        from linux_wave import headless_command
        if sys.platform != 'linux':
            raise ValueError('TTS_FLOW_PULSE_BUNDLE requires Linux')
        bundle = Path(bundle).resolve()

    def test_command(*defines):
        if bundle:
            # 每种编译期参数必须对应独立内核，不能退回普通控制测试。
            modes = {
                (): 'CONTROL',
                ('--dart-define=FLOW_ROUTE_THREE=true',): 'ROUTE3',
                ('--dart-define=FLOW_SHORT_SOAK=true',): 'SOAK3',
                ('--dart-define=PULSE_WAVE=true',): 'STEREO',
                ('--dart-define=PULSE_WAVE=true', '--dart-define=PULSE_MONO=true'): 'MONO',
                ('--dart-define=PULSE_RESTART=true',): 'RESTART',
                ('--dart-define=PULSE_REMOVE=true',): 'REMOVE',
                ('--dart-define=PULSE_LOOKAHEAD=2',): 'AHEAD2',
                ('--dart-define=PULSE_LOOKAHEAD=3',): 'AHEAD3',
            }
            if defines not in modes:
                raise ValueError(f'No precompiled route kernel for {defines}')
            return ['env', 'FLUTTER_TEST=true', f'LD_LIBRARY_PATH={bundle}',
                    *headless_command(bundle, modes[defines])]
        return [*command, 'test', '--no-pub', '-r', 'expanded', *options, *defines,
                'tool/pulse_route_test.dart']

    def run(*defines):
        if not bundle:
            subprocess.run(test_command(*defines), cwd=app, check=True)
            return
        measure = defines == ('--dart-define=FLOW_SHORT_SOAK=true',)
        if measure:
            import resource
            import time
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            start = time.monotonic_ns()
        result = subprocess.run(test_command(*defines), cwd=app, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)
        if measure:
            stop = time.monotonic_ns()
            after = resource.getrusage(resource.RUSAGE_CHILDREN)
            print(json.dumps(dict(startNs=start, stopNs=stop,
                                  userUs=round((after.ru_utime-before.ru_utime)*1e6),
                                  systemUs=round((after.ru_stime-before.ru_stime)*1e6))))
        print(result.stdout, flush=True)
        result.check_returncode()
        if 'All tests passed!' not in result.stdout:
            raise RuntimeError('Missing Flutter test result')

    lookahead = os.environ.get('TTS_FLOW_LOOKAHEAD')
    if lookahead == 'route-format':
        if not bundle:
            raise ValueError('Set TTS_FLOW_PULSE_BUNDLE to the Linux route3 bundle')
        for cancel in (False, True):
            check_same_sink(test_command('--dart-define=FLOW_ROUTE_THREE=true'), bundle, cancel)
        return
    if lookahead == 'route3':
        cases = [(switch, 48000, 2) for switch in (False, True)]
        cases += [(True, 48000, 1), (True, 44100, 2), (True, 44100, 1)]
        for (switch_default, rate, channels), cancel in product(cases, (False, True)):
            with tempfile.TemporaryDirectory() as tmp, private_server(
                    Path(tmp), tmp, no_rewinds=True, fixed_rates=True):
                out = Path(tmp)
                subprocess.run(['pactl', 'load-module', 'module-null-sink',
                                'sink_name=replacement', 'format=s16le', f'rate={rate}',
                                f'channels={channels}', 'norewinds=true'], check=True)
                subprocess.run(['pactl', 'set-default-sink', 'sequence'], check=True)
                # 默认录音源不能跟随旧输出迁移，否则两份回采都会收到恢复后的内容。
                subprocess.run(['pactl', 'set-default-source', 'replacement.monitor'], check=True)
                os.environ['FLOW_SWITCH_DEFAULT'] = str(int(switch_default))
                os.environ['FLOW_CANCEL_WAITER'] = str(int(cancel))
                verify_route_format(rate, channels)
                direct = None
                if (rate, channels) != (48000, 2):
                    direct = direct_route(out, rate, channels, cancel)
                with recording(out, 'original'), recording(
                        out, 'new', sink='replacement', rate=rate, channels=channels):
                    before = monitor_bindings()
                    run('--dart-define=FLOW_ROUTE_THREE=true')
                    if monitor_bindings() != before:
                        raise ValueError('Monitor moved during output change')
                    verify_route_format(rate, channels)
                client = (rate, channels) == (44100, 2)
                reference = client_reference(out, cancel) if client else direct
                result = check_three_route((out/'original.s16le').read_bytes(),
                                           (out/'new.s16le').read_bytes(),
                                           switch_default=switch_default, cancel=cancel,
                                           rate=rate, channels=channels, direct=reference)
                if client:
                    result['offlineFrames'] = result.pop('directFrames')
                    result['directFrames'] = len(active_pcm(direct, channels))//4
                if rate != 48000:
                    short = direct_route(out, rate, channels, cancel, pad=32)
                    long = direct_route(out, rate, channels, cancel, pad=64)
                    result.update(tail_report(direct, short, long, channels))
                print(json.dumps(result), flush=True)
        return
    if lookahead == 'soak3':
        with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
            with recording(Path(tmp), 'short'):
                run('--dart-define=FLOW_SHORT_SOAK=true')
            gaps = short_gaps((Path(tmp) / 'short.s16le').read_bytes(), 2400)
            print(json.dumps(dict(seams=2399, gapsAfter=gaps)), flush=True)
            if gaps:
                raise ValueError('Silence between short requests')
        return
    if lookahead in ('tail', 'repeat'):
        groups = 12 if lookahead == 'repeat' else 1
        third_pcm = os.environ.get('FLOW_PREFETCH_THIRD_PCM') == '1'
        failures = []
        for delay in ([0, 14] if groups > 1 else [14]):
            os.environ.update(FLOW_SHORT_MS='24', FLOW_DELAY_MS='120',
                              FLOW_SECOND_DELAY_MS=str(delay), FLOW_GROUPS=str(groups))
            with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
                out = Path(tmp)
                with recording(out, 'ahead'):
                    run('--dart-define=PULSE_LOOKAHEAD=3')
                ref = (out / 'reference.raw').read_bytes()
                raw = (out / 'ahead.s16le').read_bytes()
                for group, (join, inside) in enumerate(group_gaps(ref, raw, groups)):
                    print(f'secondDelayMs={delay} group={group} joinFrames={join} insideFrames={inside}')
                    if inside or ((delay == 0 or third_pcm) and join):
                        failures.append((delay, group, join, inside))
        if failures:
            raise ValueError(f'Unexpected gaps (delay, group, join, inside): {failures}')
        return
    if lookahead in ('1', 'short'):
        cases = [(0, 450)] if lookahead == '1' else [
            (96, 0), (96, 160), (96, 480), (24, 120),
        ]
        results = {}
        for short_ms, delay_ms in cases:
            gaps = []
            os.environ.update(FLOW_SHORT_MS=str(short_ms), FLOW_DELAY_MS=str(delay_ms),
                              FLOW_SECOND_DELAY_MS='0', FLOW_GROUPS='1')
            for limit in (2, 3):
                with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
                    out = Path(tmp)
                    with recording(out, 'ahead'):
                        run(f'--dart-define=PULSE_LOOKAHEAD={limit}')
                    gap = lookahead_gap((out / 'reference.raw').read_bytes(),
                                        (out / 'ahead.s16le').read_bytes(), short_ms)
                    gaps.append(gap)
                    print(f'shortMs={short_ms} delayMs={delay_ms} limit={limit} '
                          f'gapFrames={gap} gapMs={gap / 48:.3f}', flush=True)
            results[short_ms, delay_ms] = gaps
        for (short_ms, delay_ms), gaps in results.items():
            # 有意超过两段总时长的负对照必须仍能检出缺口。
            expected = [delay_ms > (short_ms or 300),
                        delay_ms > (240 + short_ms if short_ms else 900)]
            if [gap > 0 for gap in gaps] != expected:
                raise ValueError(f'Unexpected join for {short_ms=} {delay_ms=}: {results}')
        return
    if os.environ.get('TTS_FLOW_MIXED_PRESSURE') == '1':
        check_mixed_pressure(run)
        return

    if os.environ.get('TTS_FLOW_SUSPENDED_WAVE') == '1':
        for move in (False, True):
            with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
                subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=old',
                                'rate=48000', 'channels=2', 'norewinds=true'], check=True)
                subprocess.run(['pactl', 'set-default-sink', 'old'], check=True)
                subprocess.run(['pactl', 'set-default-source', 'sequence.monitor'], check=True)
                report = capture_mixed(Path(tmp), 3, lambda: run(
                    '--dart-define=PULSE_SUSPENDED_WAVE=true', f'--dart-define=FLOW_SIGNALS={SIGNALS}',
                    f'--dart-define=MOVE_INPUT={str(move).lower()}'))
                print(json.dumps(dict(move=move, **report)), flush=True)
                if not report['passed']:
                    raise ValueError('Unexpected PCM after suspended route change')
        return

    if os.environ.get('TTS_FLOW_OGG_ROUTE') == '1':
        check_ogg_route(run)
        return
    if os.environ.get('TTS_FLOW_PULSE_PREFIX') == '1':
        check_prefix_route(run)
        return

    if 'TTS_FLOW_PULSE_SOAK' in os.environ:
        count = int(os.environ['TTS_FLOW_PULSE_SOAK'])
        if count < 20 or count % 20:
            raise ValueError('TTS_FLOW_PULSE_SOAK must be a positive multiple of 20')
        define = f'--dart-define=FLOW_REQUESTS={count}'
        footprint = os.environ.get('TTS_FLOW_FOOTPRINT')
        if footprint and (count < 40 or not os.access(footprint, os.X_OK)):
            raise ValueError('Footprint sampling requires an executable and at least 40 requests')
        vm = os.environ.get('TTS_FLOW_VM') == '1'
        wave = os.environ.get('TTS_FLOW_WAVE') == '1'
        mixed = os.environ.get('TTS_FLOW_MIXED') == '1'
        if mixed:
            if count % 3:
                raise ValueError('Mixed playback needs complete three-file cycles')
            options.append(f'--dart-define=FLOW_SIGNALS={SIGNALS}')
        if vm and (sys.platform != 'darwin' or not footprint):
            raise ValueError('VM sampling requires macOS and TTS_FLOW_FOOTPRINT')
        with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
            if vm:
                probe = Path(tmp) / 'flow_vm.dylib'
                subprocess.run(['clang', '-Wall', '-Werror', '-dynamiclib',
                                ROOT / 'tool/flow_vm_macos.c', '-o', probe], check=True)
                options.append(f'--dart-define=FLOW_VM_LIBRARY={probe}')
            if footprint and os.environ.get('TTS_FLOW_SOAK_RESULTS'):
                out = Path(os.environ['TTS_FLOW_SOAK_RESULTS'])
                out.mkdir()
            else:
                out = Path(tempfile.mkdtemp(prefix='flow-soak-')) if footprint else Path(tmp)
            if footprint:
                print(f'Flow soak logs: {out}', flush=True)

            def play():
                if not footprint:
                    return run(define)
                from pulse_memory import monitor
                with (out / 'flutter.log').open('w') as log, subprocess.Popen(
                        test_command(define), cwd=app, stdout=log, stderr=subprocess.STDOUT) as client:
                    monitor(client, out, Path(footprint).resolve())

            if mixed and wave:
                summary = capture_mixed(out, count, play)
            else:
                with recording(Path(tmp), 'soak') if wave else nullcontext():
                    play()
                if wave:
                    summary = check_soak_wave(Path(tmp) / 'soak.s16le', count)
            if wave:
                (out / 'wave.json').write_text(json.dumps(summary, indent=2) + '\n')
                print(json.dumps(summary))
            if footprint:
                from flow_memory_report import report
                result = report(out, count, require_vm=vm, expected_mixed=mixed)
                (out / 'report.json').write_text(json.dumps(result, indent=2) + '\n')
            if mixed and wave and not summary['passed']:
                raise ValueError('Mixed capture mismatch')
        return

    with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, fixed_rates=True):
        subprocess.run(['pactl', 'load-module', 'module-null-sink',
                        'sink_name=replacement', 'rate=44100', 'channels=2'], check=True)
        subprocess.run(['pactl', 'set-default-sink', 'sequence'], check=True)
        run()
    with tempfile.TemporaryDirectory() as tmp, private_server(Path(tmp), tmp, no_rewinds=True):
        out = Path(tmp)
        with recording(out, 'flow'):
            run('--dart-define=PULSE_WAVE=true')
        check_wave((out / 'reference.raw').read_bytes(), (out / 'flow.s16le').read_bytes())
    with tempfile.TemporaryDirectory() as tmp, private_server(
            Path(tmp), tmp, no_rewinds=True, fixed_rates=True):
        out = Path(tmp)
        subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=mono',
                        'format=s16le', 'rate=48000', 'channels=1', 'norewinds=true'], check=True)
        subprocess.run(['pactl', 'set-default-sink', 'sequence'], check=True)
        with recording(out, 'mono', sink='mono', channels=1):
            run('--dart-define=PULSE_WAVE=true', '--dart-define=PULSE_MONO=true')
        check_wave((out / 'reference.raw').read_bytes(), (out / 'mono.s16le').read_bytes(), mono=True)
    check_recovery(test_command('--dart-define=PULSE_RESTART=true'), app,
                   remove_sink=False, headless=bool(bundle))
    check_recovery(test_command('--dart-define=PULSE_REMOVE=true'), app,
                   remove_sink=True, headless=bool(bundle))


def check_recovery(command, app, *, remove_sink, headless=False):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as service:
        out = Path(tmp)
        service.enter_context(private_server(out, tmp))
        log = out / 'recovery.log'
        with log.open('w') if headless else nullcontext() as output:
            client = subprocess.Popen(command, cwd=app, stdout=output,
                                      stderr=subprocess.STDOUT if headless else None)
        try:
            wait_for(client, (out / 'paused').exists, 'Writer did not pause')
            if remove_sink:
                # 只移除本测试创建的唯一空输出，保留同一服务和连接。
                modules = subprocess.check_output(['pactl', 'list', 'short', 'modules'], text=True)
                module, = [line.split()[0] for line in modules.splitlines()
                           if line.split()[1] == 'module-null-sink']
                subprocess.run(['pactl', 'unload-module', module], check=True)
                if subprocess.check_output(['pactl', 'list', 'short', 'sinks']).strip():
                    raise RuntimeError('Expected no sinks')
            else:
                service.close()
            wait_for(client, (out / 'offline').exists, 'Missing offline failure')
            if remove_sink:
                subprocess.run(['pactl', 'load-module', 'module-null-sink', 'sink_name=sequence',
                                'format=s16le', 'rate=48000', 'channels=2', 'norewinds=true'],
                               check=True)
            else:
                service.enter_context(private_server(out, tmp, no_rewinds=True))
            with recording(out, 'recovered'):
                (out / 'ready').touch()
                if client.wait(timeout=15):
                    raise RuntimeError('Recovery test failed')
        finally:
            if client.poll() is None:
                client.terminate()
                client.wait(timeout=5)
            if headless:
                print(log.read_text(), flush=True)
        if headless and 'All tests passed!' not in log.read_text():
            raise RuntimeError('Missing Flutter recovery result')
        check_wave((out / 'reference.raw').read_bytes(), (out / 'recovered.s16le').read_bytes())


def check_wave(reference, raw, *, mono=False):
    # 只允许完整波形外有静音，不单独移动各段或对齐左右声道。
    width = 4
    if mono:
        # 正弦波两声道相同，单声道混音后原始采样值应保持不变。
        samples = memoryview(reference).cast('h')
        if samples[::2] != samples[1::2]:
            raise ValueError('Expected identical channel samples')
        reference = samples[::2].tobytes()
        width = 2
    start = raw.find(reference)
    if (len(reference) != 57600 * width or not any(reference) or len(raw) % width or start < 0 or start % width or
            any(raw[:start]) or any(raw[start + len(reference):])):
        raise ValueError('Unexpected PCM or incomplete monitor recording')
    print('Matched 57600', 'mono' if mono else 'stereo', 'frames across three requests')


if __name__ == '__main__':
    main()

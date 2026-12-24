"""私有 PulseAudio 单流中断对照。两段有标记的 100 ms 单声道 PCM。"""
import json
import os
from stream_audio_source import stream_audio_root
from pathlib import Path
import struct
import sys
import tempfile
import time

from linux_wake import queue_samples

sys.path.insert(0, str(stream_audio_root() / 'tool/pcm_sequence'))
from linux_wave import private_server, recording
from pulse_control import load


def control(lib):
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp)
        trace = out/'server.txt'
        os.environ['SA_PRIVATE_TIMES'] = str(trace)
        with private_server(out, tmp, no_rewinds=True), recording(out, 'control'):
            handle = lib.sa_connect()
            if not handle:
                raise RuntimeError('Connection failed')
            try:
                if lib.sa_play(handle, 48000, 1):
                    raise RuntimeError('Cannot start mono PCM')
                for marker in (3210, -4321):
                    if marker < 0:
                        time.sleep(.025)
                    data = struct.pack('<h', marker)*4800
                    if lib.sa_write(handle, data, len(data)):
                        raise RuntimeError('Cannot submit PCM')
                    due = time.monotonic()+3
                    left = len(data)
                    while left:
                        n = lib.sa_collect(handle)
                        if not 0 <= n <= left or time.monotonic() >= due:
                            raise RuntimeError('Missing PCM receipt')
                        left -= n
                        if left:
                            time.sleep(.001)
            finally:
                lib.sa_disconnect(handle)
        raw = (out/'control.s16le').read_bytes()
        first, second = [struct.pack('<hh', n, n)*4800 for n in (3210, -4321)]
        start, end = raw.find(first), raw.find(second)
        middle = raw[start+len(first):end]
        if (start < 0 or start % 4 or end % 4 or not middle or any(middle)
                or any(raw[:start]) or any(raw[end+len(second):])):
            raise ValueError('Missing markers or unexpected monitor content')
        with trace.open() as lines:
            empty, _, stats, fills = queue_samples(lines, 9600)
        print(json.dumps(dict(monitorFrames=len(middle)//4, empty=empty, stats=stats,
                              mixer=fills)), flush=True)
        if set(fills) != {4800} or fills[4800]['sinkFrames'] != len(middle)//4:
            raise ValueError('Mixer silence differs from capture')


if __name__ == '__main__':
    control(load(sys.argv[1]))

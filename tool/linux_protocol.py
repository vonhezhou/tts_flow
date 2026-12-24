"""生成私有 Linux PulseAudio 17.0 协议计时副本，不改动套接字和共享内存实现。"""
from stream_audio_source import stream_audio_root
from pathlib import Path
import sys

sys.path.insert(0, str(stream_audio_root() / 'tool/pcm_sequence'))
from pulse_protocol_trace import generate


def protocol(path):
    source = generate(path.read_bytes())
    # 沿用已有协议层事件，保留系统 libpulsecommon 中的 pstream。
    for old, new in [
        ('extern void sa_watch_playback(pa_pstream *p);',
         'static void sa_watch_playback(pa_pstream *p) { (void)p; }'),
        ('extern void sa_sample_pending(void);', 'static void sa_sample_pending(void) {}'),
        ('    if (r->n >= 65536) abort();',
         """    if (kind != 'R' && kind != 'Q' && kind != 'D' && kind != 'U' && kind != 'F' && kind != 'H') return;
    if (r->n >= 131072) abort();"""),
        ('rows[65536]', 'rows[131072]'),
        # 同采样率，F 是请求的单声道字节数，H 是下次成功取帧前累计的双声道字节数。
        ('''    if (pa_memblockq_peek(s->memblockq, chunk) < 0)
        return -1;

    chunk->length = PA_MIN(nbytes, chunk->length);''',
         '''    if (pa_memblockq_peek(s->memblockq, chunk) < 0) {
        sa_note(&sa_output, 'F', nbytes);
        return -1;
    }
    if (i->thread_info.underrun_for_sink)
        sa_note(&sa_output, 'H', i->thread_info.underrun_for_sink);

    chunk->length = PA_MIN(nbytes, chunk->length);'''),
    ]:
        if source.count(old) != 1:
            raise ValueError(f'Unexpected protocol probe at {old}')
        source = source.replace(old, new)
    return source


if __name__ == '__main__':
    print(protocol(Path(sys.argv[1])))

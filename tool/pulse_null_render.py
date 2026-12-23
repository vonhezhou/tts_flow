"""Instrument a private PulseAudio 17 null sink to compare render and monitor PCM."""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
call = '        pa_sink_render(u->sink, request_size, &chunk);'
if source.count(call) != 1:
    raise ValueError('Unexpected null sink render loop')
# 仅用于单个私有空输出。监视器可能晚于输出恢复，直接保留渲染结果作对照。
print(source.replace(call, call + r"""
        const char *path = getenv("FLOW_NULL_RENDER");
        if (path) {
            static FILE *capture;
            if (!capture) {
                capture = fopen(path, "wbx");
                pa_assert_se(capture);
            }
            const uint8_t *buffer = pa_memblock_acquire(chunk.memblock);
            pa_assert_se(fwrite(buffer + chunk.index, 1, chunk.length, capture) == chunk.length);
            pa_memblock_release(chunk.memblock);
            pa_assert_se(fflush(capture) == 0);
        }"""))

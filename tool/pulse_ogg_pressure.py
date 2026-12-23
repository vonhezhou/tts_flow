"""Generate a test-only Linux Ogg decoder with ring accounting for the Flow probe."""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
# 计数与读写共用原锁。工作线程退出后读取最终状态，释放后才落盘。
for old, new in [
    ('struct sa_ogg {', 'struct sa_ogg {\n  int peak, fed, consumed, polled;'),
    ('  s->count -= size;', '  s->count -= size;\n  s->consumed += size;'),
    ('    s->count += count;', '''    s->count += count;
    s->fed += count;
    if (s->count > s->peak) s->peak = s->count;'''),
    ('    result = s->frames;', '    result = s->frames;\n    s->polled += result;'),
    ('  pthread_join(s->worker, NULL);', '''  int joined = pthread_join(s->worker, NULL);
  int capacity = s->capacity, peak = s->peak, fed = s->fed;
  int consumed = s->consumed, discarded = s->count, polled = s->polled;'''),
    ('\n  free(s->ring); free(s);\n}', r"""
  free(s->ring); free(s);
  const char *path = getenv("FLOW_RING_REPORT");
  if (path) {
    FILE *out = fopen(path, "a");
    if (!out) abort();
    fprintf(out, "%d %d %d %d %d %d %d\n", capacity, peak, fed, consumed, discarded, joined, polled);
    fclose(out);
  }
}"""),
]:
    if source.count(old) != 1:
        raise ValueError(f'Unexpected Ogg implementation at {old!r}')
    source = source.replace(old, new)
print('#include <stdio.h>')
print(source)

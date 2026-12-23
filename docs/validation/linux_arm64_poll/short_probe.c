// 仅用于单流 2400 × 24 ms 测试。保留原有轮询，在关闭连接后统一输出。
#include <stdio.h>
#define sa_write normal_write
#define sa_collect normal_collect
#define sa_disconnect normal_disconnect
#include "pulse.c"
#undef sa_disconnect
#undef sa_write
#undef sa_collect

enum { count = 2400, bytes = 1152 * 4 };
static struct {
  long long first, end, returned, drained, underflow, submitted, previous_poll;
} segments[count];
static long long start, last_poll;
static int unknown, polls;

static void underflow(pa_stream *stream, void *data) {
  Output *o = data;
  int64_t index = pa_stream_get_underflow_index(stream);
  if (index <= 0 || index % bytes || index > count * bytes) {
    unknown++;
    return;
  }
  int i = index / bytes - 1;
  segments[i].underflow = monotonic_us() - start;
  segments[i].submitted = o->written;
}

int sa_write(Output *o, const uint8_t *pcm, int size) {
  if (!o->written) {
    start = monotonic_us();
    last_poll = 0;
    memset(segments, 0, sizeof segments);
    unknown = 0;
    pa_stream_set_underflow_callback(o->stream, underflow, o);
  }
  int first = o->written / bytes;
  if (first >= count || o->written + size > count * bytes) abort();
  if (!(o->written % bytes)) segments[first].first = monotonic_us() - start;
  int result = normal_write(o, pcm, size);
  if (result == 0 && !(o->written % bytes))
    segments[o->written / bytes - 1].end = monotonic_us() - start;
  return result;
}

int sa_collect(Output *o) {
  polls++;
  int before = o->returned / bytes;
  int result = normal_collect(o);
  long long now = monotonic_us() - start;
  for (int i = before; i < (int)(o->returned / bytes); i++) {
    segments[i].returned = now;
    segments[i].previous_poll = last_poll;
    if (o->drained >= (uint64_t)(i + 1) * bytes) segments[i].drained = 1;
  }
  last_poll = now;
  return result;
}

void sa_disconnect(Output *o) {
  int n = o->written / bytes;
  normal_disconnect(o);
  if (!n) return;
  fprintf(stderr, "SHORT rows=%d unknown=%d polls=%d\n", n, unknown, polls);
  for (int i = 0; i < n; i++)
    fprintf(stderr, "SEG %d %lld %lld %lld %lld %lld %lld %lld\n", i+1,
            segments[i].first, segments[i].end, segments[i].returned,
            segments[i].previous_poll, segments[i].drained,
            segments[i].underflow, segments[i].submitted);
}

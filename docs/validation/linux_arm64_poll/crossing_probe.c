// 仅用于单播放器 repeat 测试，48 kHz 双声道 s16，240 + 24 + 24 ms。
// 用本文件替代 pulse.c 编译。只在断开后打印，避免在接缝处执行日志 I/O。
#include <stdio.h>
#define sa_write normal_write
#define sa_collect normal_collect
#define sa_disconnect normal_disconnect
#include "pulse.c"
#undef sa_write
#undef sa_collect
#undef sa_disconnect

enum { first_end = 46080, second_end = 50688, max_polls = 128 };
static struct {
  long long start, end, returned, before, drained, read_index, sink_us;
} polls[max_polls];
static int group, count, overflow, first_size;
static long long base, submit, accepted;

int sa_write(Output *o, const uint8_t *pcm, int size) {
  if (!o->written) {
    count = overflow = first_size = 0;
    submit = accepted = -1;
    base = monotonic_us();
  }
  int third = o->written == second_end;
  if (third) {
    submit = monotonic_us() - base;
    first_size = size;
  }
  int result = normal_write(o, pcm, size);
  if (third && !result) accepted = monotonic_us() - base;
  return result;
}

int sa_collect(Output *o) {
  if (o->written != second_end) return normal_collect(o);
  long long start = monotonic_us() - base;
  long long before = o->drained;
  int result = normal_collect(o);
  // 从首次跨界开始，包含每次返回零字节的查询，直到真正提交第三句。
  if (o->returned >= first_end) {
    if (count == max_polls) {
      overflow = 1;
      return result;
    }
    int i = count++;
    polls[i].start = start;
    polls[i].end = monotonic_us() - base;
    polls[i].returned = o->returned;
    polls[i].before = before;
    polls[i].drained = o->drained;
    const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
    polls[i].read_index = t && !t->read_index_corrupt ? t->read_index : -1;
    polls[i].sink_us = t ? (long long)t->sink_usec : -1;
  }
  return result;
}

void sa_disconnect(Output *o) {
  long long written = o->written;
  normal_disconnect(o);
  if (!written) return;
  fprintf(stderr, "CROSS %d %lld %d %d %lld %lld %d", group++, written, first_size,
          count, submit, accepted, overflow);
  for (int i = 0; i < count; i++) {
    fprintf(stderr, " %lld,%lld,%lld,%lld,%lld,%lld,%lld", polls[i].start,
            polls[i].end, polls[i].returned, polls[i].before, polls[i].drained,
            polls[i].read_index, polls[i].sink_us);
  }
  fputc('\n', stderr);
}

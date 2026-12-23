// Linux 单播放器测试。仅在窗口两端读取调度统计，避免逐次采样唤醒线程。
#include <dirent.h>
#include <stdio.h>
#define sa_write normal_write
#define sa_collect normal_collect
#define sa_disconnect normal_disconnect
#include "pulse.c"
#undef sa_disconnect
#undef sa_write
#undef sa_collect

static long long cpu_start, wall_start;
static unsigned collects;

static long long process_us(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)) abort();
  return (long long)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void snapshot(const char *stage) {
  DIR *tasks = opendir("/proc/self/task");
  if (!tasks) abort();
  struct dirent *entry;
  fprintf(stderr, "WAKE %s", stage);
  while ((entry = readdir(tasks))) {
    if (entry->d_name[0] == '.') continue;
    char path[320], line[256];
    snprintf(path, sizeof(path), "/proc/self/task/%s/sched", entry->d_name);
    FILE *f = fopen(path, "r");
    if (!f) abort();
    unsigned long long count;
    while (fgets(line, sizeof(line), f)) {
      if (sscanf(line, "nr_wakeups : %llu", &count) == 1) break;
    }
    if (feof(f) || ferror(f)) abort();
    fclose(f);
    fprintf(stderr, " %s=%llu", entry->d_name, count);
  }
  closedir(tasks);
  fputc('\n', stderr);
}

int sa_write(Output *o, const uint8_t *bytes, int size) {
  if (!o->written) {
    snapshot("start");
    collects = 0;
    cpu_start = process_us();
    wall_start = monotonic_us();
  }
  return normal_write(o, bytes, size);
}

int sa_collect(Output *o) {
  if (o->written) collects++;
  return normal_collect(o);
}

void sa_disconnect(Output *o) {
  if (o->written) {
    long long cpu = process_us() - cpu_start;
    long long wall = monotonic_us() - wall_start;
    snapshot("end");
    fprintf(stderr, "COST bytes=%llu cpuUs=%lld wallUs=%lld polls=%u\n",
            (unsigned long long)o->written, cpu, wall, collects);
  }
  normal_disconnect(o);
}

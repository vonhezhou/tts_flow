// 仅供 Linux 三路混排临时库。每个进程一条独立解码序列，命令号不复用。
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <time.h>

typedef struct {
  pthread_t thread;
  clockid_t clock;
  atomic_int ready;
} AppThread;
static AppThread app[65536];

int64_t flow_reply_clock(int id, int phase) {
  if (id <= 0 || id >= (int)(sizeof app / sizeof *app)) return -1;
  AppThread *a = app + id;
  if (phase == 0) {
    if (atomic_load(&a->ready)) return -1;
    a->thread = pthread_self();
    if (pthread_getcpuclockid(a->thread, &a->clock)) return -1;
    atomic_store(&a->ready, 1);
    return 0;
  }
  if (!atomic_load(&a->ready) || (phase == 2 && !pthread_equal(a->thread, pthread_self()))) return -1;
  struct timespec t;
  if (clock_gettime(a->clock, &t)) return -1;
  return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

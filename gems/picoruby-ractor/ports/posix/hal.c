/* posix port: pthreads. */
#define _GNU_SOURCE
#include <task_hal.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__) && !defined(RACTOR_POLL_ONLY)
#define RACTOR_EPOLL 1
#include <sys/epoll.h>
#include <sys/eventfd.h>
#endif

#include "../../include/ractor_hal.h"

#if defined(PICORB_ALLOC_ESTALLOC)
#include "picorb_heap.h"
#endif

void ractor_mutex_init(ractor_mutex *m) { pthread_mutex_init(m, NULL); }
void ractor_mutex_destroy(ractor_mutex *m) { pthread_mutex_destroy(m); }
void ractor_mutex_lock(ractor_mutex *m) { pthread_mutex_lock(m); }
void ractor_mutex_unlock(ractor_mutex *m) { pthread_mutex_unlock(m); }

/* macOS cannot wait on the monotonic clock with a deadline, only for a duration. */
void
ractor_cond_init(ractor_cond *c)
{
#ifdef __APPLE__
  pthread_cond_init(c, NULL);
#else
  pthread_condattr_t attr;
  pthread_condattr_init(&attr);
  pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  pthread_cond_init(c, &attr);
  pthread_condattr_destroy(&attr);
#endif
}

void ractor_cond_destroy(ractor_cond *c) { pthread_cond_destroy(c); }
void ractor_cond_broadcast(ractor_cond *c) { pthread_cond_broadcast(c); }

void
ractor_cond_wait(ractor_cond *c, ractor_mutex *m, int64_t deadline_us)
{
  if (deadline_us == RACTOR_FOREVER) {
    pthread_cond_wait(c, m);
    return;
  }
#ifdef __APPLE__
  int64_t left = deadline_us - ractor_now_us();
  if (left <= 0) return;
  struct timespec ts = { (time_t)(left / 1000000), (long)(left % 1000000) * 1000 };
  pthread_cond_timedwait_relative_np(c, m, &ts);
#else
  struct timespec ts = { (time_t)(deadline_us / 1000000), (long)(deadline_us % 1000000) * 1000 };
  pthread_cond_timedwait(c, m, &ts);
#endif
}

struct start { void (*main)(void *); void *arg; };

static void *
thread_main(void *p)
{
  struct start s = *(struct start *)p;
  free(p);
  s.main(s.arg);
  return NULL;
}

bool
ractor_thread_start(void (*main)(void *), void *arg)
{
  struct start *s = malloc(sizeof(*s));
  if (s == NULL) return false;
  s->main = main;
  s->arg = arg;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_attr_setstacksize(&attr, RACTOR_STACK_BYTES);
  /* A Ractor's thread takes no signal: one for the process goes to the main VM's thread
     (as in picoruby-multicore). */
  sigset_t all, before;
  sigfillset(&all);
  pthread_sigmask(SIG_SETMASK, &all, &before);
  pthread_t t;
  int failed = pthread_create(&t, &attr, thread_main, s);
  pthread_sigmask(SIG_SETMASK, &before, NULL);
  pthread_attr_destroy(&attr);
  if (failed) free(s);
  return !failed;
}

int
ractor_hal_cores(void)
{
#ifdef __linux__
  cpu_set_t set;
  if (sched_getaffinity(0, sizeof(set), &set) == 0) return CPU_COUNT(&set);
#endif
  return (int)sysconf(_SC_NPROCESSORS_ONLN);
}

int64_t
ractor_now_us(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

void
ractor_sleep_us(int64_t us)
{
  struct timespec ts = { (time_t)(us / 1000000), (long)(us % 1000000) * 1000 };
  while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
}

/* What poll(2) takes, rounded up so that a wait does not end early. */
static int
ms_until(int64_t deadline_us)
{
  if (deadline_us == RACTOR_FOREVER) return -1;
  int64_t left = deadline_us - ractor_now_us();
  if (left <= 0) return 0;
  return left > 1000000000 ? 1000000 : (int)((left + 999) / 1000);
}

bool
ractor_fd_wait(int fd, bool write, int64_t deadline_us)
{
  struct pollfd p = { fd, write ? POLLOUT : POLLIN, 0 };
  while (true) {
    int ms = ms_until(deadline_us);
    int n = poll(&p, 1, ms);
    if (n > 0 || (n < 0 && errno != EINTR)) return true; /* the read or write that follows tells what is wrong */
    if (n == 0 && deadline_us != RACTOR_FOREVER && ractor_now_us() >= deadline_us) return false;
  }
}

#ifdef RACTOR_EPOLL

struct ractor_poller { int ep, bell; };

ractor_poller *
ractor_poller_open(void)
{
  ractor_poller *p = malloc(sizeof(*p));
  if (p == NULL) return NULL;
  p->ep = epoll_create1(EPOLL_CLOEXEC);
  p->bell = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  struct epoll_event e = { .events = EPOLLIN, .data.fd = p->bell };
  if (p->ep < 0 || p->bell < 0 || epoll_ctl(p->ep, EPOLL_CTL_ADD, p->bell, &e) != 0) {
    ractor_poller_close(p);
    return NULL;
  }
  return p;
}

void
ractor_poller_close(ractor_poller *p)
{
  if (p->ep >= 0) close(p->ep);
  if (p->bell >= 0) close(p->bell);
  free(p);
}

bool
ractor_poller_arm(ractor_poller *p, int fd, bool read, bool write)
{
  struct epoll_event e = { .events = EPOLLONESHOT | (read ? EPOLLIN | EPOLLRDHUP : 0) | (write ? EPOLLOUT : 0), .data.fd = fd };
  /* it stays there after its event, silent, until it is closed: mostly it is there already */
  return epoll_ctl(p->ep, EPOLL_CTL_MOD, fd, &e) == 0 || epoll_ctl(p->ep, EPOLL_CTL_ADD, fd, &e) == 0;
}

void
ractor_poller_disarm(ractor_poller *p, int fd)
{
  epoll_ctl(p->ep, EPOLL_CTL_DEL, fd, NULL);
}

int
ractor_poller_wait(ractor_poller *p, int *fds, int max, int64_t deadline_us)
{
  struct epoll_event e[64];
  int n = epoll_wait(p->ep, e, max < 64 ? max : 64, ms_until(deadline_us)), got = 0;
  for (int i = 0; i < n; i++) {
    if (e[i].data.fd != p->bell) {
      fds[got++] = e[i].data.fd;
      continue;
    }
    uint64_t rung;
    if (read(p->bell, &rung, sizeof(rung)) < 0) continue;
  }
  return got;
}

void
ractor_poller_ring(ractor_poller *p)
{
  uint64_t one = 1;
  if (write(p->bell, &one, sizeof(one)) < 0) return; /* full: it rings already */
}

#else

struct ractor_poller { int bell[2]; struct pollfd *fds; int n, cap; };

ractor_poller *
ractor_poller_open(void)
{
  ractor_poller *p = calloc(1, sizeof(*p));
  if (p == NULL) return NULL;
  if (pipe(p->bell) != 0) {
    free(p);
    return NULL;
  }
  for (int i = 0; i < 2; i++) {
    fcntl(p->bell[i], F_SETFD, FD_CLOEXEC);
    fcntl(p->bell[i], F_SETFL, O_NONBLOCK);
  }
  if (!ractor_poller_arm(p, p->bell[0], true, false)) {
    ractor_poller_close(p);
    return NULL;
  }
  return p;
}

void
ractor_poller_close(ractor_poller *p)
{
  close(p->bell[0]);
  close(p->bell[1]);
  free(p->fds);
  free(p);
}

bool
ractor_poller_arm(ractor_poller *p, int fd, bool read, bool write)
{
  int i = 0;
  while (i < p->n && p->fds[i].fd != fd) i++;
  if (i == p->cap) {
    int cap = p->cap ? p->cap * 2 : 16;
    struct pollfd *q = realloc(p->fds, (size_t)cap * sizeof(*q));
    if (q == NULL) return false;
    p->fds = q;
    p->cap = cap;
  }
  if (i == p->n) p->n++;
  p->fds[i] = (struct pollfd){ fd, (short)((read ? POLLIN : 0) | (write ? POLLOUT : 0)), 0 };
  return true;
}

void
ractor_poller_disarm(ractor_poller *p, int fd)
{
  for (int i = 1; i < p->n; i++) {
    if (p->fds[i].fd != fd) continue;
    p->fds[i] = p->fds[--p->n];
    return;
  }
}

int
ractor_poller_wait(ractor_poller *p, int *fds, int max, int64_t deadline_us)
{
  int got = 0;
  if (poll(p->fds, (nfds_t)p->n, ms_until(deadline_us)) <= 0) return 0;
  if (p->fds[0].revents) {
    char buf[64];
    while (read(p->bell[0], buf, sizeof(buf)) > 0) {}
  }
  for (int i = p->n - 1; i > 0 && got < max; i--) {
    if (p->fds[i].revents == 0) continue;
    fds[got++] = p->fds[i].fd;
    p->fds[i] = p->fds[--p->n];
  }
  return got;
}

void
ractor_poller_ring(ractor_poller *p)
{
  if (write(p->bell[1], "", 1) < 0) return; /* full: it rings already */
}

#endif

void *ractor_malloc(size_t n) { return malloc(n); }
void *ractor_realloc(void *p, size_t n) { return realloc(p, n); }
void ractor_free(void *p) { free(p); }

#if defined(PICORB_ALLOC_ESTALLOC)
/* All VMs take their memory from one heap, and hold its lock for a fraction of a microsecond: to sleep and to be woken
 * takes many times as long. RACTOR_HEAP_LOCK: 0 sleeps at once, 1 looks again for a while first, 2 never sleeps, but
 * lets others have the core. */
#ifndef RACTOR_HEAP_LOCK
#define RACTOR_HEAP_LOCK 1
#endif
#define HEAP_LOOKS 200

static inline void
breathe(void)
{
#if defined(__x86_64__) || defined(__i386__)
  __builtin_ia32_pause();
#elif defined(__aarch64__)
  __asm__ volatile("isb");
#endif
}

#if RACTOR_HEAP_LOCK == 2
static int heap_held;

static void
heap_enter(void)
{
  for (int i = 1; __atomic_exchange_n(&heap_held, 1, __ATOMIC_ACQUIRE); i++) {
    while (__atomic_load_n(&heap_held, __ATOMIC_RELAXED)) {
      if (i++ % HEAP_LOOKS) breathe();
      else sched_yield(); /* who holds it may wait for this core */
    }
  }
}

static void heap_exit(void) { __atomic_store_n(&heap_held, 0, __ATOMIC_RELEASE); }
#else
static pthread_mutex_t heap_mutex = PTHREAD_MUTEX_INITIALIZER;

static void
heap_enter(void)
{
#if RACTOR_HEAP_LOCK == 1
  for (int i = 0; i < HEAP_LOOKS; i++) {
    if (pthread_mutex_trylock(&heap_mutex) == 0) return;
    breathe();
  }
#endif
  pthread_mutex_lock(&heap_mutex);
}

static void heap_exit(void) { pthread_mutex_unlock(&heap_mutex); }
#endif
#endif

void
ractor_hal_share_vm_allocator(void)
{
#if defined(PICORB_ALLOC_ESTALLOC)
  picorb_heap_set_critical_section(heap_enter, heap_exit);
#endif
}

/* mruby-task keeps a list of the VMs itself here. */
void ractor_hal_tick_start(struct mrb_state *mrb) { mrb_hal_task_init(mrb); }
void ractor_hal_tick_stop(struct mrb_state *mrb) { mrb_hal_task_final(mrb); }

void
ractor_hal_report(const char *text, size_t len)
{
  while (len > 0) {
    ssize_t n = write(2, text, len);
    if (n <= 0) return;
    text += n;
    len -= (size_t)n;
  }
}

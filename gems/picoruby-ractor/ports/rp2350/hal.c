/* RP2350 port, without an operating system: core 1 is the one thread there is to give, for the one VM that all
 * Ractors share (RACTOR_VMS=1). The main VM stays on core 0 with the USB, the radio and everything else.
 * CMake compiles this file (rp2350/CMakeLists.txt), not PicoRuby's rake, as it needs the pico-sdk.
 *
 * PicoRuby is written for one core, and nothing of it is changed. So core 1 never calls what belongs to core 0:
 *   interrupts   mrb_task_disable_irq counts in one variable for the chip. The VM of the Ractors enters its exclusion once
 *                and stays in it (ractor_hal_tick_start), so that mruby-task has no reason to call that again, and its tick
 *                leaves the queues of tasks alone.
 *   output       goes to core 0 through a ring (ractor_hal_write).
 *   the flash    can not be read while it is written, and the program is in it: whoever writes holds core 1 meanwhile
 *                (ractor_hal_hold). */
#include <stdlib.h>
#include <string.h>

#include "pico/multicore.h"
#include "pico/stdlib.h"
#include "hardware/exception.h"
#include "hardware/sync.h"
#include "hardware/timer.h"
#if defined(PICO_CYW43_ARCH_POLL)
#include "pico/cyw43_arch.h"
#endif

#include "task.h" /* mruby-task */
#include "../../include/ractor_hal.h"

/* picoruby-machine; its hal.h does not go together with the headers of mruby-task */
int mrb_hal_write(int fd, const void *buf, int nbytes);
void picorb_scheduler_service_add(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud);

static bool core1_taken;
static volatile bool core1_ready;
static uint32_t *core1_stack;

static void write_out(void);

/* Until something happens: an unlock, a broadcast, a bell, or an interrupt, and each core has a timer of 1 ms.
 * An event that came before is not lost: the core keeps it until it waits. */
static void
pause_core(void)
{
  if (get_core_num() == 0) {
    write_out();
#if defined(PICO_CYW43_ARCH_POLL)
    /* as mrb_hal_task_idle_cpu does: nobody else looks after the radio while the main VM waits here */
    if (cyw43_is_initialized(&cyw43_state)) cyw43_arch_poll();
#endif
  }
  __wfe();
}

/* ---- locks: between the two threads, never in an interrupt ---- */

static uint32_t locks_held[2]; /* by each core */

void ractor_mutex_init(ractor_mutex *m) { __atomic_store_n(&m->held, 0, __ATOMIC_RELEASE); }
void ractor_mutex_destroy(ractor_mutex *m) { (void)m; }

void
ractor_mutex_lock(ractor_mutex *m)
{
  uint core = get_core_num();
  /* core 1 must not be stopped (ractor_hal_hold) with a lock that core 0 then waits for */
  if (core == 1) __asm volatile ("cpsid i" : : : "memory");
  locks_held[core]++;
  while (__atomic_exchange_n(&m->held, 1, __ATOMIC_ACQUIRE) != 0) __wfe();
}

void
ractor_mutex_unlock(ractor_mutex *m)
{
  uint core = get_core_num();
  __atomic_store_n(&m->held, 0, __ATOMIC_RELEASE);
  __dsb();
  __sev();
  if (--locks_held[core] > 0) return;
  if (core == 1) __asm volatile ("cpsie i" : : : "memory");
  else write_out(); /* what a Ractor wrote before it sent this comes before what the main one writes about it */
}

void ractor_cond_init(ractor_cond *c) { c->rounds = 0; }
void ractor_cond_destroy(ractor_cond *c) { (void)c; }

void
ractor_cond_broadcast(ractor_cond *c)
{
  __atomic_add_fetch(&c->rounds, 1, __ATOMIC_RELEASE);
  __dsb();
  __sev();
}

void
ractor_cond_wait(ractor_cond *c, ractor_mutex *m, int64_t deadline_us)
{
  uint32_t before = __atomic_load_n(&c->rounds, __ATOMIC_RELAXED);
  ractor_mutex_unlock(m);
  while (__atomic_load_n(&c->rounds, __ATOMIC_ACQUIRE) == before && ractor_now_us() < deadline_us) pause_core();
  ractor_mutex_lock(m);
}

/* ---- the clock ---- */

int ractor_hal_cores(void) { return 2; }
int64_t ractor_now_us(void) { return (int64_t)time_us_64(); }

void
ractor_sleep_us(int64_t us)
{
  int64_t until = ractor_now_us() + us;
  while (ractor_now_us() < until) pause_core();
}

/* ---- core 1 ---- */

/* The timer of picoruby-machine ticks the main VM, every millisecond. The VM of the Ractors has one of its own on core 1.
 * It does the part of mrb_tick that ends a slice. The other part wakes the tasks that sleep in the queues of mruby-task,
 * and a Ractor does not sleep there (src/guest.c). */
#define TICK_US (MRB_TICK_UNIT * 1000)
static mrb_state *ticked;
static int tick_alarm = -1;

static void
tick_again(void)
{
  while (hardware_alarm_set_target((uint)tick_alarm, make_timeout_time_us(TICK_US))) {}
}

static void
tick(uint alarm)
{
  (void)alarm;
  if (ticked) {
    mrb_task *t = ticked->task.queues[MRB_TASK_QUEUE_READY];
    ticked->task.tick++;
    if (t && t->status == MRB_TASK_STATUS_RUNNING && t->timeslice > 0 && --t->timeslice == 0) ticked->task.switching = TRUE;
  }
  tick_again();
}

void
ractor_hal_tick_start(mrb_state *mrb)
{
  /* The VM is made on core 0. Its first exclusion turns off the interrupts of that core, and they come on again right
   * after, but the VM stays in the exclusion: mruby-task counts for each VM, and only the first one counts on the chip. */
  mrb_task_excl_enter(mrb);
  mrb_task_enable_irq();
  ticked = mrb;
}

void ractor_hal_tick_stop(mrb_state *mrb) { if (ticked == mrb) ticked = NULL; }

static struct { void (*main)(void *); void *arg; } start;

static void
core1_main(void)
{
  multicore_lockout_victim_init();
  hardware_alarm_set_callback((uint)tick_alarm, tick); /* interrupts the core that says so */
  tick_again();
  core1_ready = true;
  __dsb();
  __sev();
  start.main(start.arg);
  while (true) __wfe();
}

/* mruby raises SystemStackError when C comes this close to the end of the stack. */
#define STACK_HEADROOM 2048
#define STACK_PAINT 0x5AC0FFEEu

/* Whether core 1 waits in the ROM for something to run. What runs there does not give the answer. */
static bool
core1_free(void)
{
  uint32_t answer;
  multicore_fifo_drain();
  __sev();
  return multicore_fifo_push_timeout_us(0, 1000) && multicore_fifo_pop_timeout_us(10000, &answer) && answer == 0;
}

static int holds;

bool
ractor_thread_start(void (*main)(void *), void *arg)
{
  if (core1_taken || holds > 0 || !core1_free()) return false;
  if (tick_alarm < 0) tick_alarm = hardware_alarm_claim_unused(false);
  if (tick_alarm < 0) return false;
  /* the SDK keeps core 1 from going below the end of its stack; that has to be a multiple of 8 */
  core1_stack = ractor_malloc(RACTOR_STACK_BYTES);
  if (core1_stack == NULL) return false;
  for (size_t i = 0; i < RACTOR_STACK_BYTES / sizeof(uint32_t); i++) core1_stack[i] = STACK_PAINT;
#if defined(MRB_USE_C_STACK_CHECK)
  mrb_c_stack_limit_set(ticked, (char *)core1_stack + STACK_HEADROOM);
#endif
  start.main = main;
  start.arg = arg;
  core1_taken = true;
  multicore_launch_core1_with_stack(core1_main, core1_stack, RACTOR_STACK_BYTES);
  while (!core1_ready) __wfe();
  return true;
}

size_t
ractor_hal_stack_used(void)
{
  size_t i = 0, n = RACTOR_STACK_BYTES / sizeof(uint32_t);
  if (core1_stack == NULL) return 0;
  while (i < n && core1_stack[i] == STACK_PAINT) i++;
  return (n - i) * sizeof(uint32_t);
}

/* ---- the flash ---- */

void
ractor_hal_hold(bool hold)
{
  if (!core1_ready) {
    holds += hold ? 1 : -1; /* no Ractor starts meanwhile */
    return;
  }
  if (hold && holds++ == 0) multicore_lockout_start_blocking();
  else if (!hold && --holds == 0) multicore_lockout_end_blocking();
}

/* ---- what core 1 writes ---- */

/* Pieces of a byte for the descriptor, one for the length, and the text. Core 1 moves put, core 0 got. Core 0 writes them
 * out between two slices of the main VM's tasks, while it waits for a Ractor and when it takes what one sent. */
#define OUT_BYTES 512 /* a power of 2 */
#define PIECE_MAX 128
#define OUT_PATIENCE_US 500000 /* as long as picorb_hal_write waits for the USB */
static uint8_t out[OUT_BYTES];
static uint32_t out_put, out_got;

static void
write_out(void)
{
  static bool busy; /* core 0 may come here again from the radio's or the USB's code */
  if (out_got == __atomic_load_n(&out_put, __ATOMIC_ACQUIRE) || busy || __get_current_exception() != 0) return;
  busy = true;
  uint32_t got = out_got;
  while (got != __atomic_load_n(&out_put, __ATOMIC_ACQUIRE)) {
    uint8_t piece[PIECE_MAX];
    int fd = out[got++ % OUT_BYTES], n = out[got++ % OUT_BYTES];
    for (int i = 0; i < n; i++) piece[i] = out[got++ % OUT_BYTES];
    __atomic_store_n(&out_got, got, __ATOMIC_RELEASE);
    __dsb();
    __sev();
    mrb_hal_write(fd, piece, n);
  }
  busy = false;
}

static bool
put_piece(int fd, const uint8_t *text, int n)
{
  uint32_t put = out_put;
  int64_t until = ractor_now_us() + OUT_PATIENCE_US;
  while (OUT_BYTES - (put - __atomic_load_n(&out_got, __ATOMIC_ACQUIRE)) < (uint32_t)n + 2) {
    if (ractor_now_us() >= until) return false; /* core 0 is in a long C function: rather lose text than stop */
    __wfe();
  }
  out[put++ % OUT_BYTES] = (uint8_t)fd;
  out[put++ % OUT_BYTES] = (uint8_t)n;
  for (int i = 0; i < n; i++) out[put++ % OUT_BYTES] = text[i];
  __atomic_store_n(&out_put, put, __ATOMIC_RELEASE);
  __dsb();
  __sev();
  return true;
}

int
ractor_hal_write(int fd, const void *buf, int n)
{
  if (get_core_num() == 0) {
    write_out();
    return mrb_hal_write(fd, buf, n);
  }
  int done = 0;
  while (done < n) {
    int piece = n - done < PIECE_MAX ? n - done : PIECE_MAX;
    if (!put_piece(fd, (const uint8_t *)buf + done, piece)) break;
    done += piece;
  }
  return done;
}

static void
main_service(mrb_state *mrb, void *ud)
{
  (void)mrb; (void)ud;
  write_out();
}

void ractor_hal_main_init(mrb_state *mrb) { picorb_scheduler_service_add(mrb, main_service, NULL); }

void ractor_hal_report(const char *text, size_t len) { ractor_hal_write(2, text, (int)len); }

/* ---- what waits for descriptors: there are none here, so only the bell ---- */

bool ractor_fd_wait(int fd, bool write, int64_t deadline_us) { (void)fd; (void)write; (void)deadline_us; return true; }

struct ractor_poller { bool rung; };

ractor_poller *
ractor_poller_open(void)
{
  static ractor_poller one;
  return &one;
}

void ractor_poller_close(ractor_poller *p) { (void)p; }
bool ractor_poller_arm(ractor_poller *p, int fd, bool read, bool write) { (void)p; (void)fd; (void)read; (void)write; return false; }
void ractor_poller_disarm(ractor_poller *p, int fd) { (void)p; (void)fd; }

int
ractor_poller_wait(ractor_poller *p, int *fds, int max, int64_t deadline_us)
{
  (void)fds; (void)max;
  while (!__atomic_exchange_n(&p->rung, false, __ATOMIC_ACQUIRE) && ractor_now_us() < deadline_us) pause_core();
  return 0;
}

void
ractor_poller_ring(ractor_poller *p)
{
  __atomic_store_n(&p->rung, true, __ATOMIC_RELEASE);
  __dsb();
  __sev();
}

/* ---- memory ---- */

/* The firmware sends malloc to the heap of the VMs. Its lock is a critical section of the SDK, which already holds off
 * the other core (main.c of picoruby-r2p2): nothing is left to do for ractor_hal_share_vm_allocator. */
void *ractor_malloc(size_t n) { return malloc(n); }
void *ractor_realloc(void *p, size_t n) { return realloc(p, n); }
void ractor_free(void *p) { free(p); }
void ractor_hal_share_vm_allocator(void) {}

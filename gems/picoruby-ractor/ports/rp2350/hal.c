/* RP2350 port, without an operating system: core 1 is the one thread there is to give, for the one VM that all
 * Ractors share (RACTOR_VMS=1). The main VM stays on core 0 with the USB, the radio and everything else.
 * The CMake of the firmware compiles this file (rp2350/ractor.cmake), not PicoRuby's rake, as it needs the pico-sdk.
 *
 * PicoRuby bfe79ff is written for one core. What would break with two is mended here, by the linker's --wrap:
 *   mrb_task_disable_irq, _enable_irq   count how deep they are in one variable: core 1 gets its own
 *   flash_range_erase, _program         the flash can not be read meanwhile, and the program is in it: core 1 waits in RAM
 *   Machine_bootsel_pressed_q           the same, for a moment
 *   mrb_hal_write, mrb_hal_flush        the USB belongs to core 0: what core 1 writes goes there through a ring
 *   multicore_launch_core1, _reset_core1  who else uses core 1 (picoruby-psg) */
#include <stdlib.h>
#include <string.h>

#include "pico/multicore.h"
#include "pico/stdlib.h"
#include "hardware/exception.h"
#include "hardware/flash.h"
#include "hardware/sync.h"
#include "hardware/timer.h"
#if defined(PICO_CYW43_ARCH_POLL)
#include "pico/cyw43_arch.h"
#endif

#include "hal.h" /* picoruby-machine */
#include "../../include/ractor_hal.h"

static enum { CORE1_FREE, CORE1_RACTORS, CORE1_OTHER } core1_use;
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

void ractor_mutex_init(ractor_mutex *m) { __atomic_store_n(&m->held, 0, __ATOMIC_RELEASE); }
void ractor_mutex_destroy(ractor_mutex *m) { (void)m; }

void
ractor_mutex_lock(ractor_mutex *m)
{
  while (__atomic_exchange_n(&m->held, 1, __ATOMIC_ACQUIRE) != 0) __wfe();
}

void
ractor_mutex_unlock(ractor_mutex *m)
{
  __atomic_store_n(&m->held, 0, __ATOMIC_RELEASE);
  __dsb();
  __sev();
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

/* The timer of picoruby-machine ticks the main VM, every millisecond. The VM of the Ractors gets one that interrupts
 * core 1: to keep the timer out, mruby-task turns off the interrupts of the core that it runs on. */
#define TICK_US 1000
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
  if (ticked) picorb_tick(ticked);
  tick_again();
}

void ractor_hal_tick_start(mrb_state *mrb) { ticked = mrb; }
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

bool
ractor_thread_start(void (*main)(void *), void *arg)
{
  if (core1_use != CORE1_FREE) return false;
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
  core1_use = CORE1_RACTORS;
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

void __real_multicore_launch_core1(void (*entry)(void));
void __real_multicore_reset_core1(void);

void
__wrap_multicore_launch_core1(void (*entry)(void))
{
  if (core1_use == CORE1_RACTORS) panic("core 1 runs the Ractors");
  core1_use = CORE1_OTHER;
  __real_multicore_launch_core1(entry);
}

void
__wrap_multicore_reset_core1(void)
{
  if (core1_use == CORE1_RACTORS) panic("core 1 runs the Ractors");
  __real_multicore_reset_core1();
  core1_use = CORE1_FREE;
}

/* ---- interrupts of one core ---- */

void __real_mrb_task_disable_irq(void);
void __real_mrb_task_enable_irq(void);
static uint32_t core1_irq_depth;

void
__wrap_mrb_task_disable_irq(void)
{
  if (get_core_num() == 0) {
    __real_mrb_task_disable_irq();
    return;
  }
  __asm volatile ("cpsid i" : : : "memory");
  core1_irq_depth++;
}

void
__wrap_mrb_task_enable_irq(void)
{
  if (get_core_num() == 0) {
    __real_mrb_task_enable_irq();
    return;
  }
  if (--core1_irq_depth == 0) __asm volatile ("cpsie i" : : : "memory");
}

/* ---- the flash ---- */

/* Core 1 never writes to the flash: no gem that does is in the VM of the Ractors. */
static bool
hold_core1(void)
{
  if (core1_use != CORE1_RACTORS || get_core_num() != 0) return false;
  multicore_lockout_start_blocking();
  return true;
}

static void
release_core1(bool held)
{
  if (held) multicore_lockout_end_blocking();
}

void __real_flash_range_erase(uint32_t at, size_t n);
void __real_flash_range_program(uint32_t at, const uint8_t *data, size_t n);
bool __real_Machine_bootsel_pressed_q(void);

void
__wrap_flash_range_erase(uint32_t at, size_t n)
{
  bool held = hold_core1();
  __real_flash_range_erase(at, n);
  release_core1(held);
}

void
__wrap_flash_range_program(uint32_t at, const uint8_t *data, size_t n)
{
  bool held = hold_core1();
  __real_flash_range_program(at, data, n);
  release_core1(held);
}

bool
__wrap_Machine_bootsel_pressed_q(void)
{
  bool held = hold_core1();
  bool pressed = __real_Machine_bootsel_pressed_q();
  release_core1(held);
  return pressed;
}

/* ---- what core 1 writes ---- */

int __real_mrb_hal_write(int fd, const void *buf, int n);
int __real_mrb_hal_flush(int fd);

/* Pieces of a byte for the descriptor, one for the length, and the text. Core 1 moves put, core 0 got. Core 0 writes them
 * out before it writes something itself, between two slices of the main VM's tasks, and while it waits for a Ractor. */
#define OUT_BYTES 512 /* a power of 2 */
#define PIECE_MAX 128
#define OUT_PATIENCE_US 500000 /* as long as picorb_hal_write waits for the USB */
static uint8_t out[OUT_BYTES];
static uint32_t out_put, out_got;

static void
write_out(void)
{
  static bool busy; /* core 0 may come here again from the radio's or the USB's code */
  if (busy || __get_current_exception() != 0) return;
  busy = true;
  uint32_t got = out_got;
  while (got != __atomic_load_n(&out_put, __ATOMIC_ACQUIRE)) {
    uint8_t piece[PIECE_MAX];
    int fd = out[got++ % OUT_BYTES], n = out[got++ % OUT_BYTES];
    for (int i = 0; i < n; i++) piece[i] = out[got++ % OUT_BYTES];
    __atomic_store_n(&out_got, got, __ATOMIC_RELEASE);
    __dsb();
    __sev();
    __real_mrb_hal_write(fd, piece, n);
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
__wrap_mrb_hal_write(int fd, const void *buf, int n)
{
  if (get_core_num() == 0) {
    write_out();
    return __real_mrb_hal_write(fd, buf, n);
  }
  int done = 0;
  while (done < n) {
    int piece = n - done < PIECE_MAX ? n - done : PIECE_MAX;
    if (!put_piece(fd, (const uint8_t *)buf + done, piece)) break;
    done += piece;
  }
  return done;
}

int
__wrap_mrb_hal_flush(int fd)
{
  if (get_core_num() != 0) return 0;
  write_out();
  return __real_mrb_hal_flush(fd);
}

static void
main_service(mrb_state *mrb, void *ud)
{
  (void)mrb; (void)ud;
  write_out();
}

void ractor_hal_main_init(mrb_state *mrb) { picorb_scheduler_service_add(mrb, main_service, NULL); }

void ractor_hal_report(const char *text, size_t len) { mrb_hal_write(2, text, (int)len); }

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

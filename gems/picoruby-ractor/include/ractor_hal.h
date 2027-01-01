/* What a board has to give the gem: threads, a lock, a wait with a time limit, a clock and memory.
 * ports/posix/hal.c is the implementation for this machine. */
#ifndef PICORUBY_RACTOR_HAL_H_
#define PICORUBY_RACTOR_HAL_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(PICORB_PLATFORM_POSIX)
#include <pthread.h>
typedef pthread_mutex_t ractor_mutex;
typedef pthread_cond_t ractor_cond;
#define RACTOR_THREAD_LOCAL __thread
#define RACTOR_MUTEX_INITIALIZER PTHREAD_MUTEX_INITIALIZER
#elif defined(PICORB_PLATFORM_ESP32)
/* ESP-IDF has these of pthreads, for any FreeRTOS task. The threads are tasks: ports/esp32/hal.c. */
#include <pthread.h>
typedef pthread_mutex_t ractor_mutex;
typedef pthread_cond_t ractor_cond;
#define RACTOR_THREAD_LOCAL __thread
#define RACTOR_MUTEX_INITIALIZER PTHREAD_MUTEX_INITIALIZER
/* The main VM is on core 0. Defined here and not in mrbgem.rake: ESP-IDF compiles the port. */
#ifndef RACTOR_CORE
#define RACTOR_CORE 1
#endif
#ifndef RACTOR_STACK_BYTES
#define RACTOR_STACK_BYTES (16 * 1024)
#endif
#elif defined(PICORB_PLATFORM_RP2) || defined(PICO_RP2350)
/* ports/rp2350/hal.c. The RP2040 has no atomic instructions, which this gem needs. */
#if !defined(__ARM_ARCH_8M_MAIN__)
#error "picoruby-ractor: of the Raspberry Pi Picos only those with an RP2350 work, on its Arm cores"
#endif
typedef struct { uint32_t held; } ractor_mutex;
typedef struct { uint32_t rounds; } ractor_cond;
#define RACTOR_MUTEX_INITIALIZER { 0 }
/* The linker script of picoruby-r2p2 has no place for the thread-local variables of each core, so what a thread has
 * of its own is found by the number of its core (CPUID of the SIO). */
#define RACTOR_BY_CORE 1
#define RACTOR_CORE_NOW (*(const volatile uint32_t *)0xd0000000)
#ifndef RACTOR_STACK_BYTES
#define RACTOR_STACK_BYTES (16 * 1024)
#endif
/* Before anything else, on the main VM. */
struct mrb_state;
void ractor_hal_main_init(struct mrb_state *mrb);
#define RACTOR_MAIN_INIT(mrb) ractor_hal_main_init(mrb)
/* The most of its stack that core 1 has used. */
size_t ractor_hal_stack_used(void);
/* What a Ractor prints: core 0 writes it. */
int ractor_hal_write(int fd, const void *buf, int n);
/* Stops core 1 and lets it go on, for what makes the flash unreadable. From core 0, with no lock held. */
#define RACTOR_HOLDS 1
void ractor_hal_hold(bool hold);
#else
#error "picoruby-ractor: this platform has no port yet (see include/ractor_hal.h)"
#endif

#define RACTOR_FOREVER INT64_MAX

/* 0 where there is one thread for all, as in a browser's page without -pthread: the VMs of the Ractors take
 * turns with the main one while that waits, and between its tasks (src/guest.c). The locks are empty then. */
#ifndef RACTOR_THREADS
#if defined(__EMSCRIPTEN__) && !defined(__EMSCRIPTEN_PTHREADS__)
#define RACTOR_THREADS 0
#else
#define RACTOR_THREADS 1
#endif
#endif

#ifndef RACTOR_HOLDS
#define ractor_hal_hold(hold) ((void)(hold))
#endif
#ifndef RACTOR_MAIN_INIT
#define RACTOR_MAIN_INIT(mrb) ((void)0)
#endif

/* Bytes of C stack a Ractor's thread gets. */
#ifndef RACTOR_STACK_BYTES
#define RACTOR_STACK_BYTES (8 * 1024 * 1024)
#endif

/* How often the main VM looks up from a wait for a Ractor, where a signal only leaves a note for its scheduler. No
 * signal comes to wasm from outside. */
#if defined(PICORB_PLATFORM_POSIX) && !defined(__EMSCRIPTEN__) && !defined(RACTOR_LOOK_UP_US)
#define RACTOR_LOOK_UP_US 50000
#endif

void ractor_mutex_init(ractor_mutex *m);
void ractor_mutex_destroy(ractor_mutex *m);
void ractor_mutex_lock(ractor_mutex *m);
void ractor_mutex_unlock(ractor_mutex *m);

void ractor_cond_init(ractor_cond *c);
void ractor_cond_destroy(ractor_cond *c);
void ractor_cond_broadcast(ractor_cond *c);
/* Waits until a broadcast or until the clock reads deadline_us. May return early. */
void ractor_cond_wait(ractor_cond *c, ractor_mutex *m, int64_t deadline_us);

/* Starts a detached thread. False when the machine has none to give. */
bool ractor_thread_start(void (*main)(void *), void *arg);

/* How many cores the process may use. */
int ractor_hal_cores(void);

/* A clock that only goes forward, in microseconds. */
int64_t ractor_now_us(void);
void ractor_sleep_us(int64_t us);

/* Memory that any thread may free. NULL when there is none. */
void *ractor_malloc(size_t n);
void *ractor_realloc(void *p, size_t n);
void ractor_free(void *p);

/* Makes the allocator of the VMs safe to call from several threads. Called once, before the first Ractor. */
void ractor_hal_share_vm_allocator(void);

/* Has the timer of mruby-task tick one more VM, whose Ractors are tasks, besides the main one. May raise. */
struct mrb_state;
void ractor_hal_tick_start(struct mrb_state *mrb);
void ractor_hal_tick_stop(struct mrb_state *mrb);

/* Waits until fd can be read (or written), has failed or was closed by its peer; false when the time is over. */
bool ractor_fd_wait(int fd, bool write, int64_t deadline_us);

/* One thread's wait on many descriptors and a bell. Only that thread uses it; any thread may ring. */
typedef struct ractor_poller ractor_poller;
ractor_poller *ractor_poller_open(void);
void ractor_poller_close(ractor_poller *p);
/* Asks for one event of fd. Asked again, the new wish takes the place of the old one. False when it can not. */
bool ractor_poller_arm(ractor_poller *p, int fd, bool read, bool write);
void ractor_poller_disarm(ractor_poller *p, int fd);
/* Up to max descriptors that have their event; 0 when the time is over or the bell rang. */
int ractor_poller_wait(ractor_poller *p, int *fds, int max, int64_t deadline_us);
void ractor_poller_ring(ractor_poller *p);

/* A line on the standard error output, for an exception that ends a Ractor. */
void ractor_hal_report(const char *text, size_t len);

#endif

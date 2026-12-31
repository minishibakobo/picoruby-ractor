/* ESP32 port, for the chips with two cores: a thread is a FreeRTOS task on the core the main VM leaves free.
 * ESP-IDF compiles this file, not PicoRuby's rake: the defines of mrbgem.rake do not reach it,
 * nor do all of PicoRuby's (MRB_METHOD_CACHE_SIZE): the fields of mrb_state are elsewhere here. Never touch them. */
#include <sys/poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <time.h>

#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <freertos/task.h>
#include <freertos/idf_additions.h>
#include <esp_heap_caps.h>
#include <esp_task.h>
#include <esp_timer.h>

#include "../../include/ractor_hal.h"
#include "hal.h" /* picoruby-machine */
#if defined(PICORB_ALLOC_ESTALLOC)
#include "picorb_heap.h"
#endif

void ractor_mutex_init(ractor_mutex *m) { pthread_mutex_init(m, NULL); }
void ractor_mutex_destroy(ractor_mutex *m) { pthread_mutex_destroy(m); }
void ractor_mutex_lock(ractor_mutex *m) { pthread_mutex_lock(m); }
void ractor_mutex_unlock(ractor_mutex *m) { pthread_mutex_unlock(m); }

void ractor_cond_init(ractor_cond *c) { pthread_cond_init(c, NULL); }
void ractor_cond_destroy(ractor_cond *c) { pthread_cond_destroy(c); }
void ractor_cond_broadcast(ractor_cond *c) { pthread_cond_broadcast(c); }

void
ractor_cond_wait(ractor_cond *c, ractor_mutex *m, int64_t deadline_us)
{
  if (deadline_us == RACTOR_FOREVER) {
    pthread_cond_wait(c, m);
    return;
  }
  /* ESP-IDF can only wait for a time of the wall clock, which a program may set: not for more than a second */
  int64_t left = deadline_us - ractor_now_us();
  if (left <= 0) return;
  if (left > 1000000) left = 1000000;
  struct timeval now;
  gettimeofday(&now, NULL);
  int64_t until = (int64_t)now.tv_sec * 1000000 + now.tv_usec + left;
  struct timespec ts = { (time_t)(until / 1000000), (long)(until % 1000000) * 1000 };
  pthread_cond_timedwait(c, m, &ts);
}

struct start { void (*main)(void *); void *arg; bool external; };

static void
task_main(void *p)
{
  struct start s = *(struct start *)p;
  free(p);
  s.main(s.arg);
  if (s.external) vTaskDeleteWithCaps(NULL);
  else vTaskDelete(NULL);
}

bool
ractor_thread_start(void (*main)(void *), void *arg)
{
  struct start *s = malloc(sizeof(*s));
  if (s == NULL) return false;
  s->main = main;
  s->arg = arg;
  s->external = false;
  /* the priority of the main VM's task */
  bool ok = xTaskCreatePinnedToCore(task_main, "ractor", RACTOR_STACK_BYTES, s, ESP_TASK_MAIN_PRIO, NULL, RACTOR_CORE) == pdPASS;
#if defined(CONFIG_SPIRAM)
  /* The RAM on the chip is used up first. A task with its stack outside must not write to the flash: no gem
     that does is in the VM of a Ractor. */
  if (!ok) {
    s->external = true;
    ok = xTaskCreatePinnedToCoreWithCaps(task_main, "ractor", RACTOR_STACK_BYTES, s, ESP_TASK_MAIN_PRIO, NULL, RACTOR_CORE, MALLOC_CAP_SPIRAM) == pdPASS;
  }
#endif
  if (!ok) free(s);
  return ok;
}

int ractor_hal_cores(void) { return configNUMBER_OF_CORES; }

int64_t ractor_now_us(void) { return esp_timer_get_time(); }

void
ractor_sleep_us(int64_t us)
{
  const int64_t tick = 1000000 / configTICK_RATE_HZ;
  vTaskDelay((TickType_t)((us + tick - 1) / tick));
}

bool
ractor_fd_wait(int fd, bool write, int64_t deadline_us)
{
  struct pollfd p = { fd, write ? POLLOUT : POLLIN, 0 };
  while (true) {
    int64_t left = deadline_us == RACTOR_FOREVER ? 1000000 : deadline_us - ractor_now_us();
    int n = poll(&p, 1, left <= 0 ? 0 : left > 1000000 ? 1000 : (int)((left + 999) / 1000));
    if (n != 0) return true;
    if (left <= 0) return false;
  }
}

/* Only the bell: a Ractor that waits for a descriptor holds up its VM here. */
struct ractor_poller { SemaphoreHandle_t bell; };

ractor_poller *
ractor_poller_open(void)
{
  ractor_poller *p = malloc(sizeof(*p));
  if (p && (p->bell = xSemaphoreCreateBinary()) == NULL) {
    free(p);
    p = NULL;
  }
  return p;
}

void
ractor_poller_close(ractor_poller *p)
{
  vSemaphoreDelete(p->bell);
  free(p);
}

bool ractor_poller_arm(ractor_poller *p, int fd, bool read, bool write) { return false; }
void ractor_poller_disarm(ractor_poller *p, int fd) {}

int
ractor_poller_wait(ractor_poller *p, int *fds, int max, int64_t deadline_us)
{
  const int64_t tick = 1000000 / configTICK_RATE_HZ;
  int64_t left = deadline_us == RACTOR_FOREVER ? 0 : deadline_us - ractor_now_us();
  if (left > 1000000) left = 1000000;
  xSemaphoreTake(p->bell, deadline_us == RACTOR_FOREVER ? portMAX_DELAY : left <= 0 ? 0 : (TickType_t)((left + tick - 1) / tick));
  return 0;
}

void ractor_poller_ring(ractor_poller *p) { xSemaphoreGive(p->bell); }

void *ractor_malloc(size_t n) { return malloc(n); }
void *ractor_realloc(void *p, size_t n) { return realloc(p, n); }
void ractor_free(void *p) { free(p); }

#if defined(PICORB_ALLOC_ESTALLOC)
static pthread_mutex_t heap_mutex = PTHREAD_MUTEX_INITIALIZER;
static void heap_enter(void) { pthread_mutex_lock(&heap_mutex); }
static void heap_exit(void) { pthread_mutex_unlock(&heap_mutex); }
#endif

void
ractor_hal_share_vm_allocator(void)
{
#if defined(PICORB_ALLOC_ESTALLOC)
  picorb_heap_set_critical_section(heap_enter, heap_exit);
#endif
}

/* The timer of picoruby-machine ticks one VM, the last one that called picorb_hal_init: that stays the main
 * one. The others get a timer here, which takes the same lock as theirs does. */
#ifndef RACTOR_TICK_VMS
#define RACTOR_TICK_VMS 4
#endif
static mrb_state *ticked[RACTOR_TICK_VMS];
static esp_timer_handle_t tick_timer;

static void
tick(void *arg)
{
  (void)arg;
  picorb_hal_disable_irq();
  for (int i = 0; i < RACTOR_TICK_VMS; i++) {
    if (ticked[i]) picorb_tick(ticked[i]);
  }
  picorb_hal_enable_irq();
}

void
ractor_hal_tick_start(mrb_state *mrb)
{
  if (tick_timer == NULL) {
    const esp_timer_create_args_t args = { .callback = tick, .dispatch_method = ESP_TIMER_TASK, .name = "ractor_tick" };
    if (esp_timer_create(&args, &tick_timer) != ESP_OK || esp_timer_start_periodic(tick_timer, MRB_TICK_UNIT * 1000) != ESP_OK) {
      mrb_raise(mrb, E_RUNTIME_ERROR, "no timer for the VM of the Ractors");
    }
  }
  bool ok = false;
  picorb_hal_disable_irq();
  for (int i = 0; i < RACTOR_TICK_VMS && !ok; i++) {
    if (ticked[i] == NULL) {
      ticked[i] = mrb;
      ok = true;
    }
  }
  picorb_hal_enable_irq();
  if (!ok) mrb_raise(mrb, E_RUNTIME_ERROR, "too many VMs with Ractors (RACTOR_TICK_VMS)");
}

void
ractor_hal_tick_stop(mrb_state *mrb)
{
  picorb_hal_disable_irq();
  for (int i = 0; i < RACTOR_TICK_VMS; i++) {
    if (ticked[i] == mrb) ticked[i] = NULL;
  }
  picorb_hal_enable_irq();
}

void
ractor_hal_report(const char *text, size_t len)
{
  fwrite(text, 1, len, stderr);
  fflush(stderr);
}

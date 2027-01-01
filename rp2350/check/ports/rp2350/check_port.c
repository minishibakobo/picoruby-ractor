/* The board's side of Board (src/check.c), which the CMake of the firmware compiles. */
#include <string.h>

#include "pico/stdlib.h"
#include "pico/multicore.h"
#include "hardware/flash.h"
#include "hardware/gpio.h"
#include "hardware/sync.h"
#include "hardware/uart.h"
#include "picorb_heap.h"

size_t ractor_hal_stack_used(void);

int board_core(void) { return (int)get_core_num(); }
uint32_t board_us(void) { return time_us_32(); }

/* All allocation goes through these four. Counted as the heap itself counts: with the head of a block. */
void *__real_est_malloc(ESTALLOC *est, unsigned int n);
void *__real_est_calloc(ESTALLOC *est, unsigned int n, unsigned int size);
void *__real_est_realloc(ESTALLOC *est, void *p, unsigned int n);
void __real_est_free(ESTALLOC *est, void *p);
static uint32_t used, most;

static uint32_t
size_of(ESTALLOC *est, void *p)
{
  return p ? est_usable_size(est, p) + 8 : 0;
}

static void
count(uint32_t more, uint32_t less)
{
  uint32_t now = __atomic_add_fetch(&used, more - less, __ATOMIC_RELAXED), seen = __atomic_load_n(&most, __ATOMIC_RELAXED);
  while ((int32_t)(now - seen) > 0 && !__atomic_compare_exchange_n(&most, &seen, now, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

void *
__wrap_est_malloc(ESTALLOC *est, unsigned int n)
{
  void *p = __real_est_malloc(est, n);
  count(size_of(est, p), 0);
  return p;
}

void *
__wrap_est_calloc(ESTALLOC *est, unsigned int n, unsigned int size)
{
  void *p = __real_est_calloc(est, n, size);
  count(size_of(est, p), 0);
  return p;
}

void *
__wrap_est_realloc(ESTALLOC *est, void *p, unsigned int n)
{
  uint32_t before = size_of(est, p);
  void *q = __real_est_realloc(est, p, n);
  if (q) count(size_of(est, q), before);
  return q;
}

void
__wrap_est_free(ESTALLOC *est, void *p)
{
  uint32_t before = size_of(est, p);
  __real_est_free(est, p);
  count(0, before);
}

void
board_ram(uint32_t ram[5])
{
  ESTALLOC_STAT stat;
  picorb_heap_stat(&stat);
  ram[0] = stat.total;
  ram[1] = stat.used;
  /* what the counter says may be off by the heads of the blocks: put right by what the heap says now */
  ram[2] = most + (stat.used - used);
  ram[3] = stat.max_free;
  ram[4] = (uint32_t)ractor_hal_stack_used();
}

bool
board_flash(void)
{
  extern char __flash_binary_end;
  static uint8_t page[FLASH_PAGE_SIZE];
  static uint8_t round;
  uint32_t at = ((uint32_t)&__flash_binary_end - XIP_BASE + 2 * FLASH_SECTOR_SIZE - 1) & ~(FLASH_SECTOR_SIZE - 1);
  if (at + FLASH_SECTOR_SIZE > 0x00340000) return false; /* what comes there is somebody's */
  round++;
  for (int i = 0; i < FLASH_PAGE_SIZE; i++) page[i] = (uint8_t)(i * 7 + round);
  uint32_t state = save_and_disable_interrupts(); /* as picoruby-littlefs does */
  flash_range_erase(at, FLASH_SECTOR_SIZE);
  flash_range_program(at, page, FLASH_PAGE_SIZE);
  restore_interrupts(state);
  const uint8_t *now = (const uint8_t *)(XIP_BASE + at);
  return memcmp(now, page, FLASH_PAGE_SIZE) == 0 && now[FLASH_PAGE_SIZE] == 0xff;
}

void
board_uart_loop(void)
{
  hw_set_bits(&uart_get_hw(uart0)->cr, UART_UARTCR_LBE_BITS);
  gpio_deinit(0);
  gpio_deinit(1);
}

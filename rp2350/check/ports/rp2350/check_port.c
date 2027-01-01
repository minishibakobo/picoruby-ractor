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

/* The most that the heap had in use: looked at every 50 ms, and when somebody asks. What is there for less may be missed. */
#define LOOK_US 50000
static volatile uint32_t most;

static uint32_t
look(ESTALLOC_STAT *stat)
{
  picorb_heap_stat(stat);
  if (stat->used > most) most = stat->used;
  return stat->used;
}

static bool
look_again(repeating_timer_t *timer)
{
  (void)timer;
  ESTALLOC_STAT stat;
  look(&stat);
  return true;
}

void
board_ram(uint32_t ram[5])
{
  static repeating_timer_t timer;
  static bool looks;
  if (!looks) looks = add_repeating_timer_us(-LOOK_US, look_again, NULL, &timer);
  ESTALLOC_STAT stat;
  ram[1] = look(&stat);
  ram[0] = stat.total;
  ram[2] = most;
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

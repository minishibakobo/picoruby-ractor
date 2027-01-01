/* Board: what the board says of itself. The part that needs the pico-sdk is ports/rp2350/check_port.c. */
#include <mruby.h>
#include <mruby/array.h>
#include <mruby/presym.h>
#include <stdbool.h>

int board_core(void);
uint32_t board_us(void);
void board_ram(uint32_t ram[5]);
bool board_flash(void);
void board_uart_loop(void);

/* The core that runs this */
static mrb_value
core(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, board_core());
}

/* Microseconds; starts again at 0 after about 18 minutes */
static mrb_value
us(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, (mrb_int)(board_us() & 0x3fffffff));
}

/* Bytes: [the heap, used, the most used so far, the largest piece that is free, the most of core 1's stack used] */
static mrb_value
ram(mrb_state *mrb, mrb_value self)
{
  uint32_t r[5];
  board_ram(r);
  mrb_value a = mrb_ary_new_capa(mrb, 5);
  for (int i = 0; i < 5; i++) mrb_ary_push(mrb, a, mrb_int_value(mrb, (mrb_int)r[i]));
  return a;
}

/* Erases and writes a sector that nothing uses. Whether what it reads then is right */
static mrb_value
flash(mrb_state *mrb, mrb_value self)
{
  return mrb_bool_value(board_flash());
}

/* UART0 hears itself, inside the chip, and lets go of its pins */
static mrb_value
uart_loop(mrb_state *mrb, mrb_value self)
{
  board_uart_loop();
  return mrb_nil_value();
}

void
mrb_picoruby_ractor_check_gem_init(mrb_state *mrb)
{
  struct RClass *board = mrb_define_module(mrb, "Board");
  mrb_define_module_function(mrb, board, "core", core, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, board, "us", us, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, board, "ram", ram, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, board, "flash", flash, MRB_ARGS_NONE());
  mrb_define_module_function(mrb, board, "uart_loop", uart_loop, MRB_ARGS_NONE());
}

void
mrb_picoruby_ractor_check_gem_final(mrb_state *mrb)
{
}

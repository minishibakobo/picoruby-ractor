/* The RP2350: what ports/rp2350/hal.c needs done inside a VM, and what a Ractor prints with.
 *
 * PicoRuby's rake compiles this file, as it compiles mruby, and the CMake of the firmware compiles hal.c with other
 * settings: to that one the fields of an mrb_state lie elsewhere. So whatever looks into a VM is here. */
#include "internal.h"

#if defined(PICORB_PLATFORM_RP2)
#include <mruby/array.h>
#include <mruby/class.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include "task.h"

/* ---- the VM of the Ractors, which runs on core 1 ---- */

const int ractor_board_tick_us = MRB_TICK_UNIT * 1000;

/* It is made on core 0. mruby-task turns interrupts off with a function that counts for the whole chip, and its own count
 * for each VM says when. This one enters its exclusion here and stays in it, so that function is never called from core 1.
 * The interrupts of core 0 are off between these two lines only. */
void
ractor_board_vm(mrb_state *mrb)
{
  mrb_task_excl_enter(mrb);
  mrb_task_enable_irq();
}

/* The part of mrb_tick that ends a slice, in the interrupt of core 1's timer. The other part wakes the tasks that sleep in
 * the queues of mruby-task, which needs the exclusion; but a Ractor does not sleep there (guest.c). */
void
ractor_board_tick(mrb_state *mrb)
{
  mrb_task *t = mrb->task.queues[MRB_TASK_QUEUE_READY];
  mrb->task.tick++;
  if (t && t->status == MRB_TASK_STATUS_RUNNING && t->timeslice > 0 && --t->timeslice == 0) mrb->task.switching = TRUE;
}

/* mruby raises SystemStackError when C comes this close to the end of the stack. */
#define STACK_HEADROOM 2048

void
ractor_board_stack(mrb_state *mrb, void *end)
{
  mrb_c_stack_limit_set(mrb, (char *)end + STACK_HEADROOM);
}

/* ---- what a Ractor prints with ----
 * PCs have mruby-io for that in each VM. On a board the IO is picoruby-machine's, which is the main VM's alone: it reads
 * from the USB and the UARTs. So the VM of the Ractors gets one that only writes. */

static mrb_int
write_one(mrb_state *mrb, mrb_value self, mrb_value v, bool line)
{
  int fd = mrb_integer(mrb_iv_get(mrb, self, MRB_SYM(fd)));
  mrb_value s = mrb_obj_as_string(mrb, v);
  mrb_int n = RSTRING_LEN(s);
  if (line && (n == 0 || RSTRING_PTR(s)[n - 1] != '\n')) s = mrb_str_cat_lit(mrb, mrb_str_dup(mrb, s), "\n"); /* in one piece */
  ractor_hal_write(fd, RSTRING_PTR(s), (int)RSTRING_LEN(s));
  return n;
}

static void
put(mrb_state *mrb, mrb_value self, mrb_value v)
{
  if (!mrb_array_p(v)) {
    int ai = mrb_gc_arena_save(mrb);
    write_one(mrb, self, v, true);
    mrb_gc_arena_restore(mrb, ai);
    return;
  }
  for (mrb_int i = 0; i < RARRAY_LEN(v); i++) {
    mrb_value e = mrb_ary_ref(mrb, v, i);
    if (mrb_array_p(e) && mrb_ary_ptr(e) == mrb_ary_ptr(v)) mrb_raise(mrb, E_ARGUMENT_ERROR, "recursive array");
    put(mrb, self, e);
  }
}

static mrb_value
io_puts(mrb_state *mrb, mrb_value self)
{
  const mrb_value *v;
  mrb_int n;
  mrb_get_args(mrb, "*", &v, &n);
  if (n == 0) put(mrb, self, mrb_str_new_lit(mrb, "\n"));
  for (mrb_int i = 0; i < n; i++) put(mrb, self, v[i]);
  return mrb_nil_value();
}

static mrb_value
io_write(mrb_state *mrb, mrb_value self)
{
  const mrb_value *v;
  mrb_int n, bytes = 0;
  mrb_get_args(mrb, "*", &v, &n);
  for (mrb_int i = 0; i < n; i++) bytes += write_one(mrb, self, v[i], false);
  return mrb_int_value(mrb, bytes);
}

static mrb_value
io_print(mrb_state *mrb, mrb_value self)
{
  io_write(mrb, self);
  return mrb_nil_value();
}

void
ractor_board_io_init(mrb_state *mrb)
{
  struct RClass *io = mrb_define_class_id(mrb, MRB_SYM(IO), mrb->object_class);
  mrb_define_method_id(mrb, io, MRB_SYM(puts), io_puts, MRB_ARGS_ANY());
  mrb_define_method_id(mrb, io, MRB_SYM(print), io_print, MRB_ARGS_ANY());
  mrb_define_method_id(mrb, io, MRB_SYM(write), io_write, MRB_ARGS_ANY());
  static const struct { int fd; const char *constant, *global; } streams[] = { { 1, "STDOUT", "$stdout" }, { 2, "STDERR", "$stderr" } };
  for (int i = 0; i < 2; i++) {
    mrb_value stream = mrb_obj_value(mrb_obj_alloc(mrb, MRB_TT_OBJECT, io));
    mrb_iv_set(mrb, stream, MRB_SYM(fd), mrb_fixnum_value(streams[i].fd));
    mrb_define_global_const(mrb, streams[i].constant, stream);
    mrb_gv_set(mrb, mrb_intern_cstr(mrb, streams[i].global), stream);
  }
}
#endif

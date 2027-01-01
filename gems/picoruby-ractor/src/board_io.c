/* What a Ractor prints with on a board. PCs have mruby-io for that in each VM. On a board the IO is picoruby-machine's,
 * which is the main VM's alone: it reads from the USB and the UARTs. So the VM of the Ractors gets one that only writes. */
#include "internal.h"

#if defined(PICORB_PLATFORM_RP2)
#include <mruby/array.h>
#include <mruby/class.h>
#include <mruby/string.h>
#include <mruby/variable.h>

int mrb_hal_write(int fd, const void *buf, int n); /* picoruby-machine; for core 1, ports/rp2350/hal.c */

static mrb_int
write_one(mrb_state *mrb, mrb_value self, mrb_value v, bool line)
{
  int fd = mrb_integer(mrb_iv_get(mrb, self, MRB_SYM(fd)));
  mrb_value s = mrb_obj_as_string(mrb, v);
  mrb_int n = RSTRING_LEN(s);
  if (line && (n == 0 || RSTRING_PTR(s)[n - 1] != '\n')) s = mrb_str_cat_lit(mrb, mrb_str_dup(mrb, s), "\n"); /* in one piece */
  mrb_hal_write(fd, RSTRING_PTR(s), (int)RSTRING_LEN(s));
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

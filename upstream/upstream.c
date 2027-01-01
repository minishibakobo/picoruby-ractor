
/* Runs the code above when its gem is initialized. upstream.rb puts this behind it. */
#include <mruby.h>
#include <mruby/class.h>
#include <mruby/compile.h>
#include <mruby/error.h>
#include <mruby/irep.h>
#include <mruby/proc.h>

static mrb_value
there_already(mrb_state *mrb, mrb_value self)
{
  (void)mrb; (void)self;
  return mrb_false_value();
}

void
UPSTREAM_INIT(mrb_state *mrb)
{
  mrb_ccontext read_only = { 0 };
  read_only.no_exec = TRUE;
  mrb_value proc = mrb_load_irep_cxt(mrb, UPSTREAM_CODE, &read_only);
  if (!mrb_proc_p(proc)) mrb_raise(mrb, mrb->eStandardError_class, "the code of the gem can not be read");
  mrb_value self = mrb_obj_new(mrb, mrb->object_class, 0, NULL);
  mrb_define_singleton_method(mrb, mrb_obj_ptr(self), "require_relative", there_already, MRB_ARGS_REQ(1));
  mrb_top_run(mrb, mrb_proc_ptr(proc), self, 0);
}

void
UPSTREAM_FINAL(mrb_state *mrb)
{
  (void)mrb;
}

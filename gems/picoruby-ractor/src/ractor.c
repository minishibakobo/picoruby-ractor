/* Ractor and Ractor::Port. */
#include "internal.h"
#include <mruby/debug.h>
#include <mruby/gc.h>

#if defined(MRB_USE_TASK_SCHEDULER)
#include "task.h"
#endif

/* ---- the pieces ---- */

struct letter { struct letter *next; ractor_message *m; };

typedef struct port {
  ractor_shared head;
  inbox *in;
  uint32_t id;
  bool closed;
  struct letter *first, **last;
  struct port *next, **prev;  /* in in->ports */
} port;

static uint32_t last_ractor_id, last_port_id;
static int running = 1;
static ractor *main_ractor;

#if !RACTOR_THREADS
static bool main_news;       /* something came that a parked task of the main VM may wait for */
#endif

static void port_free(ractor_shared *s);
static void ractor_free_shared(ractor_shared *s);
static const ractor_shared_type port_type = { { "Ractor::Port", ractor_shared_dfree }, "Ractor::Port", port_free };
static const ractor_shared_type ractor_type = { { "Ractor", ractor_shared_dfree }, "Ractor", ractor_free_shared };

struct RClass *
ractor_error(mrb_state *mrb, const char *name)
{
  return mrb_class_get_under(mrb, mrb_class_get(mrb, "Ractor"), name);
}

uint32_t
ractor_current_id(void)
{
  return ractor_vm_now->self->id;
}

static inbox *
inbox_new(uint32_t ractor_id)
{
  inbox *in = ractor_malloc(sizeof(*in));
  if (in == NULL) return NULL;
  *in = (inbox){ .refs = 1, .ractor_id = ractor_id };
  ractor_mutex_init(&in->mutex);
  ractor_cond_init(&in->cond);
  return in;
}

void
ractor_inbox_release(inbox *in)
{
  if (__atomic_sub_fetch(&in->refs, 1, __ATOMIC_ACQ_REL) != 0) return;
  ractor_mutex_destroy(&in->mutex);
  ractor_cond_destroy(&in->cond);
  ractor_free(in);
}

static port *
port_new(inbox *in)
{
  port *p = ractor_malloc(sizeof(*p));
  if (p == NULL) return NULL;
  memset(p, 0, sizeof(*p));
  ractor_shared_init(&p->head, &port_type);
  __atomic_add_fetch(&in->refs, 1, __ATOMIC_RELAXED);
  p->in = in;
  p->id = __atomic_add_fetch(&last_port_id, 1, __ATOMIC_RELAXED);
  p->last = &p->first;
  ractor_mutex_lock(&in->mutex);
  p->next = in->ports;
  p->prev = &in->ports;
  if (p->next) p->next->prev = &p->next;
  in->ports = p;
  ractor_mutex_unlock(&in->mutex);
  return p;
}

/* With the inbox locked: wakes who waits at it. */
static void
inbox_ring(inbox *in)
{
  ractor_cond_broadcast(&in->cond);
  in->fresh = true;
#if !RACTOR_THREADS
  if (in->host == NULL) main_news = true;
#endif
  ractor_host_ring(in->host, in);
}

/* With the inbox locked. What is waiting stays, for its Ractor to receive. */
static void
port_close_locked(port *p)
{
  if (p->closed) return;
  __atomic_store_n(&p->closed, true, __ATOMIC_RELEASE);
  *p->prev = p->next;
  if (p->next) p->next->prev = p->prev;
  inbox_ring(p->in);
}

static void
letters_free(struct letter *l)
{
  while (l) {
    struct letter *next = l->next;
    ractor_message_free(l->m);
    ractor_free(l);
    l = next;
  }
}

static void
port_close(port *p)
{
  ractor_mutex_lock(&p->in->mutex);
  port_close_locked(p);
  ractor_mutex_unlock(&p->in->mutex);
}

static void
port_free(ractor_shared *s)
{
  port *p = (port *)s;
  port_close(p);
  letters_free(p->first);
  ractor_inbox_release(p->in);
  ractor_free(p);
}

enum post { POSTED, POST_CLOSED, POST_NO_MEMORY };

/* Takes the message over, also when it can not be delivered. */
static enum post
port_post(port *p, ractor_message *m)
{
  struct letter *l = ractor_malloc(sizeof(*l));
  enum post r = l == NULL ? POST_NO_MEMORY : POSTED;
  if (l) {
    *l = (struct letter){ NULL, m };
    ractor_mutex_lock(&p->in->mutex);
    if (p->closed) {
      r = POST_CLOSED;
    }
    else {
      *p->last = l;
      p->last = &l->next;
      inbox_ring(p->in);
    }
    ractor_mutex_unlock(&p->in->mutex);
  }
  if (r != POSTED) {
    ractor_message_free(m);
    ractor_free(l);
  }
  return r;
}

static void
ractor_free_shared(ractor_shared *s)
{
  ractor *r = (ractor *)s;
  if (r->default_port) ractor_shared_release(&r->default_port->head);
  for (struct monitor *m = r->monitors, *next; m; m = next) {
    next = m->next;
    ractor_shared_release(&m->to->head);
    ractor_free(m);
  }
  ractor_message_free(r->start);
  ractor_message_free(r->result);
  ractor_cond_destroy(&r->ended_cond);
  if (r->in) ractor_inbox_release(r->in);
  ractor_free(r->name);
  ractor_free(r->loc);
  ractor_free(r);
}

static ractor *
ractor_alloc(void)
{
  ractor *r = ractor_malloc(sizeof(*r));
  if (r == NULL) return NULL;
  memset(r, 0, sizeof(*r));
  ractor_shared_init(&r->head, &ractor_type);
  ractor_cond_init(&r->ended_cond);
  r->id = __atomic_add_fetch(&last_ractor_id, 1, __ATOMIC_RELAXED);
  r->in = inbox_new(r->id);
  if (r->in) r->default_port = port_new(r->in);
  if (r->default_port == NULL) {
    ractor_shared_release(&r->head);
    return NULL;
  }
  return r;
}

/* ---- running ---- */

static mrb_value
start_read(reader *rd, void *ud)
{
  (void)ud;
  mrb_state *mrb = r_mrb(rd);
  mrb_value pair = mrb_ary_new_capa(mrb, 2);
  mrb_ary_push(mrb, pair, ractor_code_read(rd));
  mrb_ary_push(mrb, pair, r_value(rd));
  return pair;
}

#if RACTOR_VMS > 0

static mrb_value
arrive_body(mrb_state *mrb, void *ud)
{
  return ractor_message_read(mrb, ud, start_read, NULL);
}

#else

struct outcome { ractor *r; ractor_message *result; bool returned; };

static mrb_value
run_block(mrb_state *mrb, void *ud)
{
  struct outcome *o = ud;
  ractor *r = o->r;
  mrb_value pair = ractor_message_read(mrb, r->start, start_read, NULL);
  ractor_room_give();
  ractor_message_free(r->start);
  r->start = NULL;
  mrb_value args = RARRAY_PTR(pair)[1];
  ractor_shared_retain(&r->head);
  mrb_value self = ractor_shared_wrap(mrb, &r->head);
  mrb_value v = mrb_yield_with_class(mrb, RARRAY_PTR(pair)[0], RARRAY_LEN(args), RARRAY_PTR(args), self, mrb->object_class);
  o->returned = true;
  o->result = ractor_message_new(mrb, v, false);
  return mrb_nil_value();
}

#endif

struct pack { mrb_value v; ractor_message *m; };

static mrb_value
pack_body(mrb_state *mrb, void *ud)
{
  struct pack *p = ud;
  p->m = ractor_message_new(mrb, p->v, false);
  return mrb_nil_value();
}

static mrb_value
pack_text(mrb_state *mrb, void *ud)
{
  struct pack *p = ud;
  p->v = mrb_exc_new_str(mrb, E_RUNTIME_ERROR, mrb_format(mrb, "%T: %v", p->v, p->v));
  return pack_body(mrb, p);
}

/* NULL when there is no memory for any of it.
 * An exception that can not be sent as it is goes without its cause, or else as a RuntimeError with its text. */
static ractor_message *
failure_message(mrb_state *mrb, mrb_value exc)
{
  struct pack p = { exc, NULL };
  mrb_bool error = FALSE;
  mrb_protect_error(mrb, pack_body, &p, &error);
  if (!error) return p.m;
  if (mrb_exception_p(exc) && !mrb_frozen_p(mrb_basic_ptr(exc)) && !mrb_undef_p(mrb_iv_remove(mrb, exc, MRB_SYM(cause)))) {
    error = FALSE;
    mrb_protect_error(mrb, pack_body, &p, &error);
    if (!error) return p.m;
  }
  error = FALSE;
  mrb_protect_error(mrb, pack_text, &p, &error);
  return error ? NULL : p.m;
}

/* "#<Ractor:#2 name file.rb:3", for the rest to follow */
static mrb_value
label(mrb_state *mrb, ractor *r)
{
  mrb_value s = mrb_format(mrb, "#<Ractor:#%i", (mrb_int)r->id);
  if (r->name) mrb_str_concat(mrb, s, mrb_format(mrb, " %s", r->name));
  if (r->loc) mrb_str_concat(mrb, s, mrb_format(mrb, " %s", r->loc));
  return s;
}

struct report { ractor *r; mrb_value exc; };

static mrb_value
report_text(mrb_state *mrb, void *ud)
{
  struct report *a = ud;
  mrb_value s = label(mrb, a->r);
  mrb_str_cat_lit(mrb, s, "> terminated with exception:\n");
  mrb_value bt = mrb_exc_backtrace(mrb, a->exc);
  mrb_int n = mrb_array_p(bt) ? RARRAY_LEN(bt) : 0;
  if (n > 0) mrb_str_concat(mrb, s, mrb_format(mrb, "%v: ", RARRAY_PTR(bt)[0]));
  mrb_str_concat(mrb, s, mrb_format(mrb, "%v (%T)\n", mrb_obj_as_string(mrb, a->exc), a->exc));
  for (mrb_int i = 1; i < n; i++) mrb_str_concat(mrb, s, mrb_format(mrb, "\tfrom %v\n", RARRAY_PTR(bt)[i]));
  return s;
}

bool
ractor_ended_p(ractor *r)
{
  ractor_mutex_lock(&r->in->mutex);
  bool ended = r->ended;
  ractor_mutex_unlock(&r->in->mutex);
  return ended;
}

/* Tells a monitor's port how r has ended, and gives the reference to the port back. */
static void
tell_end(ractor *r, port *to)
{
  ractor_message *m = ractor_message_pair(&r->head, r->failed ? MRB_SYM(aborted) : MRB_SYM(exited));
  if (m) port_post(to, m);
  ractor_shared_release(&to->head);
}

void
ractor_end(ractor *r, ractor_message *result, bool failed)
{
  struct letter *left = NULL; /* nobody can receive it any more */
  ractor_host_leave(r->in->host);
  ractor_mutex_lock(&r->in->mutex);
  while (r->in->ports) {
    port *p = r->in->ports;
    port_close_locked(p);
    *p->last = left;
    left = p->first;
    p->first = NULL;
    p->last = &p->first;
  }
  r->result = result;
  r->failed = failed;
  r->ended = true;
  struct monitor *monitors = r->monitors;
  r->monitors = NULL;
  __atomic_sub_fetch(&running, 1, __ATOMIC_ACQ_REL);
  ractor_cond_broadcast(&r->ended_cond);
  ractor_mutex_unlock(&r->in->mutex);
#if !RACTOR_THREADS
  main_news = true;
#endif
  ractor_hosts_ring_all();
  letters_free(left);
  while (monitors) {
    struct monitor *m = monitors;
    monitors = m->next;
    tell_end(r, m->to);
    ractor_free(m);
  }
}

ractor_message *
ractor_failed_with(mrb_state *mrb, ractor *r, mrb_value exc)
{
  struct report a = { r, exc };
  mrb_bool error = FALSE;
  mrb_value text = mrb_protect_error(mrb, report_text, &a, &error);
  if (!error) ractor_hal_report(RSTRING_PTR(text), (size_t)RSTRING_LEN(text));
  return failure_message(mrb, exc);
}

#if RACTOR_VMS > 0

/* Ractor.__arrive: [block, arguments] of the Ractor that starts here */
static mrb_value
ractor_s_arrive(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  ractor *r = ractor_vm_now->self;
  ractor_message *m = r->start;
  r->start = NULL;
  mrb_bool error = FALSE;
  mrb_value pair = mrb_protect_error(mrb, arrive_body, m, &error);
  ractor_message_free(m);
  if (error) mrb_exc_raise(mrb, pair);
  return pair;
}

/* Ractor.__leave(value, true) or __leave(exception, false): the end of it */
static mrb_value
ractor_s_leave(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value v;
  mrb_bool ok;
  mrb_get_args(mrb, "ob", &v, &ok);
  ractor *r = ractor_vm_now->self;
  if (!ok) {
    ractor_guest_end(ractor_failed_with(mrb, r, v), true);
    return mrb_nil_value();
  }
  struct pack p = { v, NULL };
  mrb_bool error = FALSE;
  v = mrb_protect_error(mrb, pack_body, &p, &error);
  r->unsent = error;
  ractor_guest_end(error ? failure_message(mrb, v) : p.m, false);
  return mrb_nil_value();
}

#else

static void
ractor_main(void *arg)
{
  ractor *r = arg;
  struct outcome o = { r, NULL, false };
  bool failed = true, unsent = false;
#if defined(RACTOR_ROOM)
  ractor_vm *vm = ractor_room_open(ractor_message_bytes(r->start));
#else
  ractor_vm *vm = ractor_vm_take_spare();
  if (vm == NULL) vm = ractor_vm_open();
#endif
  if (vm) {
    vm->self = r;
    ractor_vm_now = vm;
    mrb_state *mrb = vm->mrb;
    mrb_bool error = FALSE;
    mrb_value v = mrb_protect_error(mrb, run_block, &o, &error);
    ractor_room_give(); /* where it did not get so far */
    failed = error && !o.returned;
    if (error && o.returned) {
      /* its value can not leave the VM: that is told to who asks for it */
      unsent = true;
      o.result = failure_message(mrb, v);
    }
    else if (error) {
      o.result = ractor_failed_with(mrb, r, v);
    }
    /* The VM goes before the others hear of it: when `value` returns, its memory is free again. */
#if defined(RACTOR_ROOM)
    ractor_room_close(vm);
#else
    ractor_vm_close(vm);
#endif
  }
  r->unsent = unsent;
  ractor_end(r, o.result, failed);
  ractor_shared_release(&r->head);
}

#endif

/* ---- waiting ---- */

/* Whether Task.pass can work here. */
static bool
can_pass(mrb_state *mrb)
{
#if defined(MRB_USE_TASK_SCHEDULER)
  return mrb->c != mrb->root_c && !mrb_task_across_c_boundary(mrb);
#else
  (void)mrb;
  return false;
#endif
}

/* Another task of this VM can run while the main Ractor waits: a wait then ends early and returns
 * `again`, for the Ruby code around it to give way and wait anew. */
static bool
give_way(mrb_state *mrb, int64_t *until)
{
#if defined(MRB_USE_TASK_SCHEDULER)
  if (!can_pass(mrb)) return false;
  bool ready = false;
  mrb_task_excl_enter(mrb); /* the timer moves tasks from one queue to the other */
  for (mrb_task *t = mrb->task.queues[MRB_TASK_QUEUE_READY]; t && !ready; t = t->next) ready = t->status == MRB_TASK_STATUS_READY;
  bool waiting = mrb->task.queues[MRB_TASK_QUEUE_WAITING] != NULL;
  mrb_task_excl_exit(mrb);
  if (ready) {
    *until = 0;
    return true;
  }
  if (waiting) {
    int64_t tick = ractor_now_us() + MRB_TICK_UNIT * 1000;
    if (tick < *until) *until = tick;
    return true;
  }
#endif
  return false;
}

#if !RACTOR_THREADS

/* A task of the main VM that waits while no Ractor has anything to do is suspended, so that the host of the VM sees
 * it idle. The scheduler's hook resumes it (ractor_main_wake): when what it waits for is there, or its time is over.
 * one: the port it receives from; end: the Ractor it joins; neither: a select, woken by any news. */
struct waiter {
  struct waiter *next;
  mrb_value task;
  port *one;
  ractor *end;
  int64_t deadline;
};
static struct waiter *waiters;
static int64_t waiters_next = RACTOR_FOREVER; /* the first of their deadlines, or before it */

static void
waiter_free(mrb_state *mrb, struct waiter *w)
{
  mrb_gc_unregister(mrb, w->task);
  if (w->one) ractor_shared_release(&w->one->head);
  if (w->end) ractor_shared_release(&w->end->head);
  ractor_free(w);
}

/* False when there is no memory for it: the task stays ready and asks again. */
static bool
main_park(mrb_state *mrb, port *one, ractor *end, int64_t deadline)
{
  mrb_value task = mrb_funcall_id(mrb, mrb_obj_value(mrb_class_get(mrb, "Task")), MRB_SYM(current), 0);
  for (struct waiter **at = &waiters, *w; (w = *at) != NULL; at = &w->next) {
    if (!mrb_obj_eq(mrb, w->task, task)) continue;
    *at = w->next; /* somebody else had resumed it */
    waiter_free(mrb, w);
    break;
  }
  struct waiter *w = ractor_malloc(sizeof(*w));
  if (w == NULL) return false;
  *w = (struct waiter){ waiters, task, one, end, deadline };
  mrb_gc_register(mrb, task);
  if (one) ractor_shared_retain(&one->head);
  if (end) ractor_shared_retain(&end->head);
  waiters = w;
  if (deadline < waiters_next) waiters_next = deadline;
  mrb_suspend_task(mrb, task);
  return true;
}

void
ractor_main_wake(mrb_state *mrb)
{
  if (waiters == NULL) return;
  int64_t now = ractor_now_us();
  if (!main_news && now < waiters_next) return;
  bool news = main_news;
  main_news = false;
  waiters_next = RACTOR_FOREVER;
  for (struct waiter **at = &waiters, *w; (w = *at) != NULL; ) {
    bool due = w->deadline <= now;
    if (w->one) due = due || w->one->first != NULL || w->one->closed;
    else if (w->end) due = due || w->end->ended;
    else due = due || news;
    if (due) {
      *at = w->next;
      mrb_resume_task(mrb, w->task);
      waiter_free(mrb, w);
    }
    else {
      if (w->deadline < waiters_next) waiters_next = w->deadline;
      at = &w->next;
    }
  }
}

/* The scheduler of the main VM collects garbage only when it has nothing to run, and a host that stops as soon as it
 * has its answer never sees that: what the Ractors of each request leave would stay. So who makes a Ractor or a Port
 * there takes a step of the collector, once enough of them are made for a new round of it. */
#define MAIN_MADE_PER_ROUND 128

static void
main_collect(mrb_state *mrb)
{
  static unsigned made;
  if (!ractor_vm_now->main) return;
  if (mrb->gc.state == MRB_GC_STATE_ROOT && ++made < MAIN_MADE_PER_ROUND) return;
  if (!mrb_gc_scheduler_pending(mrb)) return;
  made = 0;
  mrb_gc_step(mrb);
}

#endif

#ifdef RACTOR_LOOK_UP_US
/* Does what a signal that has come asks for, a trap or Interrupt, as the scheduler does between two tasks. */
static mrb_value
take_signal(mrb_state *mrb, void *ud)
{
  (void)ud;
  mrb_value top = mrb_obj_value(mrb->object_class);
  if (!mrb_const_defined(mrb, top, MRB_SYM(Signal))) return mrb_nil_value();
  mrb_value signal = mrb_const_get(mrb, top, MRB_SYM(Signal));
  if (!mrb_respond_to(mrb, signal, MRB_SYM(__dispatch_pending))) return mrb_nil_value();
  return mrb_funcall_id(mrb, signal, MRB_SYM(__dispatch_pending), 0);
}
#endif

bool
ractor_wait_at(mrb_state *mrb, ractor_cond *cond, ractor_mutex *mutex, int64_t until)
{
#ifdef RACTOR_LOOK_UP_US
  int64_t look_up = ractor_now_us() + RACTOR_LOOK_UP_US;
  if (ractor_vm_now->main && look_up < until) {
    ractor_cond_wait(cond, mutex, look_up);
    if (can_pass(mrb)) return true;
    mrb_bool raised = FALSE;
    ractor_mutex_unlock(mutex);
    int ai = mrb_gc_arena_save(mrb);
    mrb_value v = mrb_protect_error(mrb, take_signal, NULL, &raised);
    if (raised) ractor_vm_now->signal_raised = mrb_obj_ptr(v); /* in the arena until it is raised */
    else mrb_gc_arena_restore(mrb, ai);
    ractor_mutex_lock(mutex);
    return raised;
  }
#endif
  (void)mrb;
  ractor_room_idle(true);
  ractor_cond_wait(cond, mutex, until);
  ractor_room_idle(false);
  return false;
}

#if RACTOR_THREADS && defined(MRB_USE_TASK_SCHEDULER)
/* With GC.scheduler_driven the scheduler collects garbage when it has nothing to run. The main Ractor that waits for
 * another keeps it from that, so it takes the steps itself: what it has dropped may be the memory that others need.
 * Not for every byte as the scheduler does: an answer that comes soon would wait for the step. */
#define MAIN_BYTES_PER_ROUND (16 * 1024)

static bool
main_collect_due(mrb_state *mrb)
{
  if (!ractor_vm_now->main || !mrb_gc_scheduler_pending(mrb)) return false;
  return mrb->gc.state != MRB_GC_STATE_ROOT || mrb->gc.gc_debt >= 0 || mrb->gc.malloc_increase >= MAIN_BYTES_PER_ROUND;
}
#endif

/* ---- Ractor.pause: on a board nothing else may run while the flash is written ---- */

static struct mrb_context *paused_by; /* the task of the main VM that is in the block */
static int pauses;

/* Ractor.__pause(true or false) */
static mrb_value
ractor_s_pause(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_bool pause;
  mrb_get_args(mrb, "b", &pause);
  if (!ractor_vm_now->main) mrb_raise(mrb, ractor_error(mrb, "Error"), "only the main Ractor can pause the others");
  if (pause && pauses > 0 && paused_by != mrb->c) mrb_raise(mrb, ractor_error(mrb, "Error"), "another task has paused the Ractors");
  ractor_hal_hold(pause);
  pauses += pause ? 1 : -1;
  paused_by = pauses > 0 ? mrb->c : NULL;
  return mrb_nil_value();
}

/* Waits for a while: until the cond, the deadline or the end of a tick. True: return AGAIN.
 * one, end: what is waited for, where it is one port or the end of one Ractor. */
static bool
wait_or_give_way(mrb_state *mrb, ractor_cond *cond, ractor_mutex *mutex, int64_t deadline, port *one, ractor *end)
{
  if (pauses > 0 && ractor_vm_now->main && mrb->c == paused_by) {
    ractor_mutex_unlock(mutex);
    mrb_value e = mrb_exc_new_lit(mrb, ractor_error(mrb, "Error"), "waits for ever: the Ractors are paused");
    ractor_mutex_lock(mutex);
    ractor_vm_now->signal_raised = mrb_obj_ptr(e); /* in the arena until ractor_again raises it */
    return true;
  }
#if RACTOR_THREADS
  (void)one; (void)end;
  int64_t until = deadline;
  bool gave_way = give_way(mrb, &until);
#if defined(MRB_USE_TASK_SCHEDULER)
  if (until > 0 && main_collect_due(mrb)) {
    ractor_mutex_unlock(mutex);
    mrb_gc_step(mrb);
    ractor_mutex_lock(mutex);
    return false;
  }
#endif
  if (until > 0 && ractor_wait_at(mrb, cond, mutex, until)) gave_way = true;
  return gave_way;
#else
  (void)cond; (void)mutex;
  int64_t next, until = deadline;
  bool ran = ractor_hosts_turn(&next);
  if (ractor_vm_now->main && mrb->c != mrb->root_c && !mrb_task_across_c_boundary(mrb)) {
    /* the page goes on when there is nothing to do here */
    if (!ran) {
      if (deadline > ractor_now_us()) main_park(mrb, one, end, deadline);
      return true;
    }
    return ractor_hosts_turn_is_long() || (give_way(mrb, &until) && until == 0);
  }
  if (ran) return false;
  if (next < until) until = next;
  if (until == RACTOR_FOREVER) {
    mrb_raise(mrb, ractor_error(mrb, "Error"), "waits for ever: no other Ractor can run while a C function waits here");
  }
  int64_t us = until - ractor_now_us();
  if (us > 0) ractor_sleep_us(us);
  return false;
#endif
}

bool
ractor_shares_vm(void)
{
#if !RACTOR_THREADS
  if (ractor_vm_now->main) { /* its thread is that of the others */
    int64_t next;
    ractor_hosts_turn(&next);
    return true;
  }
#endif
  return ractor_vm_now->guest != NULL;
}

mrb_value
ractor_again(mrb_state *mrb)
{
  struct RObject *raised = ractor_vm_now->signal_raised;
  if (raised) {
    ractor_vm_now->signal_raised = NULL;
    mrb_exc_raise(mrb, mrb_obj_value(raised));
  }
  return mrb_const_get(mrb, mrb_obj_value(mrb_class_get(mrb, "Ractor")), MRB_SYM(AGAIN));
}

static int64_t
deadline_arg(mrb_value v)
{
  int64_t limit = RACTOR_FOREVER;
  if (mrb_string_p(v) && RSTRING_LEN(v) == sizeof(limit)) memcpy(&limit, RSTRING_PTR(v), sizeof(limit));
  return limit;
}

/* The first message on one of the ports. NULL when the time is over or the VM should give way. */
static ractor_message *
wait_letter(mrb_state *mrb, port **ports, mrb_int n, int64_t deadline, mrb_int *which, bool *gave_way)
{
  inbox *in = ractor_vm_now->self->in;
  *gave_way = false;
  ractor_mutex_lock(&in->mutex);
  while (ractor_vm_now->signal_raised == NULL) {
    bool closed = false;
    for (mrb_int i = 0; i < n; i++) closed |= ports[i]->closed && ports[i]->first == NULL;
    if (closed) {
      ractor_mutex_unlock(&in->mutex);
      mrb_raise(mrb, ractor_error(mrb, "ClosedError"), "The port was already closed");
    }
    for (mrb_int i = 0; i < n; i++) {
      struct letter *l = ports[i]->first;
      if (l) {
        ports[i]->first = l->next;
        if (l->next == NULL) ports[i]->last = &ports[i]->first;
        ractor_mutex_unlock(&in->mutex);
        ractor_message *m = l->m;
        ractor_free(l);
        *which = i;
        return m;
      }
    }
    if (*gave_way || (deadline != RACTOR_FOREVER && ractor_now_us() >= deadline)) break;
    if (ractor_park_for_inbox(mrb, in, deadline)) {
      *gave_way = true;
      break;
    }
    *gave_way = wait_or_give_way(mrb, &in->cond, &in->mutex, deadline, n == 1 ? ports[0] : NULL, NULL);
  }
  ractor_mutex_unlock(&in->mutex);
  return NULL;
}

mrb_value
ractor_wait_fd(mrb_state *mrb, int fd, bool write, int64_t deadline)
{
  int64_t now = ractor_now_us();
  if (ractor_fd_wait(fd, write, now)) return mrb_true_value();
  if (deadline != RACTOR_FOREVER && deadline <= now) return mrb_nil_value();
  if (ractor_park_for_fd(mrb, fd, write, deadline)) return ractor_again(mrb);
  ractor_room_idle(true);
  bool ready = ractor_fd_wait(fd, write, deadline);
  ractor_room_idle(false);
  return ready ? mrb_true_value() : mrb_nil_value();
}

/* Ractor.__wait_fd(fd, write, deadline) */
static mrb_value
ractor_s_wait_fd(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_int fd;
  mrb_bool write;
  mrb_value limit;
  mrb_get_args(mrb, "ibo", &fd, &write, &limit);
  return ractor_wait_fd(mrb, (int)fd, write, deadline_arg(limit));
}

/* ---- Ractor ---- */

static ractor *
ractor_of(mrb_state *mrb, mrb_value self)
{
  return ractor_shared_get(mrb, self, &ractor_type);
}

static port *
port_of(mrb_state *mrb, mrb_value self)
{
  return ractor_shared_get(mrb, self, &port_type);
}

static mrb_value
wrap(mrb_state *mrb, ractor_shared *s)
{
  ractor_shared_retain(s);
  return ractor_shared_wrap(mrb, s);
}

struct start { struct RProc *block; mrb_value args; };

static void
start_write(writer *w, void *ud)
{
  struct start *s = ud;
  ractor_code_write(w, s->block, mrb_nil_value());
  w_value(w, s->args);
}

static char *
copy_string(mrb_value v)
{
  size_t n = (size_t)RSTRING_LEN(v);
  char *s = ractor_malloc(n + 1);
  if (s) {
    memcpy(s, RSTRING_PTR(v), n);
    s[n] = '\0';
  }
  return s;
}

/* Ractor.__start(name, args, block) */
static mrb_value
ractor_s_start(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value name, args, block;
  mrb_get_args(mrb, "oAo", &name, &args, &block);
#if !RACTOR_THREADS
  main_collect(mrb);
#endif
  struct start s = { mrb_proc_ptr(block), args };
  if (ractor_vm_now->main) {
    ractor_export_begin();
    ractor_loaded_note(mrb);
  }
  ractor_message *m = ractor_message_build(mrb, false, start_write, &s);
  ractor_export_end(mrb);

  ractor *r = ractor_alloc();
  if (r == NULL) {
    ractor_message_free(m);
    RACTOR_OOM(mrb);
  }
  r->start = m;
  if (mrb_string_p(name)) r->name = copy_string(name);
  int32_t line;
  const char *file;
  if (!MRB_PROC_CFUNC_P(s.block) && mrb_debug_get_position(mrb, s.block->body.irep, 0, &line, &file)) {
    r->loc = copy_string(mrb_format(mrb, "%s:%d", file, (int)line));
  }
  mrb_value v = wrap(mrb, &r->head); /* and the first reference is the thread's */
  __atomic_add_fetch(&running, 1, __ATOMIC_ACQ_REL);
#if RACTOR_VMS > 0
  bool started = ractor_guest_start(r);
#elif defined(RACTOR_ROOM)
  bool started = ractor_room_start(ractor_main, r);
#else
  bool started = ractor_thread_start(ractor_main, r);
#endif
  if (!started) {
    __atomic_sub_fetch(&running, 1, __ATOMIC_ACQ_REL);
    ractor_shared_release(&r->head);
    mrb_raise(mrb, ractor_error(mrb, "Error"), "can not start a thread for the Ractor");
  }
  return v;
}

static mrb_value
ractor_s_current(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  return wrap(mrb, &ractor_vm_now->self->head);
}

static mrb_value
ractor_s_main(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  return wrap(mrb, &main_ractor->head);
}

static mrb_value
ractor_s_main_p(mrb_state *mrb, mrb_value klass)
{
  (void)mrb; (void)klass;
  return mrb_bool_value(ractor_vm_now->main);
}

static mrb_value
ractor_s_count(mrb_state *mrb, mrb_value klass)
{
  (void)mrb; (void)klass;
  return mrb_int_value(mrb, __atomic_load_n(&running, __ATOMIC_ACQUIRE));
}

/* ractor_vm_gems.c, which the build writes: the names in ractor_capabilities.json that are true */
extern const char *const ractor_features[];
extern const int ractor_features_n;

/* Ractor.supports?(:socket): whether a Ractor of this build can use it. Not in CRuby: cruby/ractor_supports.rb */
static mrb_value
ractor_s_supports_p(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value v = mrb_get_arg1(mrb);
  if (!mrb_symbol_p(v)) mrb_raisef(mrb, E_TYPE_ERROR, "%v is not a symbol", mrb_inspect(mrb, v));
  const char *name = mrb_sym_name(mrb, mrb_symbol(v));
  for (int i = 0; i < ractor_features_n; i++) {
    if (strcmp(ractor_features[i], name) == 0) return mrb_true_value();
  }
  return mrb_false_value();
}

static mrb_value
ractor_s_shareable_p(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  return mrb_bool_value(ractor_shareable_p(mrb, mrb_get_arg1(mrb)));
}

static mrb_value
ractor_s_freeze_deep(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  return ractor_make_shareable(mrb, mrb_get_arg1(mrb));
}

static mrb_value
ractor_s_copy(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  ractor_message *m = ractor_message_new(mrb, mrb_get_arg1(mrb), false);
  mrb_value v = ractor_message_load(mrb, m);
  ractor_message_free(m);
  return v;
}

/* Ractor.__isolate(block, self, lambda): the block as another Ractor would get it. */
struct isolate { struct RProc *block; mrb_value self; };

static void
isolate_write(writer *w, void *ud)
{
  struct isolate *s = ud;
  ractor_code_write(w, s->block, s->self);
}

static mrb_value
isolate_read(reader *r, void *ud)
{
  (void)ud;
  return ractor_code_read(r);
}

static mrb_value
ractor_s_isolate(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value block, self;
  mrb_bool lambda;
  mrb_get_args(mrb, "oob", &block, &self, &lambda);
  struct isolate s = { mrb_proc_ptr(block), self };
  if (ractor_vm_now->main) ractor_export_begin();
  ractor_message *m = ractor_message_build(mrb, false, isolate_write, &s);
  ractor_export_end(mrb);
  mrb_value v = ractor_message_read(mrb, m, isolate_read, NULL);
  ractor_message_free(m);
  if (lambda) mrb_proc_ptr(v)->flags |= MRB_PROC_STRICT;
  ractor_shareable_proc_mark(mrb, v);
  return mrb_obj_freeze(mrb, v);
}

/* Ractor.__after(seconds): a time limit. The bytes of an int64_t, for the Integer of a small VM would
   overflow after half an hour. */
static mrb_value
ractor_s_after(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_float seconds;
  mrb_get_args(mrb, "f", &seconds);
  double us = (double)seconds * 1e6;
  int64_t limit = us < 1e18 ? ractor_now_us() + (int64_t)us : RACTOR_FOREVER;
  return mrb_str_new(mrb, (const char *)&limit, sizeof(limit));
}

/* Ractor.__select(ports, deadline): [port, message], nil when the time is over, or AGAIN */
static mrb_value
ractor_s_select(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value ary, limit;
  mrb_get_args(mrb, "Ao", &ary, &limit);
  mrb_int n = RARRAY_LEN(ary), which = 0;
  mrb_value buf = mrb_str_new(mrb, NULL, (n + 1) * (mrb_int)sizeof(port *));
  /* a short string lives inside its object, where nothing is aligned for pointers */
  port **ports = (port **)(((uintptr_t)RSTRING_PTR(buf) + sizeof(port *) - 1) & ~(uintptr_t)(sizeof(port *) - 1));
  for (mrb_int i = 0; i < n; i++) {
    ports[i] = port_of(mrb, RARRAY_PTR(ary)[i]);
    if (ports[i]->in != ractor_vm_now->self->in) {
      mrb_raise(mrb, ractor_error(mrb, "Error"), "only allowed from the creating ractor");
    }
    for (mrb_int k = 0; k < i; k++) {
      if (ports[k] == ports[i]) mrb_raise(mrb, E_ARGUMENT_ERROR, "already added");
    }
  }
  bool gave_way;
  ractor_message *m = wait_letter(mrb, ports, n, deadline_arg(limit), &which, &gave_way);
  if (m == NULL) return gave_way ? ractor_again(mrb) : mrb_nil_value();
  mrb_value v = ractor_message_take(mrb, m);
  return mrb_assoc_new(mrb, RARRAY_PTR(ary)[which], v);
}

static mrb_value
ractor_name(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  return r->name ? mrb_str_new_cstr(mrb, r->name) : mrb_nil_value();
}

static mrb_value
ractor_default_port(mrb_state *mrb, mrb_value self)
{
  return wrap(mrb, &ractor_of(mrb, self)->default_port->head);
}

static mrb_value
ractor_alive_p(mrb_state *mrb, mrb_value self)
{
  return mrb_bool_value(!ractor_ended_p(ractor_of(mrb, self)));
}

static mrb_value
ractor_inspect(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  mrb_value s = label(mrb, r);
  mrb_str_cat_cstr(mrb, s, ractor_ended_p(r) ? " terminated>" : " running>");
  return s;
}

/* #__join: once it has ended, whether a value is there to take, not an exception; or AGAIN */
static mrb_value
ractor_join(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  if (r == ractor_vm_now->self) mrb_raise(mrb, ractor_error(mrb, "Error"), "can not wait for the running Ractor itself");
  bool gave_way = false;
  ractor_mutex_lock(&r->in->mutex);
  if (!r->ended) gave_way = ractor_park_for_end(mrb, r);
  if (!r->ended && !gave_way) {
    ractor_mutex_unlock(&r->in->mutex);
    if (!ractor_host_blocks(r)) {
      mrb_raise(mrb, ractor_error(mrb, "Error"), "waits for ever: the Ractor can not run while a C function waits here");
    }
    ractor_mutex_lock(&r->in->mutex);
    while (!r->ended && !gave_way) {
      gave_way = wait_or_give_way(mrb, &r->ended_cond, &r->in->mutex, RACTOR_FOREVER, NULL, r);
    }
    ractor_mutex_unlock(&r->in->mutex);
    ractor_host_unblocks();
    ractor_mutex_lock(&r->in->mutex);
  }
  bool ended = r->ended, failed = r->failed;
  ractor_mutex_unlock(&r->in->mutex);
  return ended && !ractor_vm_now->signal_raised ? mrb_bool_value(!failed) : ractor_again(mrb);
}

/* #__value: its value, or the exception that ended it raised. Either goes to one Ractor, one time. */
static mrb_value
ractor_value(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  uint32_t me = ractor_current_id();
  ractor_mutex_lock(&r->in->mutex);
  if (r->taker == 0) r->taker = me;
  bool mine = r->taker == me, taken = mine && r->taken;
  ractor_message *m = NULL;
  if (mine && !taken) {
    r->taken = true;
    m = r->result;
    r->result = NULL;
  }
  ractor_mutex_unlock(&r->in->mutex);
  if (!mine) mrb_raise(mrb, ractor_error(mrb, "Error"), "Only the successor ractor can take a value");
  if (taken) mrb_raise(mrb, ractor_error(mrb, "Error"), "The value was already taken");
  mrb_value v = m ? ractor_message_take(mrb, m) : mrb_nil_value();
  if ((r->unsent || r->failed) && !mrb_exception_p(v)) v = mrb_obj_value(mrb->nomem_err); /* there was no memory for it */
  if (r->unsent) mrb_exc_raise(mrb, v);
  if (!r->failed) return v;
  mrb_value e = mrb_exc_new_lit(mrb, ractor_error(mrb, "RemoteError"), "thrown by remote Ractor.");
  mrb_iv_set(mrb, e, MRB_IVSYM(ractor), self);
  mrb_exc_raise_with_cause(mrb, e, v);
}

static mrb_value
ractor_monitor(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  port *p = port_of(mrb, mrb_get_arg1(mrb));
  struct monitor *m = ractor_malloc(sizeof(*m));
  if (m == NULL) RACTOR_OOM(mrb);
  ractor_shared_retain(&p->head);
  ractor_mutex_lock(&r->in->mutex);
  bool ended = r->ended;
  if (!ended) {
    *m = (struct monitor){ r->monitors, p };
    r->monitors = m;
  }
  ractor_mutex_unlock(&r->in->mutex);
  if (ended) {
    ractor_free(m);
    tell_end(r, p);
  }
  return mrb_bool_value(!ended);
}

static mrb_value
ractor_unmonitor(mrb_state *mrb, mrb_value self)
{
  ractor *r = ractor_of(mrb, self);
  port *p = port_of(mrb, mrb_get_arg1(mrb));
  struct monitor *found = NULL;
  ractor_mutex_lock(&r->in->mutex);
  for (struct monitor **m = &r->monitors; *m; m = &(*m)->next) {
    if ((*m)->to != p) continue;
    found = *m;
    *m = found->next;
    break;
  }
  ractor_mutex_unlock(&r->in->mutex);
  if (found) {
    ractor_shared_release(&p->head);
    ractor_free(found);
  }
  return self;
}

/* ---- Ractor::Port ---- */

static mrb_value
port_s_new(mrb_state *mrb, mrb_value klass)
{
#if !RACTOR_THREADS
  main_collect(mrb);
#endif
  (void)klass;
  port *p = port_new(ractor_vm_now->self->in);
  if (p == NULL) RACTOR_OOM(mrb);
  return ractor_shared_wrap(mrb, &p->head);
}

/* #__send(obj, move) */
static mrb_value
port_send(mrb_state *mrb, mrb_value self)
{
  port *p = port_of(mrb, self);
  mrb_value v;
  mrb_bool move = FALSE;
  mrb_get_args(mrb, "o|b", &v, &move);
  /* an early look, so that a move to a closed port leaves the object alone */
  if (__atomic_load_n(&p->closed, __ATOMIC_ACQUIRE)) {
    mrb_raise(mrb, ractor_error(mrb, "ClosedError"), "The port was already closed");
  }
  switch (port_post(p, ractor_message_new(mrb, v, move))) {
  case POST_CLOSED: mrb_raise(mrb, ractor_error(mrb, "ClosedError"), "The port was already closed");
  case POST_NO_MEMORY: RACTOR_OOM(mrb);
  case POSTED: break;
  }
  return self;
}

/* #__receive(deadline): the message, nil when the time is over, or AGAIN */
static mrb_value
port_receive(mrb_state *mrb, mrb_value self)
{
  port *p = port_of(mrb, self);
  mrb_value limit;
  mrb_get_args(mrb, "o", &limit);
  if (p->in != ractor_vm_now->self->in) {
    mrb_raise(mrb, ractor_error(mrb, "Error"), "only allowed from the creator Ractor of this port");
  }
  mrb_int which;
  bool gave_way;
  ractor_message *m = wait_letter(mrb, &p, 1, deadline_arg(limit), &which, &gave_way);
  if (m == NULL) return gave_way ? ractor_again(mrb) : mrb_nil_value();
  return ractor_message_take(mrb, m);
}

static mrb_value
port_close_m(mrb_state *mrb, mrb_value self)
{
  port *p = port_of(mrb, self);
  if (p->in != ractor_vm_now->self->in) {
    mrb_raise(mrb, ractor_error(mrb, "Error"), "closing port by other ractors is not allowed");
  }
  port_close(p);
  return self;
}

static mrb_value
port_closed_p(mrb_state *mrb, mrb_value self)
{
  port *p = port_of(mrb, self);
  ractor_mutex_lock(&p->in->mutex);
  bool closed = p->closed;
  ractor_mutex_unlock(&p->in->mutex);
  return mrb_bool_value(closed);
}

static mrb_value
port_inspect(mrb_state *mrb, mrb_value self)
{
  port *p = port_of(mrb, self);
  return mrb_format(mrb, "#<Ractor::Port to:#%i id:%i>", (mrb_int)p->in->ractor_id, (mrb_int)p->id);
}

/* ---- */

/* Two wrappers of one shared object never live at once, but a wrapper can go and come back: equality and
 * the key of a Hash go by the shared object. */
static mrb_value
shared_eql(mrb_state *mrb, mrb_value self)
{
  ractor_shared *a = ractor_shared_ptr(self);
  return mrb_bool_value(a != NULL && a == ractor_shared_ptr(mrb_get_arg1(mrb)));
}

static mrb_value
shared_hash(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, (mrb_int)((uintptr_t)ractor_shared_ptr(self) >> 4 & 0x3fffffff));
}

/* The same number in every Ractor. */
static mrb_value
shared_object_id(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, (mrb_int)((uintptr_t)ractor_shared_ptr(self) >> 2 & 0x3fffffff));
}

static mrb_value
no_allocator(mrb_state *mrb, mrb_value self)
{
  bool klass = mrb_type(self) == MRB_TT_CLASS;
  mrb_raisef(mrb, E_TYPE_ERROR, "allocator undefined for %C", klass ? mrb_class_ptr(self) : mrb_obj_class(mrb, self));
}

/* Ractor.__storage: the Hash behind Ractor[:key]. Every VM has this class for itself, and so a storage. */
static mrb_value
ractor_s_storage(mrb_state *mrb, mrb_value klass)
{
  mrb_value *own = ractor_guest_storage();
  if (own) return *own;
  mrb_value h = mrb_iv_get(mrb, klass, MRB_SYM(__storage));
  if (mrb_nil_p(h)) {
    h = mrb_hash_new(mrb);
    mrb_obj_iv_set_force(mrb, mrb_obj_ptr(klass), MRB_SYM(__storage), h);
  }
  return h;
}

static mrb_value
kernel_at_exit(mrb_state *mrb, mrb_value self)
{
  (void)self;
  mrb_raise(mrb, ractor_error(mrb, "IsolationError"), "can not call at_exit from non-main Ractors");
}

static void
sleep_idle(int64_t us)
{
  ractor_room_idle(true);
  ractor_sleep_us(us);
  ractor_room_idle(false);
}

/* A VM without mruby-task has no sleep of its own. */
static mrb_value
kernel_sleep(mrb_state *mrb, mrb_value self)
{
  (void)self;
  mrb_float sec = 0;
  if (mrb_get_args(mrb, "|f", &sec) == 0) {
    if (ractor_park_for_time(mrb, RACTOR_FOREVER)) return mrb_nil_value();
    while (true) sleep_idle(1000000);
  }
  if (sec < 0) mrb_raise(mrb, E_ARGUMENT_ERROR, "time interval must not be negative");
  int64_t start = ractor_now_us();
  if (ractor_park_for_time(mrb, start + (int64_t)(sec * 1000000))) return mrb_int_value(mrb, (mrb_int)(sec + 0.5));
  sleep_idle((int64_t)(sec * 1000000));
  return mrb_int_value(mrb, (mrb_int)((ractor_now_us() - start + 500000) / 1000000));
}

static mrb_value
kernel_sleep_ms(mrb_state *mrb, mrb_value self)
{
  (void)self;
  mrb_int ms;
  mrb_get_args(mrb, "i", &ms);
  if (ms > 0 && !ractor_park_for_time(mrb, ractor_now_us() + (int64_t)ms * 1000)) sleep_idle((int64_t)ms * 1000);
  return mrb_int_value(mrb, ms);
}

static void
define_shared_methods(mrb_state *mrb, struct RClass *c)
{
  MRB_SET_INSTANCE_TT(c, MRB_TT_CDATA);
  mrb_define_method_id(mrb, c, MRB_OPSYM(eq), shared_eql, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM_Q(eql), shared_eql, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM(hash), shared_hash, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_SYM(object_id), shared_object_id, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_SYM(__id__), shared_object_id, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_SYM(initialize_copy), no_allocator, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, c, MRB_SYM(allocate), no_allocator, MRB_ARGS_NONE());
}

void
mrb_picoruby_ractor_gem_init(mrb_state *mrb)
{
  bool main = ractor_vm_now == NULL;
  if (main) {
    RACTOR_MAIN_INIT(mrb);
    ractor_vm_init_main(mrb);
    main_ractor = ractor_alloc();
    if (main_ractor == NULL) RACTOR_OOM(mrb);
    ractor_vm_now->self = main_ractor;
#if !RACTOR_THREADS
    ractor_hosts_init(mrb);
#endif
  }

  struct RClass *r = mrb_define_class_id(mrb, MRB_SYM(Ractor), mrb->object_class);
  define_shared_methods(mrb, r);
  struct RClass *error = mrb_define_class_under_id(mrb, r, MRB_SYM(Error), E_RUNTIME_ERROR);
  mrb_define_class_under_id(mrb, r, MRB_SYM(RemoteError), error);
  mrb_define_class_under_id(mrb, r, MRB_SYM(IsolationError), error);
  mrb_define_class_under_id(mrb, r, MRB_SYM(MovedError), error);
  mrb_define_class_under_id(mrb, r, MRB_SYM(UnsafeError), error);
  mrb_define_class_under_id(mrb, r, MRB_SYM(ClosedError), mrb_class_get_id(mrb, MRB_SYM(StopIteration)));
  mrb_define_const_id(mrb, r, MRB_SYM(AGAIN), mrb_obj_new(mrb, mrb->object_class, 0, NULL));

  mrb_define_class_method_id(mrb, r, MRB_SYM(__start), ractor_s_start, MRB_ARGS_REQ(3));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__isolate), ractor_s_isolate, MRB_ARGS_REQ(3));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__select), ractor_s_select, MRB_ARGS_REQ(2));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__after), ractor_s_after, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__wait_fd), ractor_s_wait_fd, MRB_ARGS_REQ(3));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__freeze), ractor_s_freeze_deep, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__copy), ractor_s_copy, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__storage), ractor_s_storage, MRB_ARGS_NONE());
#if RACTOR_VMS > 0
  mrb_define_class_method_id(mrb, r, MRB_SYM(__arrive), ractor_s_arrive, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, r, MRB_SYM(__leave), ractor_s_leave, MRB_ARGS_REQ(2));
#endif
  mrb_define_class_method_id(mrb, r, MRB_SYM(current), ractor_s_current, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, r, MRB_SYM(main), ractor_s_main, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, r, MRB_SYM_Q(main), ractor_s_main_p, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, r, MRB_SYM(__pause), ractor_s_pause, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, r, MRB_SYM(count), ractor_s_count, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, r, MRB_SYM_Q(supports), ractor_s_supports_p, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, r, MRB_SYM_Q(shareable), ractor_s_shareable_p, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, r, MRB_SYM(name), ractor_name, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(default_port), ractor_default_port, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM_Q(alive), ractor_alive_p, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(inspect), ractor_inspect, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(to_s), ractor_inspect, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(__join), ractor_join, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(__value), ractor_value, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, r, MRB_SYM(monitor), ractor_monitor, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, r, MRB_SYM(unmonitor), ractor_unmonitor, MRB_ARGS_REQ(1));

  struct RClass *p = mrb_define_class_under_id(mrb, r, MRB_SYM(Port), mrb->object_class);
  define_shared_methods(mrb, p);
  mrb_define_class_method_id(mrb, p, MRB_SYM(new), port_s_new, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, p, MRB_SYM(__send), port_send, MRB_ARGS_ARG(1, 1));
  mrb_define_method_id(mrb, p, MRB_SYM(__receive), port_receive, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, p, MRB_SYM(close), port_close_m, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, p, MRB_SYM_Q(closed), port_closed_p, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, p, MRB_SYM(inspect), port_inspect, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, p, MRB_SYM(to_s), port_inspect, MRB_ARGS_NONE());

  ractor_table_init(mrb, r);

  if (!main) {
    mrb_define_method_id(mrb, mrb->module_class, MRB_SYM(const_missing), ractor_const_missing, MRB_ARGS_REQ(1));
    mrb_define_method_id(mrb, mrb->kernel_module, MRB_SYM(at_exit), kernel_at_exit, MRB_ARGS_BLOCK());
    if (!mrb_respond_to(mrb, mrb_top_self(mrb), MRB_SYM(sleep))) {
      mrb_define_method_id(mrb, mrb->kernel_module, MRB_SYM(sleep), kernel_sleep, MRB_ARGS_OPT(1));
      mrb_define_method_id(mrb, mrb->kernel_module, MRB_SYM(sleep_ms), kernel_sleep_ms, MRB_ARGS_REQ(1));
    }
  }
}

void
mrb_picoruby_ractor_gem_final(mrb_state *mrb)
{
  (void)mrb;
}

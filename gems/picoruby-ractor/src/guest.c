/* Ractors as tasks of a few VMs (RACTOR_VMS=n), instead of one VM and one thread for each.
 *
 * This is what PCs and Linux get without RACTOR_VMS, with a VM for each core that the process may use, 7 at most.
 *
 * There are at most n VMs besides the main one, each on a thread of its own: one for each core that is to
 * spare. A new Ractor becomes a task (mruby-task) of the VM with the fewest Ractors. Nothing it could change
 * is in the reach of its neighbours: the classes are frozen, global variables are refused, and what goes from
 * one to the other is a message, a copy, as between VMs. A wait parks the task and lets the others run. */
#include "internal.h"

#if RACTOR_VMS > 0

#include "task.h"
#if defined(PICORB_ALLOC_ESTALLOC)
#include "picorb_heap.h"
#endif
#if !RACTOR_THREADS
/* hal.h of picoruby-machine, which does not go together with mruby/irep.h */
void picorb_scheduler_service_add(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud);
#endif

/* The order in which a VM runs its Ractors. One whose wait is over runs before those that only compute, and
 * interrupts them: what it has to do is short as a rule, and somebody waits for it. When its slice was not enough,
 * it computes as well, and lines up with the others. Neither side gets more than half of the time while the other
 * has something to do (host->debt). */
enum { FIRST = 0, URGENT = 64, COMPUTES = 128, PARKED = 255 };
#define DEBT_US ((int64_t)MRB_TICK_UNIT * 1000 * MRB_TIMESLICE_TICK_COUNT)

struct host {
  ractor_mutex mutex;
  ractor_poller *poller;
  bool signal;                 /* something came that a parked task may wait for */
  bool sleeps;                 /* its thread waits at the poller: ring */
  bool ends;                   /* a Ractor has ended, and one here waits for some end */
  inbox *rung;                 /* where messages came, by in->rung_next */
  struct ractor *arrivals;     /* new Ractors, by r->next */
  int load;                    /* its Ractors */
  ractor_vm *vm;
  bool runs;                   /* has its VM and its thread */
  bool gives_way;              /* the task that runs only computes: interrupt it when something comes */
  int end_waits;               /* its tasks that wait for the end of another */
  struct ractor *blocks_for;   /* its thread waits for the end of this one: nothing here runs till then */
  /* only its own thread looks at these: */
  struct guest *guests;
  int64_t next;                /* no parked task has a deadline before this */
  struct guest **by_fd;        /* who waits for each descriptor, by g->fd_next */
  int by_fd_cap, fd_waits;
  int slices;                  /* since the descriptors were looked at */
  int computing;               /* how many of the ready tasks are not urgent */
  int64_t debt;                /* the microseconds that the urgent ones had more than those */
#if defined(PICORB_ALLOC_ESTALLOC)
  size_t much;                 /* so many bytes of a Ractor that ends are worth a collection */
  size_t seen_bytes, seen_live; /* the counts of the collector when it was last looked at, */
  size_t seen_used;            /* and the least of the heap in use since the last collection for this */
#endif
#if !RACTOR_THREADS
  bool in_turn;
#endif
};

struct guest {
  struct guest *next, **prev;  /* in host->guests */
  struct ractor *r;
  mrb_value task, storage;
  mrb_task *t;
  enum { RUNS, FOR_INBOX, FOR_END, FOR_TIME, FOR_FD } waits;
  struct ractor *other;        /* whose end it waits for */
  int64_t deadline;
  bool gave_way;               /* it has waited: the Task.pass that follows in Ruby has nothing left to do */
  int fd;
  bool write;
  struct guest *fd_next;
  bool leaves;                 /* it has ended, and others hear of it when its memory is free: */
  bool failed;
  ractor_message *result;
};

static struct host hosts[RACTOR_VMS];
static ractor_mutex hosts_mutex = RACTOR_MUTEX_INITIALIZER;
static bool hosts_ready;
static int hosts_n = RACTOR_VMS;

/* With the lock of h. */
static void
host_signal(struct host *h)
{
  h->signal = true;
  if (h->sleeps) {
    h->sleeps = false;
    ractor_poller_ring(h->poller);
  }
  if (h->gives_way) {
    h->gives_way = false;
    __atomic_store_n(&h->vm->mrb->task.switching, TRUE, __ATOMIC_RELAXED); /* as the timer does at the end of a slice */
  }
}

void
ractor_host_ring(struct host *h, inbox *in)
{
  if (h == NULL) return;
  ractor_mutex_lock(&h->mutex);
  if (!in->rung) {
    in->rung = true;
    in->rung_next = h->rung;
    h->rung = in;
    __atomic_add_fetch(&in->refs, 1, __ATOMIC_RELAXED);
  }
  host_signal(h);
  ractor_mutex_unlock(&h->mutex);
}

/* A Ractor has ended. Its VM has room for another before anybody hears of it. */
void
ractor_host_leave(struct host *h)
{
  if (h) __atomic_sub_fetch(&h->load, 1, __ATOMIC_RELAXED);
}

void
ractor_hosts_ring_all(void)
{
  for (int i = 0; i < RACTOR_VMS; i++) {
    struct host *h = &hosts[i];
    /* who waits for an end was counted under the lock that the end was noted with */
    if (!__atomic_load_n(&h->runs, __ATOMIC_ACQUIRE) || __atomic_load_n(&h->end_waits, __ATOMIC_ACQUIRE) == 0) continue;
    ractor_mutex_lock(&h->mutex);
    h->ends = true;
    host_signal(h);
    ractor_mutex_unlock(&h->mutex);
  }
}

static struct guest *
guest_now(void)
{
  return ractor_vm_now->guest;
}

/* Lets the other Ractors of the VM run until the wait may be over. False where the task can not stop, inside
 * a block that a C function called: the thread has to wait then, and the VM with it. */
static bool
park(mrb_state *mrb, int waits, struct ractor *other, int64_t deadline)
{
  struct guest *g = guest_now();
  if (g == NULL || mrb_task_across_c_boundary(mrb)) return false;
  g->waits = waits;
  g->other = other;
  g->deadline = deadline;
  /* The queue of the suspended tasks is a list, looked through from its head: the last to stop goes there, so that
   * those who wait for long do not slow down those who come and go. */
  g->t->priority = FIRST;
  mrb_suspend_task(mrb, g->task);
  g->t->priority = PARKED;
  g->gave_way = waits != FOR_TIME; /* no pass comes after a sleep */
  return true;
}

/* With the lock of its inbox */
bool
ractor_park_for_inbox(mrb_state *mrb, inbox *in, int64_t deadline)
{
  if (!park(mrb, FOR_INBOX, NULL, deadline)) return false;
  in->fresh = false;
  return true;
}

/* With the lock of r->in */
bool
ractor_park_for_end(mrb_state *mrb, struct ractor *r)
{
  if (!park(mrb, FOR_END, r, RACTOR_FOREVER)) return false;
  __atomic_add_fetch(&guest_now()->r->in->host->end_waits, 1, __ATOMIC_ACQ_REL);
  return true;
}

static ractor_mutex blocks_mutex = RACTOR_MUTEX_INITIALIZER;

/* A thread that waits inside a C function holds up all Ractors of its VM. When the one it waits for is in a VM that is
 * held up for one of a third, and so on, back to this VM, none of them would ever go on. */
bool
ractor_host_blocks(struct ractor *r)
{
  struct guest *g = guest_now();
  struct host *own = g ? g->r->in->host : NULL;
  if (own == NULL) return true;
  bool ends = true;
  ractor_mutex_lock(&blocks_mutex);
  struct ractor *at = r;
  for (int i = 0; at && !ractor_ended_p(at); i++) {
    struct host *h = at->in->host;
    if (h == own) ends = false;
    if (h == NULL || h == own || i == RACTOR_VMS) break; /* or a circle of others, which one of them ends */
    at = h->blocks_for;
  }
  if (ends) own->blocks_for = r;
  ractor_mutex_unlock(&blocks_mutex);
  return ends;
}

void
ractor_host_unblocks(void)
{
  struct guest *g = guest_now();
  if (g == NULL) return;
  ractor_mutex_lock(&blocks_mutex);
  g->r->in->host->blocks_for = NULL;
  ractor_mutex_unlock(&blocks_mutex);
}

bool
ractor_park_for_time(mrb_state *mrb, int64_t deadline)
{
  return park(mrb, FOR_TIME, NULL, deadline);
}

/* Who waits for fd, all in one wish. */
static bool
fd_arm(struct host *h, int fd)
{
  bool read = false, write = false;
  for (struct guest *g = h->by_fd[fd]; g; g = g->fd_next) {
    if (g->write) write = true;
    else read = true;
  }
  return ractor_poller_arm(h->poller, fd, read, write);
}

static void
fd_leave(struct host *h, struct guest *g)
{
  struct guest **at = &h->by_fd[g->fd];
  while (*at != g) at = &(*at)->fd_next;
  *at = g->fd_next;
  h->fd_waits--;
}

/* False also for what can not be waited for, like a file: that is ready at any time. */
bool
ractor_park_for_fd(mrb_state *mrb, int fd, bool write, int64_t deadline)
{
  struct guest *g = guest_now();
  if (g == NULL || fd < 0 || mrb_task_across_c_boundary(mrb)) return false;
  struct host *h = g->r->in->host;
  if (h->poller == NULL) return false;
  if (fd >= h->by_fd_cap) {
    int cap = h->by_fd_cap ? h->by_fd_cap : 64;
    while (cap <= fd) cap *= 2;
    struct guest **tab = ractor_realloc(h->by_fd, (size_t)cap * sizeof(*tab));
    if (tab == NULL) return false;
    memset(tab + h->by_fd_cap, 0, (size_t)(cap - h->by_fd_cap) * sizeof(*tab));
    h->by_fd = tab;
    h->by_fd_cap = cap;
  }
  g->fd = fd;
  g->write = write;
  g->fd_next = h->by_fd[fd];
  h->by_fd[fd] = g;
  h->fd_waits++;
  if (fd_arm(h, fd) && park(mrb, FOR_FD, NULL, deadline)) return true;
  fd_leave(h, g);
  return false;
}

mrb_value *
ractor_guest_storage(void)
{
  struct guest *g = guest_now();
  return g ? &g->storage : NULL;
}

/* Lets a parked task run again. */
static void
wake(struct host *h, struct guest *g)
{
  if (g->waits == FOR_FD) fd_leave(h, g);
  if (g->waits == FOR_END) __atomic_sub_fetch(&h->end_waits, 1, __ATOMIC_ACQ_REL);
  g->waits = RUNS;
  g->t->priority = URGENT;
  mrb_resume_task(h->vm->mrb, g->task);
}

static mrb_value
guest_body(mrb_state *mrb, void *ud)
{
  struct guest *g = ud;
  ractor_exports_refresh(mrb);
  mrb_value body = mrb_funcall_id(mrb, mrb_obj_value(mrb_class_get(mrb, "Ractor")), MRB_SYM(__guest), 0);
  g->storage = mrb_hash_new(mrb);
  mrb_gc_register(mrb, g->storage);
  g->task = mrb_create_task(mrb, mrb_proc_ptr(body), mrb_nil_value(), mrb_fixnum_value(URGENT), mrb_nil_value());
  g->t = DATA_PTR(g->task);
  g->t->name = mrb_cptr_value(mrb, g); /* from the task to the guest */
  return mrb_nil_value();
}

/* All VMs take their memory from one heap of a fixed size, and each can only collect its own garbage. This one may have
 * nothing to run after a Ractor has ended, and then it would keep what that one has left: another VM would be out of
 * memory with the heap full of garbage. So a Ractor that took much is cleared away before others hear of its end, as
 * where each has a VM of its own (ractor_main).
 *
 * The collector counts the bytes since its last round. What it has found in use in a round may be garbage now, and its
 * size is not known: so after a round this looks at how much of the heap is in use. That goes through the whole heap,
 * but takes a fraction of a collection. */
#if defined(PICORB_ALLOC_ESTALLOC)
#define MUCH_OF_HEAP 16 /* a part of this */

static size_t
memory_used(size_t *total)
{
  ESTALLOC_STAT stat;
  if (picorb_heap_stat(&stat) != 0) stat.total = stat.used = 0;
  if (total) *total = stat.total;
  return stat.used;
}

static void
memory_look(struct host *h, size_t used)
{
  h->seen_bytes = h->vm->mrb->gc.malloc_increase;
  h->seen_live = h->vm->mrb->gc.live_after_mark;
  h->seen_used = used;
}

static bool
took_much(struct host *h)
{
  const mrb_gc *gc = &h->vm->mrb->gc;
  if (gc->malloc_increase >= h->much) return true;
  if (gc->malloc_increase >= h->seen_bytes && gc->live_after_mark == h->seen_live) {
    h->seen_bytes = gc->malloc_increase;
    return false;
  }
  size_t used = memory_used(NULL);
  if (used >= h->seen_used + h->much) return true;
  memory_look(h, used < h->seen_used ? used : h->seen_used); /* many that took a little add up */
  return false;
}

static void
memory_init(struct host *h)
{
  size_t total, used = memory_used(&total);
  h->much = total / MUCH_OF_HEAP;
  memory_look(h, used);
}

static void
memory_clear(struct host *h)
{
  mrb_full_gc(h->vm->mrb);
  memory_look(h, memory_used(NULL));
}
#else
static bool took_much(struct host *h) { (void)h; return false; }
static void memory_init(struct host *h) { (void)h; }
static void memory_clear(struct host *h) { (void)h; }
#endif

/* The Ractor that runs has ended, with this result. */
void
ractor_guest_end(ractor_message *result, bool failed)
{
  struct guest *g = guest_now();
  if (!took_much(g->r->in->host)) {
    ractor_end(g->r, result, failed);
    return;
  }
  g->leaves = true;
  g->result = result;
  g->failed = failed;
}

static void
guest_free(mrb_state *mrb, struct guest *g)
{
  if (!mrb_nil_p(g->storage)) mrb_gc_unregister(mrb, g->storage);
  if (g->t) mrb_close_task(mrb, g->task);
  *g->prev = g->next;
  if (g->next) g->next->prev = g->prev;
  g->r->in->guest = NULL;
  if (g->leaves) {
    memory_clear(g->r->in->host);
    ractor_end(g->r, g->result, g->failed);
  }
  else if (!g->r->ended) ractor_end(g->r, NULL, true); /* there was no memory to start or to end it */
  ractor_shared_release(&g->r->head);
  ractor_free(g);
}

static mrb_value
task_s_pass(mrb_state *mrb, mrb_value self)
{
  (void)self;
  struct guest *g = guest_now();
  if (g && g->gave_way) g->gave_way = false;
  else if (!mrb_task_across_c_boundary(mrb)) mrb->task.switching = TRUE;
  return mrb_nil_value();
}

/* What of mruby-task the VM needs. The gem's own init is for one VM of the program: its Task::Queue keeps
 * objects of the VM in static variables. */
static mrb_value
tasks_init(mrb_state *mrb, void *ud)
{
  (void)ud;
  mrb->object_class->frozen = 0;
  struct RClass *task = mrb_define_class_id(mrb, MRB_SYM(Task), mrb->object_class);
  MRB_SET_INSTANCE_TT(task, MRB_TT_CDATA);
  mrb->task.task_class = task;
  mrb_gc_register(mrb, mrb_obj_value(task));
  mrb_define_class_method_id(mrb, task, MRB_SYM(pass), task_s_pass, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, task, MRB_SYM(new), ractor_no_thread, MRB_ARGS_ANY());
  ractor_class_freeze(task);
  mrb->object_class->frozen = 1;
  for (int i = 0; i < 4; i++) mrb->task.queues[i] = NULL;
  mrb->task.tick = 0;
  mrb->task.wakeup_tick = UINT32_MAX;
  mrb->task.switching = FALSE;
  ractor_hal_tick_start(mrb);
  return mrb_nil_value();
}

/* A task of the VM for each Ractor that came. */
static void
arrive(struct host *h, struct ractor *r)
{
  mrb_state *mrb = h->vm->mrb;
  while (r) {
    struct ractor *after = r->next;
    struct guest *g = ractor_malloc(sizeof(*g));
    if (g == NULL) {
      ractor_end(r, NULL, true);
      ractor_shared_release(&r->head);
    }
    else {
      *g = (struct guest){ .next = h->guests, .prev = &h->guests, .r = r, .storage = mrb_nil_value(), .deadline = RACTOR_FOREVER };
      if (g->next) g->next->prev = &g->next;
      h->guests = g;
      r->in->guest = g;
      mrb_bool error = FALSE;
      int ai = mrb_gc_arena_save(mrb);
      h->vm->self = r;
      mrb_value e = mrb_protect_error(mrb, guest_body, g, &error);
      if (error) {
        ractor_end(r, ractor_failed_with(mrb, r, e), true);
        guest_free(mrb, g);
      }
      mrb_gc_arena_restore(mrb, ai);
    }
    r = after;
  }
}

/* Wakes those whose wait is over, and only looks at these: thousands may wait. */
static void
wake_due(struct host *h, inbox *rung, bool ends)
{
  while (rung) {
    inbox *in = rung;
    ractor_mutex_lock(&h->mutex);
    rung = in->rung_next;
    in->rung = false;
    ractor_mutex_unlock(&h->mutex);
    struct guest *g = in->guest;
    if (g && g->waits == FOR_INBOX) {
      ractor_mutex_lock(&in->mutex);
      bool fresh = in->fresh;
      ractor_mutex_unlock(&in->mutex);
      if (fresh) wake(h, g);
    }
    ractor_inbox_release(in);
  }
  bool late = h->next != RACTOR_FOREVER && ractor_now_us() >= h->next;
  if (!late && !ends) return;
  int64_t now = ractor_now_us(), next = RACTOR_FOREVER;
  for (struct guest *g = h->guests; g; g = g->next) {
    if (g->waits == RUNS) continue;
    if (g->deadline <= now || (ends && g->waits == FOR_END && ractor_ended_p(g->other))) {
      bool for_fd = g->waits == FOR_FD;
      wake(h, g);
      if (for_fd && (h->by_fd[g->fd] == NULL || !fd_arm(h, g->fd))) ractor_poller_disarm(h->poller, g->fd);
    }
    else if (g->deadline < next) next = g->deadline;
  }
  h->next = next;
}

static void
wake_ready(struct host *h, int64_t deadline)
{
  int fds[64];
  int n = ractor_poller_wait(h->poller, fds, 64, deadline);
  for (int i = 0; i < n; i++) {
    while (h->by_fd[fds[i]]) wake(h, h->by_fd[fds[i]]);
  }
}

/* While urgent tasks run, the descriptors are looked at after so many slices; before a long slice, always. */
#define SLICES_BETWEEN_POLLS 16

/* The next task: the first one of the queue, or when it is their turn, the first of those that compute. */
static mrb_task *
next_task(struct host *h)
{
  mrb_state *mrb = h->vm->mrb;
  mrb_task *t = mrb->task.queues[MRB_TASK_QUEUE_READY];
  if (t == NULL || t->priority != URGENT) return t;
  if (h->computing == 0) h->debt = 0;
  if (h->debt < DEBT_US) return t;
  while (t->priority == URGENT) t = t->next;
  mrb_task_excl_enter(mrb);
  mrb_task_q_delete(mrb, t);
  t->priority = FIRST;
  mrb_task_q_insert(mrb, t);
  mrb_task_excl_exit(mrb);
  t->priority = COMPUTES;
  return t;
}

/* Takes in what came, and lets one task run for a slice. False when there was none to run. */
static bool
host_turn(struct host *h)
{
  ractor_vm *vm = h->vm;
  mrb_state *mrb = vm->mrb;
  ractor_mutex_lock(&h->mutex);
  struct ractor *r = h->arrivals;
  inbox *rung = h->rung;
  bool ends = h->ends;
  h->signal = h->ends = false;
  h->arrivals = NULL;
  h->rung = NULL;
  ractor_mutex_unlock(&h->mutex);
  arrive(h, r);
  wake_due(h, rung, ends);

  mrb_task *t = next_task(h);
  if (t == NULL) return false;
  if (h->fd_waits > 0 && (t->priority != URGENT || ++h->slices >= SLICES_BETWEEN_POLLS)) {
    h->slices = 0;
    wake_ready(h, 0);
    t = next_task(h);
  }
  struct guest *g = mrb_cptr(t->name);
  bool urgent = t->priority == URGENT;
  bool shares = urgent ? h->computing > 0 : true;
  if (!urgent) {
    h->computing--;
    ractor_mutex_lock(&h->mutex);
    bool come = h->signal;
    h->gives_way = !come && h->debt < DEBT_US;
    ractor_mutex_unlock(&h->mutex);
    if (come && h->debt < DEBT_US) { /* since it was looked at above */
      h->computing++;
      return true;
    }
  }
  t->priority = COMPUTES; /* where it lines up if the slice is not enough */
  int64_t began = shares ? ractor_now_us() : 0;
  int ai = mrb_gc_arena_save(mrb);
  vm->self = g->r;
  vm->guest = g;
  mrb_task_run_once(mrb);
  vm->guest = NULL;
  if (!urgent) {
    ractor_mutex_lock(&h->mutex);
    h->gives_way = false;
    ractor_mutex_unlock(&h->mutex);
  }
  if (shares) {
    int64_t took = ractor_now_us() - began;
    h->debt += urgent ? took : -took;
    if (h->debt < 0) h->debt = 0;
  }
  if (t->status == MRB_TASK_STATUS_DORMANT) {
    mrb_gc_arena_restore(mrb, ai);
    guest_free(mrb, g);
  }
  else if (g->waits == RUNS) h->computing++;
  else if (g->deadline < h->next) h->next = g->deadline;
  mrb_gc_arena_restore(mrb, ai);
  return true;
}

#if RACTOR_THREADS

static void
host_main(void *arg)
{
  struct host *h = arg;
  ractor_vm_now = h->vm;
  while (true) {
    if (host_turn(h)) continue;
    ractor_mutex_lock(&h->mutex);
    bool idle = h->sleeps = !h->signal;
    ractor_mutex_unlock(&h->mutex);
    h->slices = 0;
    if (!idle) continue;
    wake_ready(h, h->next);
    ractor_mutex_lock(&h->mutex);
    h->sleeps = false;
    ractor_mutex_unlock(&h->mutex);
  }
}

static bool
host_start(struct host *h)
{
  if (h->poller == NULL) h->poller = ractor_poller_open();
  return h->poller && ractor_thread_start(host_main, h);
}

#else

/* The main VM gives the thread back to the page after so long. */
#ifndef RACTOR_TURN_US
#define RACTOR_TURN_US 8000
#endif

static bool host_start(struct host *h) { (void)h; return true; }

bool
ractor_hosts_turn(int64_t *next)
{
  bool ran = false;
  *next = RACTOR_FOREVER;
  for (int i = 0; i < RACTOR_VMS; i++) {
    struct host *h = &hosts[i];
    /* one that is in its turn is below on the stack: a Ractor of it waits inside a block that C called */
    if (!h->runs || h->in_turn) continue;
    ractor_vm *before = ractor_vm_now;
    ractor_vm_now = h->vm;
    h->in_turn = true;
    ran |= host_turn(h);
    h->in_turn = false;
    ractor_vm_now = before;
    if (h->signal) ran = true;
    if (h->next < *next) *next = h->next;
  }
  return ran;
}

static int64_t turn_began;

bool
ractor_hosts_turn_is_long(void)
{
  return ractor_now_us() - turn_began > RACTOR_TURN_US;
}

/* The scheduler of the main VM calls this before it picks a task: the Ractors go on while the main one sleeps
 * or has ended, too. */
static void
main_turn(mrb_state *mrb, void *ud)
{
  (void)ud;
  int64_t next;
  turn_began = ractor_now_us();
  while (ractor_hosts_turn(&next) && ractor_now_us() - turn_began < RACTOR_TURN_US / 2) {}
  ractor_main_wake(mrb);
}

void
ractor_hosts_init(mrb_state *mrb)
{
  picorb_scheduler_service_add(mrb, main_turn, NULL);
}

#endif

/* Opens the VM of h and starts its thread. The VM opens here and not over there, so that who asks for the first
 * Ractor hears of it when there is no memory. */
static bool
host_open(struct host *h)
{
  ractor_vm *vm = ractor_vm_take_spare(), *before = ractor_vm_now;
  if (vm == NULL) vm = ractor_vm_open();
  if (vm == NULL) return false;
  mrb_bool error = FALSE;
  ractor_vm_now = vm;
  mrb_protect_error(vm->mrb, tasks_init, NULL, &error);
  ractor_vm_now = before;
  h->vm = vm;
  h->next = RACTOR_FOREVER;
  memory_init(h);
  if (!error && host_start(h)) return true;
  if (!error) ractor_hal_tick_stop(vm->mrb);
  ractor_vm_close(vm);
  h->vm = NULL;
  return false;
}

/* Gives r, and a reference to it, to the VM with the fewest Ractors. False when that can not start. */
bool
ractor_guest_start(struct ractor *r)
{
  ractor_mutex_lock(&hosts_mutex);
  if (!hosts_ready) {
    for (int i = 0; i < RACTOR_VMS; i++) {
      ractor_mutex_init(&hosts[i].mutex);
    }
#ifdef RACTOR_VMS_BY_CORES
    int cores = ractor_hal_cores();
    if (cores < hosts_n) hosts_n = cores < 1 ? 1 : cores;
#endif
    hosts_ready = true;
  }
  struct host *h = &hosts[0];
  for (int i = 1; i < hosts_n; i++) {
    if (__atomic_load_n(&hosts[i].load, __ATOMIC_RELAXED) < __atomic_load_n(&h->load, __ATOMIC_RELAXED)) h = &hosts[i];
  }
  bool ok = h->runs || host_open(h);
  if (ok) __atomic_store_n(&h->runs, true, __ATOMIC_RELEASE);
  ractor_mutex_unlock(&hosts_mutex);
  if (!ok) return false;
  r->in->host = h;
  __atomic_add_fetch(&h->load, 1, __ATOMIC_RELAXED);
  ractor_mutex_lock(&h->mutex);
  struct ractor **last = &h->arrivals;
  while (*last) last = &(*last)->next;
  *last = r;
  host_signal(h);
  ractor_mutex_unlock(&h->mutex);
  return true;
}

#endif

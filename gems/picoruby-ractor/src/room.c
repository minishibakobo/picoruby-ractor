/* Room in the memory for one more: where each Ractor has a VM of its own and all VMs share one heap of a fixed size.
 *
 * Such Ractors take turns on the processor. When many start together, all of them open their VMs and read their large
 * constants at the same time, and none gets done before the heap is full. So what takes much memory in one go, a VM or
 * a large message, happens one at a time, and waits while there is no room for it and another Ractor is at work: that
 * one will end, and give its memory back.
 *
 * It never waits for a Ractor that waits itself, for that may be for the one that has no room. When nobody is at work,
 * or none has ended for ROOM_PATIENCE_US, it goes on and takes what there is: then it may raise NoMemoryError. */
#include "internal.h"

#if defined(RACTOR_ROOM)

#define ROOM_PATIENCE_US 10000000
#define ROOM_SPARE (128 * 1024)        /* for those that run already */
#define ROOM_PER_BYTE 4                /* of a message: small objects take the most, 2 to 5 */

static ractor_mutex mutex = RACTOR_MUTEX_INITIALIZER;
static ractor_cond changed;
static int working;     /* those that run and will end, or wait, by themselves */
static int queued;      /* those that started and have no VM yet, or that wait for room */
static int waiting;     /* the threads that wait for `changed` */
static bool taken;      /* somebody takes memory now */
static int64_t last_end;

void ractor_room_init(void) { ractor_cond_init(&changed); }

static void
tell(void)
{
  if (__atomic_load_n(&waiting, __ATOMIC_SEQ_CST) == 0) return;
  ractor_mutex_lock(&mutex);
  ractor_cond_broadcast(&changed);
  ractor_mutex_unlock(&mutex);
}

static bool
room_for(size_t bytes)
{
  void *p = mrb_basic_alloc_func(NULL, bytes + ROOM_SPARE);
  if (p == NULL) return false;
  mrb_basic_alloc_func(p, 0);
  return true;
}

/* For a thread that `queued` counts. */
static void
take(size_t bytes)
{
  int64_t from = ractor_now_us();
  ractor_mutex_lock(&mutex);
  __atomic_add_fetch(&waiting, 1, __ATOMIC_SEQ_CST);
  while (true) {
    int64_t until = (last_end > from ? last_end : from) + ROOM_PATIENCE_US;
    if (!taken) {
      if (__atomic_load_n(&working, __ATOMIC_SEQ_CST) <= 0 || room_for(bytes) || ractor_now_us() >= until) break;
    }
    else until = RACTOR_FOREVER; /* that never takes long */
    ractor_cond_wait(&changed, &mutex, until);
  }
  __atomic_sub_fetch(&waiting, 1, __ATOMIC_SEQ_CST);
  taken = true;
  ractor_mutex_unlock(&mutex);
}

/* ... which works from here on. */
static void
give(bool works)
{
  ractor_mutex_lock(&mutex);
  taken = false;
  queued--;
  if (works) __atomic_add_fetch(&working, 1, __ATOMIC_SEQ_CST);
  ractor_cond_broadcast(&changed);
  ractor_mutex_unlock(&mutex);
}

static void
queue(int n)
{
  ractor_mutex_lock(&mutex);
  queued += n;
  ractor_mutex_unlock(&mutex);
}

ractor_vm *
ractor_room_open(size_t bytes)
{
  ractor_vm *vm = ractor_vm_take_spare();
  take((vm ? 0 : RACTOR_ROOM_VM) + bytes * ROOM_PER_BYTE);
  if (vm == NULL) vm = ractor_vm_open();
  if (vm) vm->in_room = true;
  else give(false);
  return vm;
}

void
ractor_room_close(ractor_vm *vm)
{
  ractor_vm_close(vm);
  ractor_mutex_lock(&mutex);
  __atomic_sub_fetch(&working, 1, __ATOMIC_SEQ_CST);
  last_end = ractor_now_us();
  ractor_cond_broadcast(&changed);
  ractor_mutex_unlock(&mutex);
}

bool
ractor_room_take(mrb_state *mrb, size_t bytes)
{
  ractor_vm *vm = ractor_vm_now;
  if (bytes < RACTOR_ROOM_MIN || vm->main || vm->self == NULL || vm->in_room) return false;
  bytes *= ROOM_PER_BYTE;
  if (!room_for(bytes)) mrb_full_gc(mrb);
  queue(1);
  __atomic_sub_fetch(&working, 1, __ATOMIC_SEQ_CST);
  tell();
  take(bytes);
  vm->in_room = true;
  return true;
}

void
ractor_room_give(void)
{
  if (!ractor_vm_now->in_room) return;
  ractor_vm_now->in_room = false;
  give(true);
}

void
ractor_room_idle(bool idle)
{
  if (ractor_vm_now->main) return;
  __atomic_add_fetch(&working, idle ? -1 : 1, __ATOMIC_SEQ_CST);
  if (idle) tell();
}

/* A thread's stack is memory too. It comes back some time after the end of its Ractor: on FreeRTOS when its core has
 * nothing else to do. */
bool
ractor_room_start(void (*main)(void *), void *arg)
{
  int64_t from = ractor_now_us();
  int self = !ractor_vm_now->main;
  /* what this VM has dropped may be the room that the new one needs: no other VM can collect it */
  if (!room_for(RACTOR_ROOM_VM)) mrb_full_gc(ractor_vm_now->mrb);
  while (true) {
    queue(1); /* first, for the thread may be there at once */
    if (ractor_thread_start(main, arg)) return true;
    queue(-1);
    ractor_mutex_lock(&mutex);
    int64_t now = ractor_now_us();
    bool hope = __atomic_load_n(&working, __ATOMIC_SEQ_CST) > self || queued > 0 || (last_end && now - last_end < 100000);
    hope = hope && now - (last_end > from ? last_end : from) < ROOM_PATIENCE_US;
    if (hope) {
      __atomic_add_fetch(&waiting, 1, __ATOMIC_SEQ_CST);
      ractor_cond_wait(&changed, &mutex, now + 20000);
      __atomic_sub_fetch(&waiting, 1, __ATOMIC_SEQ_CST);
    }
    ractor_mutex_unlock(&mutex);
    if (!hope) return false;
  }
}

#endif

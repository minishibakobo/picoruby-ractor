/* Shared objects and shareable values. */
#include "internal.h"
#include <mruby/range.h>

/* ---- shared objects ---- */

/* What a wrapper object points to. */
struct wrapper {
  ractor_shared *shared;
  ractor_vm *vm;
  struct RData *obj;
  struct wrapper *next;   /* in vm->wrappers */
};

void
ractor_shared_init(ractor_shared *s, const ractor_shared_type *type)
{
  s->type = type;
  s->refs = 1;
}

void
ractor_shared_retain(ractor_shared *s)
{
  __atomic_add_fetch(&s->refs, 1, __ATOMIC_RELAXED);
}

void
ractor_shared_release(ractor_shared *s)
{
  if (__atomic_sub_fetch(&s->refs, 1, __ATOMIC_ACQ_REL) == 0) s->type->free(s);
}

static struct wrapper **
wrapper_slot(ractor_vm *vm, void *s)
{
  return &vm->wrappers[ractor_slot_of(s, vm->wrappers_cap)];
}

static void
wrapper_unlink(struct wrapper *w)
{
  for (struct wrapper **p = wrapper_slot(w->vm, w->shared); *p; p = &(*p)->next) {
    if (*p == w) {
      *p = w->next;
      w->vm->wrappers_n--;
      return;
    }
  }
}

void
ractor_shared_dfree(mrb_state *mrb, void *p)
{
  (void)mrb;
  struct wrapper *w = p;
  if (w == NULL) return;
  wrapper_unlink(w);
  ractor_shared_release(w->shared);
  ractor_free(w);
}

/* Whether the GC has given w up and only has to free it. While it still marks, one it has not come to looks the same. */
static bool
wrapper_dead_p(mrb_state *mrb, struct wrapper *w)
{
  return mrb->gc.state == MRB_GC_STATE_SWEEP && mrb_object_dead_p(mrb, (struct RBasic *)w->obj);
}

struct RBasic *
ractor_shared_wrapper(mrb_state *mrb, ractor_shared *s)
{
  ractor_vm *vm = ractor_vm_now;
  if (vm->wrappers_cap == 0) return NULL;
  for (struct wrapper *w = *wrapper_slot(vm, s); w; w = w->next) {
    /* The table does not keep a wrapper alive: one the GC has given up is not taken back. */
    if (w->shared == s && !wrapper_dead_p(mrb, w)) return (struct RBasic *)w->obj;
  }
  return NULL;
}

mrb_value
ractor_shared_wrap(mrb_state *mrb, ractor_shared *s)
{
  struct RBasic *there = ractor_shared_wrapper(mrb, s);
  if (there) {
    ractor_shared_release(s);
    mrb_value v = mrb_obj_value(there);
    mrb_gc_protect(mrb, v);
    return v;
  }
  ractor_vm *vm = ractor_vm_now;
  if (vm->wrappers_n >= vm->wrappers_cap) {
    size_t cap = vm->wrappers_cap ? vm->wrappers_cap * 2 : 16;
    struct wrapper **tab = ractor_malloc(cap * sizeof(*tab));
    if (tab == NULL) {
      ractor_shared_release(s);
      RACTOR_OOM(mrb);
    }
    memset(tab, 0, cap * sizeof(*tab));
    struct wrapper **old = vm->wrappers;
    size_t old_cap = vm->wrappers_cap;
    vm->wrappers = tab;
    vm->wrappers_cap = cap;
    for (size_t i = 0; i < old_cap; i++) {
      for (struct wrapper *w = old[i], *next; w; w = next) {
        next = w->next;
        struct wrapper **slot = wrapper_slot(vm, w->shared);
        w->next = *slot;
        *slot = w;
      }
    }
    ractor_free(old);
  }
  struct wrapper *w = ractor_malloc(sizeof(*w));
  if (w == NULL) {
    ractor_shared_release(s);
    RACTOR_OOM(mrb);
  }
  /* the reference is given back if this raises */
  struct RData *obj = mrb_data_object_alloc(mrb, ractor_class_find(mrb, s->type->class_path), NULL, &s->type->data);
  *w = (struct wrapper){ s, vm, obj, *wrapper_slot(vm, s) };
  *wrapper_slot(vm, s) = w;
  vm->wrappers_n++;
  obj->data = w;
  obj->frozen = 1;
  return mrb_obj_value(obj);
}

ractor_shared *
ractor_shared_ptr(mrb_value v)
{
  if (mrb_type(v) != MRB_TT_CDATA) return NULL;
  struct RData *d = RDATA(v);
  if (d->type == NULL || d->type->dfree != ractor_shared_dfree || d->data == NULL) return NULL;
  return ((struct wrapper *)d->data)->shared;
}

void *
ractor_shared_get(mrb_state *mrb, mrb_value v, const ractor_shared_type *type)
{
  ractor_shared *s = ractor_shared_ptr(v);
  if (s == NULL || s->type != type) {
    mrb_raisef(mrb, E_TYPE_ERROR, "wrong argument type %T (expected %s)", v, type->class_path);
  }
  return s;
}

/* ---- shareable values ---- */

#define SHAREABLE_PROC MRB_SYM(__ractor_shareable)

bool
ractor_shareable_proc_p(mrb_state *mrb, mrb_value v)
{
  return mrb_proc_p(v) && mrb_test(mrb_iv_get(mrb, v, SHAREABLE_PROC));
}

void
ractor_shareable_proc_mark(mrb_state *mrb, mrb_value v)
{
  mrb_iv_set(mrb, v, SHAREABLE_PROC, mrb_true_value());
}

/* A walk over what an object reaches. With freeze it freezes on the way; without, it stops with ok false
 * at the first object that isn't frozen. */
struct walk { mrb_state *mrb; void **seen; size_t n, cap; bool freeze, ok; };

static void walk_value(struct walk *s, mrb_value v);

static int
walk_ivar(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  (void)mrb; (void)name;
  walk_value(ud, v);
  return !((struct walk *)ud)->ok;
}

static int
walk_pair(mrb_state *mrb, mrb_value k, mrb_value v, void *ud)
{
  (void)mrb;
  walk_value(ud, k);
  walk_value(ud, v);
  return !((struct walk *)ud)->ok;
}

static void
walk_fail(struct walk *s, mrb_value v)
{
  if (s->freeze) {
    mrb_raisef(s->mrb, ractor_error(s->mrb, "Error"), "can not make shareable object for %v", mrb_inspect(s->mrb, v));
  }
  s->ok = false;
}

/* True the first time. The addresses are in a table by address, like those of a message. */
static bool
walk_first(struct walk *s, void *p)
{
  if (s->n * 2 >= s->cap) {
    size_t cap = s->cap ? s->cap * 2 : 32;
    mrb_value buf = mrb_str_new(s->mrb, NULL, (mrb_int)(cap * sizeof(void *)));
    void **tab = (void **)RSTRING_PTR(buf);  /* the GC frees it, also when something raises */
    memset(tab, 0, cap * sizeof(void *));
    for (size_t i = 0; i < s->cap; i++) {
      if (s->seen[i] == NULL) continue;
      size_t j = ractor_slot_of(s->seen[i], cap);
      while (tab[j]) j = (j + 1) & (cap - 1);
      tab[j] = s->seen[i];
    }
    s->seen = tab;
    s->cap = cap;
  }
  size_t i = ractor_slot_of(p, s->cap);
  while (s->seen[i]) {
    if (s->seen[i] == p) return false;
    i = (i + 1) & (s->cap - 1);
  }
  s->seen[i] = p;
  s->n++;
  return true;
}

static void
walk_value(struct walk *s, mrb_value v)
{
  mrb_state *mrb = s->mrb;
  if (!s->ok || mrb_immediate_p(v) || MRB_SHARED_CONTENTS_P(mrb_basic_ptr(v))) return;
  switch (mrb_type(v)) {
  case MRB_TT_FLOAT: case MRB_TT_INTEGER: case MRB_TT_BIGINT: case MRB_TT_RATIONAL: case MRB_TT_COMPLEX:
  case MRB_TT_CLASS: case MRB_TT_MODULE:
    return;
  case MRB_TT_PROC:
    if (ractor_shareable_proc_p(mrb, v)) return;
    if (!s->freeze || MRB_PROC_CFUNC_P(mrb_proc_ptr(v))) {
      walk_fail(s, v);
      return;
    }
    ractor_code_check(mrb, mrb_proc_ptr(v));
    ractor_shareable_proc_mark(mrb, v);
    mrb_obj_freeze(mrb, v);
    return;
  case MRB_TT_CDATA:
    if (ractor_shared_ptr(v) == NULL) walk_fail(s, v);
    return;
  case MRB_TT_STRING: case MRB_TT_ARRAY: case MRB_TT_HASH: case MRB_TT_OBJECT: case MRB_TT_EXCEPTION:
  case MRB_TT_RANGE: case MRB_TT_STRUCT: case MRB_TT_SET:
    break;
  default:
    walk_fail(s, v);
    return;
  }
  if (!walk_first(s, mrb_ptr(v))) return;
  if (!mrb_frozen_p(mrb_basic_ptr(v))) {
    if (!s->freeze) {
      s->ok = false;
      return;
    }
    mrb_obj_freeze(mrb, v);
  }
  mrb_iv_foreach(mrb, v, walk_ivar, s);
  switch (mrb_type(v)) {
  case MRB_TT_ARRAY: case MRB_TT_STRUCT:
    for (mrb_int i = 0; s->ok && i < RARRAY_LEN(v); i++) walk_value(s, RARRAY_PTR(v)[i]);
    break;
  case MRB_TT_HASH:
    if (MRB_RHASH_PROCDEFAULT_P(v)) walk_value(s, RHASH_IFNONE(v));
    mrb_hash_foreach(mrb, mrb_hash_ptr(v), walk_pair, s);
    break;
  case MRB_TT_RANGE:
    walk_value(s, RANGE_BEG(mrb_range_ptr(mrb, v)));
    walk_value(s, RANGE_END(mrb_range_ptr(mrb, v)));
    break;
  case MRB_TT_EXCEPTION:
    if (mrb_exc_ptr(v)->mesg) walk_value(s, mrb_obj_value(mrb_exc_ptr(v)->mesg));
    break;
  case MRB_TT_SET:
    walk_value(s, mrb_funcall_id(mrb, v, MRB_SYM(to_a), 0));
    break;
  default:
    break;
  }
}

static bool
walk(mrb_state *mrb, mrb_value v, bool freeze)
{
  struct walk s = { .mrb = mrb, .freeze = freeze, .ok = true };
  walk_value(&s, v);
  return s.ok;
}

bool
ractor_shareable_p(mrb_state *mrb, mrb_value v)
{
  int ai = mrb_gc_arena_save(mrb);
  bool ok = walk(mrb, v, false);
  mrb_gc_arena_restore(mrb, ai);
  return ok;
}

mrb_value
ractor_make_shareable(mrb_state *mrb, mrb_value v)
{
  walk(mrb, v, true);
#if RACTOR_SHARE
  ractor_probe known = { 0 };
  ractor_shared *in;
  ractor_region_place(mrb, &known, v, &in);
  ractor_free(known.tab);
#endif
  return v;
}

/* ---- move ---- */

#define MOVABLES_MAX 8
static const ractor_movable *movables[MOVABLES_MAX];
static int movables_n;

void
ractor_movable_add(const ractor_movable *m)
{
  if (movables_n < MOVABLES_MAX) movables[movables_n++] = m;
}

const ractor_movable *
ractor_movable_of(mrb_value v)
{
  if (mrb_type(v) != MRB_TT_CDATA) return NULL;
  for (int i = 0; i < movables_n; i++) {
    if (movables[i]->data == RDATA(v)->type) return movables[i];
  }
  return NULL;
}

/* Leaves an empty Ractor::MovedObject where v was: what v held is in a message now. */
void
ractor_mark_moved(mrb_state *mrb, mrb_value v)
{
  struct RBasic *o = mrb_basic_ptr(v);
  struct RClass *moved = mrb_class_get_under(mrb, mrb_class_get(mrb, "Ractor"), "MovedObject");
  switch (o->tt) {
  case MRB_TT_STRING: {
    struct RString *s = (struct RString *)o;
    if (!ractor_str_handover_p(s)) mrb_gc_free_str(mrb, s); /* it may share its bytes with another String */
    break;
  }
  case MRB_TT_ARRAY:
  case MRB_TT_STRUCT: {
    struct RArray *a = (struct RArray *)o;
    if (ARY_SHARED_P(a)) mrb_ary_decref(mrb, a->as.heap.aux.shared);
    else if (!ARY_EMBED_P(a)) mrb_free(mrb, a->as.heap.ptr);
    break;
  }
  case MRB_TT_HASH:
    mrb_gc_free_iv(mrb, (struct RObject *)o);
    mrb_gc_free_hash(mrb, (struct RHash *)o);
    break;
  case MRB_TT_EXCEPTION: /* its message and backtrace lie where the Array has its fields */
  case MRB_TT_OBJECT:
    mrb_gc_free_iv(mrb, (struct RObject *)o);
    break;
  case MRB_TT_CDATA:
    ractor_movable_of(v)->leave(mrb, v);
    mrb_gc_free_iv(mrb, (struct RObject *)o);
    ((struct RData *)o)->iv = NULL;
    o->c = moved;
    o->frozen = 1;
    mrb_write_barrier(mrb, o);
    return;
  default:
    return;
  }
  enum mrb_vtype tt = MRB_TT_OBJECT;
#if defined(MRB_NO_BOXING) && !defined(RACTOR_TYPES_FROM_OBJECTS)
  /* a reference carries the type too, and one that ractor_moved_from_stack does not reach has to find an empty object
     of that kind */
  tt = o->tt;
#endif
  memset((uint8_t *)o + sizeof(struct RBasic), 0, sizeof(struct RArray) - sizeof(struct RBasic));
  o->flags = 0;
  o->tt = tt;
  if (tt == MRB_TT_STRING) ((struct RString *)o)->flags = MRB_STR_EMBED;
  if (tt == MRB_TT_ARRAY || tt == MRB_TT_STRUCT) ((struct RArray *)o)->flags = MRB_ARY_EMBED_MASK & 1;
  o->c = moved;
  o->frozen = 1;
  mrb_write_barrier(mrb, o);
}

/* After the objects of a message were marked. For a build with g.ractor moved: :fast. With MRB_NO_BOXING every
 * mrb_value carries the type beside the pointer, and C code goes by that one: to "+" a moved String would be an empty
 * String. The values that the running frames hold, the local variables above all, become plain objects here, which C
 * code refuses with a TypeError as it does where the type is in the object. One in an Array, an instance variable or a
 * block that was kept stays of its kind, and empty. */
void
ractor_moved_from_stack(mrb_state *mrb)
{
#if defined(MRB_NO_BOXING) && !defined(RACTOR_TYPES_FROM_OBJECTS)
  struct RClass *moved = mrb_class_get_under(mrb, mrb_class_get(mrb, "Ractor"), "MovedObject");
  for (struct mrb_context *c = mrb->c; c; c = c->prev) {
    if (c->stbase == NULL || c->ci == NULL) continue;
    /* what the GC marks of a stack */
    mrb_value *end = c->ci->stack + mrb_ci_nregs(c->ci);
    if (end > c->stend) end = c->stend;
    for (mrb_value *p = c->stbase; p < end; p++) {
      if (!mrb_immediate_p(*p) && mrb_basic_ptr(*p)->c == moved) p->tt = MRB_TT_OBJECT;
    }
  }
#else
  (void)mrb;
#endif
}

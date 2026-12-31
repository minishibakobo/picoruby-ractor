/* Values outside any VM, which every Ractor can reach: the store under TVar, LockVar, LockHash and
 * KeyLockHash. What a value means, and when a lock is taken, is in mrblib/. */
#include <mruby.h>
#include <mruby/array.h>
#include <mruby/class.h>
#include <mruby/error.h>
#include <mruby/presym.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include <string.h>

#include "ractor.h"

/* ---- a value ---- */

/* Counted, so that a reader can load it after it has let the lock go. */
typedef struct box { int refs; ractor_message *m; } box;

static box *
box_new(mrb_state *mrb, mrb_value v)
{
  ractor_message *m = ractor_message_new(mrb, ractor_make_shareable(mrb, v), false);
  box *b = ractor_malloc(sizeof(*b));
  if (b == NULL) {
    ractor_message_free(m);
    RACTOR_OOM(mrb);
  }
  *b = (box){ 1, m };
  return b;
}

static void
box_release(box *b)
{
  if (b == NULL || __atomic_sub_fetch(&b->refs, 1, __ATOMIC_ACQ_REL) != 0) return;
  ractor_message_free(b->m);
  ractor_free(b);
}

static box *
box_retain(box *b)
{
  if (b) __atomic_add_fetch(&b->refs, 1, __ATOMIC_RELAXED);
  return b;
}

static mrb_value
load_body(mrb_state *mrb, void *ud)
{
  return ractor_message_load(mrb, ud);
}

/* Takes over the reference. */
static mrb_value
box_take(mrb_state *mrb, box *b)
{
  if (b == NULL) return mrb_nil_value();
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, load_body, b->m, &error);
  box_release(b);
  if (error) mrb_exc_raise(mrb, v);
  return v;
}

/* ---- Ractor::Cell: one value behind a lock ---- */

typedef struct cell {
  ractor_shared head;
  ractor_mutex mutex;   /* held for a moment, by the C code */
  ractor_cond cond;
  uint32_t holder;      /* the Ractor inside an update, or 0 */
  uint64_t version;     /* of the transaction that wrote it */
  box *b;
} cell;

static void
cell_free(ractor_shared *s)
{
  cell *c = (cell *)s;
  box_release(c->b);
  ractor_mutex_destroy(&c->mutex);
  ractor_cond_destroy(&c->cond);
  ractor_free(c);
}

#define CELL_TYPE(name) { { name, ractor_shared_dfree }, name, cell_free }
static const ractor_shared_type cell_types[] = { CELL_TYPE("Ractor::TVar"), CELL_TYPE("Ractor::LockVar") };

static cell *
cell_of(mrb_state *mrb, mrb_value self)
{
  bool lock_var = mrb_obj_is_kind_of(mrb, self, mrb_class_get_under(mrb, mrb_class_get(mrb, "Ractor"), "LockVar"));
  return ractor_shared_get(mrb, self, &cell_types[lock_var]);
}

static mrb_value
cell_new(mrb_state *mrb, const ractor_shared_type *type)
{
  mrb_value v = mrb_nil_value();
  mrb_get_args(mrb, "|o", &v);
  box *b = box_new(mrb, v);
  cell *c = ractor_malloc(sizeof(*c));
  if (c == NULL) {
    box_release(b);
    RACTOR_OOM(mrb);
  }
  memset(c, 0, sizeof(*c));
  ractor_shared_init(&c->head, type);
  ractor_mutex_init(&c->mutex);
  ractor_cond_init(&c->cond);
  c->b = b;
  return ractor_shared_wrap(mrb, &c->head);
}

static mrb_value tvar_s_new(mrb_state *mrb, mrb_value k) { (void)k; return cell_new(mrb, &cell_types[0]); }
static mrb_value lockvar_s_new(mrb_state *mrb, mrb_value k) { (void)k; return cell_new(mrb, &cell_types[1]); }

/* With the mutex locked: waits until no Ractor is the holder, or with own, no other one. Where Ractors share a VM it
 * does not wait, for the holder may be a neighbour, and the main one stops now and then: false then, with the mutex
 * unlocked, and the method is to return ractor_again. */
static bool
wait_for(mrb_state *mrb, const uint32_t *holder, bool own, ractor_cond *cond, ractor_mutex *mutex)
{
  while (*holder != 0 && !(own && *holder == ractor_current_id())) {
    if (ractor_shares_vm() || ractor_wait_at(mrb, cond, mutex, RACTOR_FOREVER)) {
      ractor_mutex_unlock(mutex);
      return false;
    }
  }
  return true;
}

/* #__get: the value; it waits for an update that is under way */
static mrb_value
cell_get(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  ractor_mutex_lock(&c->mutex);
  if (!wait_for(mrb, &c->holder, true, &c->cond, &c->mutex)) return ractor_again(mrb);
  box *b = box_retain(c->b);
  ractor_mutex_unlock(&c->mutex);
  return box_take(mrb, b);
}

/* #__peek: the value as it is, for inspect */
static mrb_value
cell_peek(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  ractor_mutex_lock(&c->mutex);
  box *b = box_retain(c->b);
  ractor_mutex_unlock(&c->mutex);
  return box_take(mrb, b);
}

static mrb_value
cell_lock(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  ractor_mutex_lock(&c->mutex);
  if (!wait_for(mrb, &c->holder, false, &c->cond, &c->mutex)) return ractor_again(mrb);
  c->holder = ractor_current_id();
  ractor_mutex_unlock(&c->mutex);
  return self;
}

static mrb_value
cell_unlock(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  ractor_mutex_lock(&c->mutex);
  c->holder = 0;
  ractor_cond_broadcast(&c->cond);
  ractor_mutex_unlock(&c->mutex);
  return self;
}

static mrb_value
cell_set(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  mrb_value v = mrb_get_arg1(mrb);
  box *b = box_new(mrb, v);
  ractor_mutex_lock(&c->mutex);
  box *old = c->b;
  c->b = b;
  ractor_mutex_unlock(&c->mutex);
  box_release(old);
  return v;
}

/* ---- transactions ---- */

/* One transaction is written at a time, and none begins while one is: what is at most as new as the clock
 * read at the beginning belongs together. */
static ractor_mutex commit_mutex = RACTOR_MUTEX_INITIALIZER;
static uint64_t clock_now;

/* Ractor::TVar.__clock */
static mrb_value
tvar_s_clock(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  ractor_mutex_lock(&commit_mutex);
  uint64_t now = clock_now;
  ractor_mutex_unlock(&commit_mutex);
  return mrb_int_value(mrb, (mrb_int)now);
}

/* #__read(clock): [value], or nil when it was written after the transaction began */
static mrb_value
tvar_read(mrb_state *mrb, mrb_value self)
{
  cell *c = cell_of(mrb, self);
  mrb_int began = mrb_as_int(mrb, mrb_get_arg1(mrb));
  ractor_mutex_lock(&c->mutex);
  box *b = c->version > (uint64_t)began ? NULL : box_retain(c->b);
  ractor_mutex_unlock(&c->mutex);
  if (b == NULL) return mrb_nil_value();
  mrb_value v = box_take(mrb, b);
  return mrb_ary_new_from_values(mrb, 1, &v);
}

struct commit { mrb_value read, write; mrb_int began; box **boxes; mrb_int n; bool ok; };

static mrb_value
commit_body(mrb_state *mrb, void *ud)
{
  struct commit *t = ud;
  mrb_int writes = RARRAY_LEN(t->write) / 2;
  for (; t->n < writes; t->n++) t->boxes[t->n] = box_new(mrb, RARRAY_PTR(t->write)[t->n * 2 + 1]);
  for (mrb_int i = 0; i < RARRAY_LEN(t->read); i++) cell_of(mrb, RARRAY_PTR(t->read)[i]);
  for (mrb_int i = 0; i < writes; i++) cell_of(mrb, RARRAY_PTR(t->write)[i * 2]);
  /* nothing raises from here on */
  ractor_mutex_lock(&commit_mutex);
  t->ok = true;
  for (mrb_int i = 0; t->ok && i < RARRAY_LEN(t->read); i++) {
    cell *c = cell_of(mrb, RARRAY_PTR(t->read)[i]);
    ractor_mutex_lock(&c->mutex);
    t->ok = c->version <= (uint64_t)t->began;
    ractor_mutex_unlock(&c->mutex);
  }
  if (t->ok && writes > 0) {
    uint64_t version = ++clock_now;
    for (mrb_int i = 0; i < writes; i++) {
      cell *c = cell_of(mrb, RARRAY_PTR(t->write)[i * 2]);
      ractor_mutex_lock(&c->mutex);
      box *old = c->b;
      c->b = t->boxes[i];
      c->version = version;
      ractor_mutex_unlock(&c->mutex);
      t->boxes[i] = old; /* released below */
    }
  }
  ractor_mutex_unlock(&commit_mutex);
  return mrb_nil_value();
}

/* Ractor::TVar.__commit(clock, read, [tvar, value, ...]): whether nothing it read has changed */
static mrb_value
tvar_s_commit(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  struct commit t = { 0 };
  mrb_get_args(mrb, "iAA", &t.began, &t.read, &t.write);
  t.boxes = ractor_malloc(sizeof(box *) * (size_t)(RARRAY_LEN(t.write) / 2 + 1));
  if (t.boxes == NULL) RACTOR_OOM(mrb);
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, commit_body, &t, &error);
  for (mrb_int i = 0; i < t.n; i++) box_release(t.boxes[i]);
  ractor_free(t.boxes);
  if (error) mrb_exc_raise(mrb, v);
  return mrb_bool_value(t.ok);
}

/* ---- tables: LockHash and KeyLockHash ---- */

typedef struct entry {
  uint32_t hash;
  ractor_message *key;
  box *b;             /* NULL: the key is not there */
  uint32_t holder;    /* the Ractor inside an update of this key */
  struct entry *next; /* in the order they came */
} entry;

typedef struct table {
  ractor_shared head;
  ractor_mutex mutex;
  ractor_cond cond;
  uint32_t holder;    /* the Ractor inside synchronize */
  entry **bins;       /* open addressing */
  size_t n, cap;
  entry *first, **last;
} table;

static void
table_free(ractor_shared *s)
{
  table *t = (table *)s;
  for (entry *e = t->first, *next; e; e = next) {
    next = e->next;
    ractor_message_free(e->key);
    box_release(e->b);
    ractor_free(e);
  }
  ractor_free(t->bins);
  ractor_mutex_destroy(&t->mutex);
  ractor_cond_destroy(&t->cond);
  ractor_free(t);
}

static const ractor_shared_type table_types[] = {
  { { "Ractor::LockHash", ractor_shared_dfree }, "Ractor::LockHash", table_free },
  { { "Ractor::KeyLockHash", ractor_shared_dfree }, "Ractor::KeyLockHash", table_free },
};

static table *
table_of(mrb_state *mrb, mrb_value self)
{
  bool by_key = mrb_obj_is_kind_of(mrb, self, mrb_class_get_under(mrb, mrb_class_get(mrb, "Ractor"), "KeyLockHash"));
  return ractor_shared_get(mrb, self, &table_types[by_key]);
}

static mrb_value
table_new(mrb_state *mrb, const ractor_shared_type *type)
{
  table *t = ractor_malloc(sizeof(*t));
  if (t == NULL) RACTOR_OOM(mrb);
  memset(t, 0, sizeof(*t));
  ractor_shared_init(&t->head, type);
  ractor_mutex_init(&t->mutex);
  ractor_cond_init(&t->cond);
  t->last = &t->first;
  return ractor_shared_wrap(mrb, &t->head);
}

static mrb_value lockhash_s_new(mrb_state *mrb, mrb_value k) { (void)k; return table_new(mrb, &table_types[0]); }
static mrb_value keylockhash_s_new(mrb_state *mrb, mrb_value k) { (void)k; return table_new(mrb, &table_types[1]); }

/* With the mutex held, as every function on entries. With make it takes *key over (and sets it NULL). */
static entry *
entry_at(table *t, ractor_message **key, bool make)
{
  uint32_t h = ractor_message_hash(*key);
  if (t->cap) {
    for (size_t i = h & (t->cap - 1); t->bins[i]; i = (i + 1) & (t->cap - 1)) {
      if (t->bins[i]->hash == h && ractor_message_eql(t->bins[i]->key, *key)) return t->bins[i];
    }
  }
  if (!make) return NULL;
  if (t->n * 2 >= t->cap) {
    size_t cap = t->cap ? t->cap * 2 : 16;
    entry **bins = ractor_malloc(cap * sizeof(*bins));
    if (bins == NULL) return NULL;
    memset(bins, 0, cap * sizeof(*bins));
    for (entry *e = t->first; e; e = e->next) {
      size_t i = e->hash & (cap - 1);
      while (bins[i]) i = (i + 1) & (cap - 1);
      bins[i] = e;
    }
    ractor_free(t->bins);
    t->bins = bins;
    t->cap = cap;
  }
  entry *e = ractor_malloc(sizeof(*e));
  if (e == NULL) return NULL;
  *e = (entry){ h, *key, NULL, 0, NULL };
  *key = NULL;
  size_t i = h & (t->cap - 1);
  while (t->bins[i]) i = (i + 1) & (t->cap - 1);
  t->bins[i] = e;
  *t->last = e;
  t->last = &e->next;
  t->n++;
  return e;
}

static ractor_message *
key_of(mrb_state *mrb, mrb_value k)
{
  if (!mrb_string_p(k) && !ractor_shareable_p(mrb, k)) {
    mrb_raisef(mrb, E_ARGUMENT_ERROR, "key must be shareable: %T", k);
  }
  return ractor_message_new_key(mrb, k);
}

/* Locks the mutex of the table, after a synchronize of another Ractor. False as wait_for. */
static bool
table_enter(mrb_state *mrb, table *t)
{
  ractor_mutex_lock(&t->mutex);
  return wait_for(mrb, &t->holder, true, &t->cond, &t->mutex);
}

/* #__find(key): [value], or nil */
static mrb_value
table_find(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  ractor_message *key = key_of(mrb, mrb_get_arg1(mrb));
  if (!table_enter(mrb, t)) {
    ractor_message_free(key);
    return ractor_again(mrb);
  }
  entry *e = entry_at(t, &key, false);
  box *b = e ? box_retain(e->b) : NULL;
  ractor_mutex_unlock(&t->mutex);
  ractor_message_free(key);
  if (b == NULL) return mrb_nil_value();
  mrb_value v = box_take(mrb, b);
  return mrb_ary_new_from_values(mrb, 1, &v);
}

/* Puts b at the key, or takes the key away with NULL, and returns what was there. */
static mrb_value
table_put(mrb_state *mrb, table *t, mrb_value k, box *b)
{
  ractor_message *key = key_of(mrb, k);
  if (!table_enter(mrb, t)) {
    ractor_message_free(key);
    box_release(b);
    return ractor_again(mrb);
  }
  entry *e = entry_at(t, &key, b != NULL);
  box *old = NULL;
  if (e) {
    old = e->b;
    e->b = b;
  }
  ractor_mutex_unlock(&t->mutex);
  ractor_message_free(key);
  if (e == NULL && b != NULL) {
    box_release(b);
    RACTOR_OOM(mrb);
  }
  return box_take(mrb, old);
}

static mrb_value
table_store(mrb_state *mrb, mrb_value self)
{
  mrb_value k, v;
  mrb_get_args(mrb, "oo", &k, &v);
  table *t = table_of(mrb, self);
  ractor_message_free(key_of(mrb, k)); /* a bad key raises before there is a box */
  return table_put(mrb, t, k, box_new(mrb, v));
}

static mrb_value
table_delete(mrb_state *mrb, mrb_value self)
{
  return table_put(mrb, table_of(mrb, self), mrb_get_arg1(mrb), NULL);
}

static mrb_value
table_lock(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  ractor_mutex_lock(&t->mutex);
  if (!wait_for(mrb, &t->holder, false, &t->cond, &t->mutex)) return ractor_again(mrb);
  t->holder = ractor_current_id();
  ractor_mutex_unlock(&t->mutex);
  return self;
}

static mrb_value
table_unlock(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  ractor_mutex_lock(&t->mutex);
  t->holder = 0;
  ractor_cond_broadcast(&t->cond);
  ractor_mutex_unlock(&t->mutex);
  return self;
}

/* #__claim(key) and #__unclaim(key): one Ractor at a time inside an update of the key */
static mrb_value
table_claim(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  ractor_message *key = key_of(mrb, mrb_get_arg1(mrb));
  ractor_mutex_lock(&t->mutex);
  entry *e = entry_at(t, &key, true);
  if (e && !wait_for(mrb, &e->holder, false, &t->cond, &t->mutex)) {
    ractor_message_free(key);
    return ractor_again(mrb);
  }
  if (e) e->holder = ractor_current_id();
  ractor_mutex_unlock(&t->mutex);
  ractor_message_free(key);
  if (e == NULL) RACTOR_OOM(mrb);
  return self;
}

static mrb_value
table_unclaim(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  ractor_message *key = key_of(mrb, mrb_get_arg1(mrb));
  ractor_mutex_lock(&t->mutex);
  entry *e = entry_at(t, &key, false);
  if (e) e->holder = 0;
  ractor_cond_broadcast(&t->cond);
  ractor_mutex_unlock(&t->mutex);
  ractor_message_free(key);
  return self;
}

/* #__pairs: [key, value, key, value, ...] as they were at one moment */
struct pairs { entry *e; box **boxes; ractor_message **keys; size_t n; };

static mrb_value
pairs_body(mrb_state *mrb, void *ud)
{
  struct pairs *p = ud;
  mrb_value ary = mrb_ary_new_capa(mrb, (mrb_int)p->n * 2);
  int ai = mrb_gc_arena_save(mrb);
  for (size_t i = 0; i < p->n; i++) {
    mrb_ary_push(mrb, ary, ractor_message_load(mrb, p->keys[i])); /* an entry stays as long as its table */
    mrb_ary_push(mrb, ary, ractor_message_load(mrb, p->boxes[i]->m));
    mrb_gc_arena_restore(mrb, ai);
  }
  return ary;
}

static mrb_value
table_pairs(mrb_state *mrb, mrb_value self)
{
  table *t = table_of(mrb, self);
  if (!table_enter(mrb, t)) return ractor_again(mrb);
  struct pairs p = { t->first, NULL, NULL, 0 };
  p.boxes = ractor_malloc(sizeof(box *) * (t->n + 1));
  p.keys = ractor_malloc(sizeof(ractor_message *) * (t->n + 1));
  bool ok = p.boxes && p.keys;
  if (ok) {
    for (entry *e = t->first; e; e = e->next) {
      if (e->b == NULL) continue;
      p.keys[p.n] = e->key;
      p.boxes[p.n++] = box_retain(e->b);
    }
  }
  ractor_mutex_unlock(&t->mutex);
  mrb_bool error = !ok;
  mrb_value v = ok ? mrb_protect_error(mrb, pairs_body, &p, &error) : mrb_obj_value(mrb->nomem_err);
  for (size_t i = 0; i < p.n; i++) box_release(p.boxes[i]);
  ractor_free(p.boxes);
  ractor_free(p.keys);
  if (error) mrb_exc_raise(mrb, v);
  return v;
}

static struct RClass *
define(mrb_state *mrb, mrb_sym name, mrb_func_t make)
{
  struct RClass *c = mrb_define_class_under_id(mrb, mrb_class_get(mrb, "Ractor"), name, mrb->object_class);
  MRB_SET_INSTANCE_TT(c, MRB_TT_CDATA);
  mrb_define_class_method_id(mrb, c, MRB_SYM(__new), make, MRB_ARGS_OPT(1));
  return c;
}

void
mrb_picoruby_ractor_sharing_gem_init(mrb_state *mrb)
{
  struct RClass *cells[] = { define(mrb, MRB_SYM(TVar), tvar_s_new), define(mrb, MRB_SYM(LockVar), lockvar_s_new) };
  for (int i = 0; i < 2; i++) {
    mrb_define_method_id(mrb, cells[i], MRB_SYM(__get), cell_get, MRB_ARGS_NONE());
    mrb_define_method_id(mrb, cells[i], MRB_SYM(__peek), cell_peek, MRB_ARGS_NONE());
  }
  mrb_define_method_id(mrb, cells[0], MRB_SYM(__read), tvar_read, MRB_ARGS_REQ(1));
  mrb_define_class_method_id(mrb, cells[0], MRB_SYM(__clock), tvar_s_clock, MRB_ARGS_NONE());
  mrb_define_class_method_id(mrb, cells[0], MRB_SYM(__commit), tvar_s_commit, MRB_ARGS_REQ(3));
  mrb_define_method_id(mrb, cells[1], MRB_SYM(__set), cell_set, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, cells[1], MRB_SYM(__lock), cell_lock, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, cells[1], MRB_SYM(__unlock), cell_unlock, MRB_ARGS_NONE());

  struct RClass *tables[] = { define(mrb, MRB_SYM(LockHash), lockhash_s_new), define(mrb, MRB_SYM(KeyLockHash), keylockhash_s_new) };
  for (int i = 0; i < 2; i++) {
    mrb_define_method_id(mrb, tables[i], MRB_SYM(__find), table_find, MRB_ARGS_REQ(1));
    mrb_define_method_id(mrb, tables[i], MRB_SYM(__store), table_store, MRB_ARGS_REQ(2));
    mrb_define_method_id(mrb, tables[i], MRB_SYM(__delete), table_delete, MRB_ARGS_REQ(1));
    mrb_define_method_id(mrb, tables[i], MRB_SYM(__pairs), table_pairs, MRB_ARGS_NONE());
  }
  mrb_define_method_id(mrb, tables[0], MRB_SYM(__lock), table_lock, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, tables[0], MRB_SYM(__unlock), table_unlock, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, tables[1], MRB_SYM(__claim), table_claim, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, tables[1], MRB_SYM(__unclaim), table_unclaim, MRB_ARGS_REQ(1));
}

void
mrb_picoruby_ractor_sharing_gem_final(mrb_state *mrb)
{
  (void)mrb;
}

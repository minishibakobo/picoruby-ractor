/* Frozen contents that every VM reads in place (RACTOR_SHARE=1), instead of a copy for each.
 *
 * A frozen String, Array or Hash that reaches nothing but such objects and values without a VM is copied once, to a
 * region: one block of memory outside every VM, with the objects as mruby lays them out. The object it was made from
 * keeps its place in its VM and lets go of its own contents for those of the region. A message then says where in
 * the region the object is, and another VM uses it there.
 *
 * A region is a shared object: it lives as long as a VM or a message refers to it. The wrapper of each VM is what
 * the GC marks for every reference into the region (mrb_shared_contents_anchor). VMs stay apart in all else.
 *
 * mruby needs patches/mruby-shared-contents.patch for it. */
#include "internal.h"

#if RACTOR_SHARE

#if !defined(MRB_NO_BOXING) || !defined(MRB_64BIT)
#error "RACTOR_SHARE=1 needs a 64-bit build with MRB_NO_BOXING"
#endif

/* Smaller contents are copied: a region costs each VM an object to keep it by. */
#ifndef RACTOR_SHARE_MIN
#define RACTOR_SHARE_MIN 1024
#endif

#define MAX_DEPTH 1000

typedef struct region {
  struct RBasic head;        /* what `c` of the objects points to */
  ractor_shared shared;
  size_t bytes;
  uint32_t others_n;
  struct region **others;    /* the regions that this one points into */
  struct RBasic *root;
} region;

static size_t regions_n, regions_bytes;

static region *
region_of_shared(ractor_shared *s)
{
  return (region *)((char *)s - offsetof(region, shared));
}

static void
region_free(ractor_shared *s)
{
  region *g = region_of_shared(s);
  for (uint32_t i = 0; i < g->others_n; i++) ractor_shared_release(&g->others[i]->shared);
  __atomic_sub_fetch(&regions_n, 1, __ATOMIC_RELAXED);
  __atomic_sub_fetch(&regions_bytes, g->bytes, __ATOMIC_RELAXED);
  ractor_free(g->others);
  ractor_free(g);
}

static const ractor_shared_type region_type = { { "Ractor::Region", ractor_shared_dfree }, "Ractor::Region", region_free };

static struct RBasic *
anchor(mrb_state *mrb, struct RBasic *head)
{
  return ractor_shared_wrapper(mrb, &((region *)head)->shared);
}

/* Has this VM hold g and those it points into, as long as the result lives. */
static mrb_value
hold(mrb_state *mrb, region *g)
{
  struct RBasic *there = anchor(mrb, &g->head);
  if (there) {
    mrb_value v = mrb_obj_value(there);
    mrb_gc_protect(mrb, v);
    return v;
  }
  mrb_value others = mrb_nil_value();
  if (g->others_n > 0) {
    others = mrb_ary_new_capa(mrb, g->others_n);
    int ai = mrb_gc_arena_save(mrb);
    for (uint32_t i = 0; i < g->others_n; i++) {
      mrb_ary_push(mrb, others, hold(mrb, g->others[i]));
      mrb_gc_arena_restore(mrb, ai);
    }
  }
  ractor_shared_retain(&g->shared);
  mrb_value v = ractor_shared_wrap(mrb, &g->shared);
  if (!mrb_nil_p(others)) mrb_obj_iv_set_force(mrb, mrb_obj_ptr(v), MRB_SYM(__others), others);
  return v;
}

/* ---- what can go to a region ---- */

enum { DOUBTFUL = 1, GOOD, BAD };

static struct ractor_probed *
probed_at(ractor_probe *t, void *obj)
{
  if (t->n * 2 >= t->cap) {
    size_t cap = t->cap ? t->cap * 2 : 64;
    struct ractor_probed *tab = ractor_malloc(cap * sizeof(*tab));
    if (tab == NULL) return NULL;
    memset(tab, 0, cap * sizeof(*tab));
    for (size_t i = 0; i < t->cap; i++) {
      if (t->tab[i].obj == NULL) continue;
      size_t j = ractor_slot_of(t->tab[i].obj, cap);
      while (tab[j].obj) j = (j + 1) & (cap - 1);
      tab[j] = t->tab[i];
    }
    ractor_free(t->tab);
    t->tab = tab;
    t->cap = cap;
  }
  size_t i = ractor_slot_of(obj, t->cap);
  while (t->tab[i].obj && t->tab[i].obj != obj) i = (i + 1) & (t->cap - 1);
  return &t->tab[i];
}

struct pairs { mrb_state *mrb; ractor_probe *t; int depth; bool ok; };

static bool probe(mrb_state *mrb, ractor_probe *t, mrb_value v, int depth);

static int
probe_pair(mrb_state *mrb, mrb_value k, mrb_value v, void *ud)
{
  struct pairs *p = ud;
  p->ok = probe(mrb, p->t, k, p->depth) && probe(mrb, p->t, v, p->depth);
  return !p->ok;
}

/* A symbol that has the same number in every VM: one of the build's, or one so short that the number spells it. */
static bool
symbol_everywhere_p(mrb_sym s)
{
#ifdef MRB_USE_ALL_SYMBOLS
  return s <= mrb_presym_max();
#else
  return s <= mrb_presym_max() || s >= (1 << 20);
#endif
}

static bool
probe(mrb_state *mrb, ractor_probe *t, mrb_value v, int depth)
{
  if (mrb_immediate_p(v)) {
    switch (mrb_type(v)) {
    case MRB_TT_SYMBOL: return symbol_everywhere_p(mrb_symbol(v));
    case MRB_TT_CPTR: case MRB_TT_UNDEF: return false;
    default: return true;
    }
  }
  struct RBasic *o = mrb_basic_ptr(v);
  if (MRB_SHARED_CONTENTS_P(o)) return true;
  if (!o->frozen || depth > MAX_DEPTH) return false;
  switch (o->tt) {
  case MRB_TT_STRING: if (o->c != mrb->string_class) return false; break;
  case MRB_TT_ARRAY: if (o->c != mrb->array_class) return false; break;
  case MRB_TT_HASH: if (o->c != mrb->hash_class || mrb_hash_shared_size((struct RHash *)o) == SIZE_MAX) return false; break;
  default: return false;
  }
  if (mrb_gc_giv_p(mrb, o)) return false; /* instance variables */
  struct ractor_probed *at = probed_at(t, o);
  if (at == NULL) return false;
  if (at->obj) return at->is == GOOD; /* one that is still doubtful reaches itself */
  *at = (struct ractor_probed){ o, o->tt == MRB_TT_STRING ? GOOD : DOUBTFUL, 0 };
  t->n++;
  if (o->tt == MRB_TT_STRING) {
    mrb_str_valid_encoding_p(mrb, v); /* notes in the flags what it finds: later nobody may write there */
    return true;
  }
  bool ok = true;
  if (o->tt == MRB_TT_ARRAY) {
    for (mrb_int i = 0; ok && i < RARRAY_LEN(v); i++) ok = probe(mrb, t, RARRAY_PTR(v)[i], depth + 1);
  }
  else {
    struct pairs p = { mrb, t, depth + 1, true };
    mrb_hash_foreach(mrb, mrb_hash_ptr(v), probe_pair, &p);
    ok = p.ok;
  }
  at = probed_at(t, o); /* the table may have grown */
  if (at == NULL) return false;
  at->is = ok ? GOOD : BAD;
  return ok;
}

/* ---- making one ---- */

/* The objects of a new region, in the order they lie there. */
struct plan {
  mrb_state *mrb;
  ractor_probe places;       /* obj -> its offset */
  struct RBasic **objs;
  size_t n, cap, bytes;
  region **others;
  size_t others_n, others_cap;
  char *mem;
  bool ok;
};

static bool
room(void **p, size_t *cap, size_t need, size_t size)
{
  if (need <= *cap) return true;
  size_t n = *cap ? *cap * 2 : 16;
  void *q = ractor_realloc(*p, n * size);
  if (q == NULL) return false;
  *p = q;
  *cap = n;
  return true;
}

#define ALIGN(n) (((n) + 15) & ~(size_t)15)
/* Every object takes the 5 words that mruby gives one. */
#define OBJECT_BYTES ALIGN(sizeof(void *) * 5)

static size_t
contents_bytes(struct RBasic *o)
{
  switch (o->tt) {
  case MRB_TT_STRING: return RSTR_EMBED_P((struct RString *)o) ? 0 : (size_t)((struct RString *)o)->as.heap.len + 1;
  case MRB_TT_ARRAY: return ARY_EMBED_P((struct RArray *)o) ? 0 : (size_t)((struct RArray *)o)->as.heap.len * sizeof(mrb_value);
  default: return mrb_hash_shared_size((struct RHash *)o);
  }
}

static void plan_value(struct plan *p, mrb_value v);

static int
plan_pair(mrb_state *mrb, mrb_value k, mrb_value v, void *ud)
{
  (void)mrb;
  plan_value(ud, k);
  plan_value(ud, v);
  return !((struct plan *)ud)->ok;
}

static void
plan_other(struct plan *p, region *g)
{
  for (size_t i = 0; i < p->others_n; i++) {
    if (p->others[i] == g) return;
  }
  p->ok = p->ok && room((void **)&p->others, &p->others_cap, p->others_n + 1, sizeof(*p->others));
  if (p->ok) p->others[p->others_n++] = g;
}

static void
plan_value(struct plan *p, mrb_value v)
{
  if (!p->ok || mrb_immediate_p(v)) return;
  struct RBasic *o = mrb_basic_ptr(v);
  if (MRB_SHARED_CONTENTS_P(o)) {
    plan_other(p, (region *)o->c);
    return;
  }
  struct ractor_probed *at = probed_at(&p->places, o);
  if (at && at->obj) return;
  if (at == NULL || !room((void **)&p->objs, &p->cap, p->n + 1, sizeof(*p->objs))) {
    p->ok = false;
    return;
  }
  *at = (struct ractor_probed){ o, GOOD, p->bytes };
  p->places.n++;
  p->objs[p->n++] = o;
  p->bytes += OBJECT_BYTES + ALIGN(contents_bytes(o));
  if (o->tt == MRB_TT_ARRAY) {
    for (mrb_int i = 0; i < RARRAY_LEN(v); i++) plan_value(p, RARRAY_PTR(v)[i]);
  }
  else if (o->tt == MRB_TT_HASH) {
    mrb_hash_foreach(p->mrb, mrb_hash_ptr(v), plan_pair, p);
  }
}

/* v as the region has it. The type comes from v: its object there may still have to be written. */
static mrb_value
placed(struct plan *p, mrb_value v)
{
  if (mrb_immediate_p(v)) return v;
  struct RBasic *o = mrb_basic_ptr(v);
  if (MRB_SHARED_CONTENTS_P(o)) return o->gc_color == MRB_GC_RED ? v : mrb_obj_value(((region *)o->c)->root);
  v.value.p = p->mem + probed_at(&p->places, o)->at;
  return v;
}

static void
place(struct plan *p, region *g, struct RBasic *o)
{
  char *to = p->mem + probed_at(&p->places, o)->at, *contents = to + OBJECT_BYTES;
  switch (o->tt) {
  case MRB_TT_STRING: {
    struct RString *s = (struct RString *)to;
    *s = *(struct RString *)o;
    if (!RSTR_EMBED_P(s)) {
      memcpy(contents, s->as.heap.ptr, (size_t)s->as.heap.len);
      contents[s->as.heap.len] = '\0';
      s->as.heap.ptr = contents;
      s->as.heap.aux.capa = s->as.heap.len;
      s->flags &= ~MRB_STR_TYPE_MASK;
    }
    break;
  }
  case MRB_TT_ARRAY: {
    struct RArray *a = (struct RArray *)to;
    *a = *(struct RArray *)o;
    if (!ARY_EMBED_P(a)) {
      a->flags &= ~MRB_ARY_SHARED;
      a->as.heap.ptr = (mrb_value *)contents;
      a->as.heap.aux.capa = a->as.heap.len;
    }
    mrb_value *from = ARY_PTR((struct RArray *)o), *into = ARY_PTR(a);
    for (mrb_int i = 0; i < ARY_LEN(a); i++) into[i] = placed(p, from[i]);
    break;
  }
  default: {
    mrb_value *pairs;
    uint32_t n;
    mrb_hash_shared_copy((struct RHash *)to, (struct RHash *)o, contents, &pairs, &n);
    for (uint32_t i = 0; i < n * 2; i += 2) {
      if (mrb_undef_p(pairs[i])) continue;
      pairs[i] = placed(p, pairs[i]);
      pairs[i + 1] = placed(p, pairs[i + 1]);
    }
    break;
  }
  }
  struct RBasic *b = (struct RBasic *)to;
  b->c = (struct RClass *)g;
  b->gc_color = MRB_GC_RED;
  b->frozen = 1;
  b->flags |= MRB_FL_SHARED_CONTENTS;
}

static region *
region_new(struct plan *p)
{
  size_t head = ALIGN(sizeof(region));
  region *g = ractor_malloc(head + p->bytes);
  if (g == NULL) return NULL;
  memset(g, 0, sizeof(*g));
  g->head.tt = MRB_TT_UNDEF;
  g->head.gc_color = MRB_GC_RED;
  g->head.frozen = 1;
  ractor_shared_init(&g->shared, &region_type);
  g->bytes = head + p->bytes;
  p->mem = (char *)g + head;
  for (size_t i = 0; i < p->n; i++) place(p, g, p->objs[i]);
  g->root = (struct RBasic *)p->mem;
  g->others = p->others;
  g->others_n = (uint32_t)p->others_n;
  p->others = NULL;
  for (uint32_t i = 0; i < g->others_n; i++) ractor_shared_retain(&g->others[i]->shared);
  __atomic_add_fetch(&regions_n, 1, __ATOMIC_RELAXED);
  __atomic_add_fetch(&regions_bytes, g->bytes, __ATOMIC_RELAXED);
  return g;
}

/* o goes on as the root of g; what was in it is let go. */
static void
adopt(mrb_state *mrb, struct RBasic *o, region *g)
{
  switch (o->tt) {
  case MRB_TT_STRING:
    mrb_gc_free_str(mrb, (struct RString *)o);
    ((struct RString *)o)->as = ((struct RString *)g->root)->as;
    break;
  case MRB_TT_ARRAY: {
    struct RArray *a = (struct RArray *)o;
    if (ARY_SHARED_P(a)) mrb_ary_decref(mrb, a->as.heap.aux.shared);
    else if (!ARY_EMBED_P(a)) mrb_free(mrb, a->as.heap.ptr);
    a->as = ((struct RArray *)g->root)->as;
    break;
  }
  default: {
    struct RHash *h = (struct RHash *)o, *root = (struct RHash *)g->root;
    mrb_gc_free_hash(mrb, h);
    h->ea_capa = root->ea_capa;
    h->ea_n_used = root->ea_n_used;
    h->hsh = root->hsh;
    break;
  }
  }
  o->flags = g->root->flags;
  o->c = (struct RClass *)g;
  mrb_write_barrier(mrb, o);
}

struct RBasic *
ractor_region_place(mrb_state *mrb, ractor_probe *known, mrb_value v, ractor_shared **in)
{
  if (mrb_immediate_p(v)) return NULL;
  struct RBasic *o = mrb_basic_ptr(v);
  if (!MRB_SHARED_CONTENTS_P(o)) {
    if (!o->frozen || !probe(mrb, known, v, 0)) return NULL;
    struct plan p = { .mrb = mrb, .ok = true };
    plan_value(&p, v);
    region *g = p.ok && p.bytes >= RACTOR_SHARE_MIN ? region_new(&p) : NULL;
    ractor_free(p.places.tab);
    ractor_free(p.objs);
    ractor_free(p.others);
    if (g == NULL) return NULL;
    mrb_bool error = FALSE;
    int ai = mrb_gc_arena_save(mrb);
    ractor_region_hold(mrb, &g->shared, &error);
    if (!error) adopt(mrb, o, g);
    mrb_gc_arena_restore(mrb, ai);
    ractor_shared_release(&g->shared); /* the wrapper has its own */
    if (error) return NULL;
  }
  region *g = (region *)o->c;
  *in = &g->shared;
  return o->gc_color == MRB_GC_RED ? o : g->root;
}

static mrb_value
hold_body(mrb_state *mrb, void *g)
{
  return hold(mrb, g);
}

void
ractor_region_hold(mrb_state *mrb, ractor_shared *s, mrb_bool *error)
{
  region *g = region_of_shared(s);
  if (error == NULL) hold(mrb, g);
  else mrb_gc_protect(mrb, mrb_protect_error(mrb, hold_body, g, error));
}

/* Ractor.__regions: [how many there are, their bytes] in the whole process */
static mrb_value
regions(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  return mrb_assoc_new(mrb, mrb_int_value(mrb, (mrb_int)__atomic_load_n(&regions_n, __ATOMIC_RELAXED)),
                       mrb_int_value(mrb, (mrb_int)__atomic_load_n(&regions_bytes, __ATOMIC_RELAXED)));
}

void
ractor_region_init(mrb_state *mrb, struct RClass *ractor)
{
  if (ractor_vm_now->main) mrb_shared_contents_anchor = anchor;
  struct RClass *c = mrb_define_class_under_id(mrb, ractor, MRB_SYM(Region), mrb->object_class);
  MRB_SET_INSTANCE_TT(c, MRB_TT_CDATA);
  mrb_undef_class_method_id(mrb, c, MRB_SYM(new));
  mrb_define_class_method_id(mrb, ractor, MRB_SYM(__regions), regions, MRB_ARGS_NONE());
}

#endif

/* Ractor::Table: Hashes and Arrays that all Ractors read in one place, and the bytes of long frozen Strings.
 *
 * A table is one piece of memory outside any VM, which nobody writes after it was made. What a VM has of it is a view,
 * a data object that says which Hash or Array of the table it is. Reading one makes an object of this VM from that one
 * value: a number, a String, or the view of what is further inside. */
#include "internal.h"
#include <mruby/range.h>

/* ---- the bytes of a frozen String ---- */

struct bytes { ractor_shared shared; char *ptr; mrb_int len; };

static void
bytes_free(ractor_shared *s)
{
  ractor_free(((struct bytes *)s)->ptr);
  ractor_free(s);
}

static const ractor_shared_type bytes_type = { { "Ractor::Bytes", ractor_shared_dfree }, "Ractor::Bytes", bytes_free };

/* Makes s one that reads bytes of `holder`, an object that keeps them for as long as the GC finds it: mruby's own way
 * for a String that reads those of another one. */
static void
string_reads(mrb_state *mrb, struct RString *s, char *ptr, mrb_int len, struct RBasic *holder)
{
  s->as.heap.ptr = ptr;
  s->as.heap.len = (mrb_ssize)len;
  s->as.heap.aux.fshared = (struct RString *)holder;
  RSTR_SET_TYPE(s, FSHARED);
  mrb_field_write_barrier(mrb, (struct RBasic *)s, holder);
}

ractor_shared *
ractor_bytes_of(mrb_state *mrb, mrb_value str)
{
  struct RString *s = mrb_str_ptr(str);
  if (RSTR_EMBED_P(s) || RSTR_LEN(s) < RACTOR_SHARED_BYTES_MIN) return NULL;
  if (RSTR_FSHARED_P(s)) {
    mrb_value holder = mrb_obj_value(s->as.heap.aux.fshared);
    ractor_shared *there = ractor_shared_ptr(holder);
    /* a part of one goes as a copy */
    if (there && there->type == &bytes_type && ((struct bytes *)there)->ptr == RSTR_PTR(s) && ((struct bytes *)there)->len == RSTR_LEN(s)) {
      return there;
    }
  }
  struct bytes *b = ractor_malloc(sizeof(*b));
  if (b == NULL) RACTOR_OOM(mrb);
  ractor_shared_init(&b->shared, &bytes_type);
  b->len = RSTR_LEN(s);
  b->ptr = NULL;
  bool alone = (s->flags & MRB_STR_TYPE_MASK) == MRB_STR_NORMAL;
  if (!alone) {
    b->ptr = ractor_malloc((size_t)b->len + 1);
    if (b->ptr == NULL) {
      ractor_free(b);
      RACTOR_OOM(mrb);
    }
    memcpy(b->ptr, RSTR_PTR(s), (size_t)b->len);
    b->ptr[b->len] = '\0';
  }
  mrb_value holder = ractor_shared_wrap(mrb, &b->shared); /* gives b back if it raises */
  if (alone) b->ptr = s->as.heap.ptr;
  else mrb_gc_free_str(mrb, s);
  string_reads(mrb, s, b->ptr, b->len, mrb_basic_ptr(holder));
  return &b->shared;
}

mrb_value
ractor_bytes_string(mrb_state *mrb, ractor_shared *s)
{
  struct bytes *b = (struct bytes *)s;
  ractor_shared_retain(s);
  mrb_value holder = ractor_shared_wrap(mrb, s), v = mrb_str_new(mrb, NULL, 0);
  string_reads(mrb, mrb_str_ptr(v), b->ptr, b->len, mrb_basic_ptr(holder));
  return v;
}

/* ---- tables ---- */

enum { C_NIL, C_FALSE, C_TRUE, C_INT, C_FLOAT, C_STR, C_SYM, C_HASH, C_ARY };

/* One value. Strings, Hashes and Arrays lie elsewhere in the table, `at` bytes from its start. */
struct cell {
  uint32_t kind;  /* and the encoding of a String, from bit 8 on */
  uint32_t len;
  union { int64_t i; double f; uint64_t at; } u;
};
#define KIND(c) ((c)->kind & 0xff)

struct pair { uint32_t hash, unused; struct cell key, val; };
/* After it: the cells of an Array; the pairs of a Hash, and then the places for its look-ups: 1 + the number of a pair */
struct node { uint32_t kind, n, places, unused; };

struct table { ractor_shared shared; char *mem; size_t len, cap; };

static void
table_free(ractor_shared *s)
{
  ractor_free(((struct table *)s)->mem);
  ractor_free(s);
}

static const ractor_shared_type table_type = { { "Ractor::Table", NULL }, "Ractor::Table", table_free };

/* The views of a VM take their memory from here, and count as one reference to the table: to read a row must not write
 * what the other threads read. */
struct views { struct table *t; struct view *spare; uint32_t n; struct views *next; };
struct view { struct views *of; union { const struct node *node; struct view *next; } u; };

enum { VIEWS = 64 };
struct slab { struct slab *next; struct view v[VIEWS]; };

static void
view_free(mrb_state *mrb, void *p)
{
  (void)mrb;
  struct view *v = p;
  if (v == NULL) return;
  struct views *of = v->of;
  ractor_vm *vm = ractor_vm_now;
  v->u.next = vm->views_spare;
  vm->views_spare = v;
  if (--of->n > 0) return;
  for (struct views **q = &vm->views; *q; q = &(*q)->next) {
    if (*q == of) {
      *q = of->next;
      break;
    }
  }
  ractor_shared_release(&of->t->shared);
  ractor_free(of);
}

static const mrb_data_type view_type = { "Ractor::Table", view_free };

void
ractor_views_close(ractor_vm *vm)
{
  for (struct slab *s = vm->views_slabs, *next; s; s = next) {
    next = s->next;
    ractor_free(s);
  }
}

static mrb_value
view_new(mrb_state *mrb, struct RClass *c, struct views *of, const struct node *node)
{
  ractor_vm *vm = ractor_vm_now;
  if (vm->views_spare == NULL) {
    struct slab *s = ractor_malloc(sizeof(*s));
    if (s == NULL) RACTOR_OOM(mrb);
    s->next = vm->views_slabs;
    vm->views_slabs = s;
    for (int i = 0; i < VIEWS; i++) {
      s->v[i].u.next = vm->views_spare;
      vm->views_spare = &s->v[i];
    }
  }
  struct RData *d = mrb_data_object_alloc(mrb, c, NULL, &view_type);
  struct view *v = vm->views_spare;
  vm->views_spare = v->u.next;
  v->of = of;
  v->u.node = node;
  of->n++;
  d->data = v;
  d->frozen = 1;
  return mrb_obj_value(d);
}

/* A view of the table t in this VM. */
static mrb_value
table_view(mrb_state *mrb, struct table *t, size_t at)
{
  ractor_vm *vm = ractor_vm_now;
  struct RClass *c = ractor_class_find(mrb, "Ractor::Table");
  struct views *of = vm->views;
  while (of && of->t != t) of = of->next;
  if (of == NULL) {
    of = ractor_malloc(sizeof(*of));
    if (of == NULL) RACTOR_OOM(mrb);
    ractor_shared_retain(&t->shared);
    *of = (struct views){ .t = t, .n = 1, .next = vm->views };
    vm->views = of;
    /* counted until the view is there, which can raise */
    mrb_value v = mrb_nil_value();
    struct mrb_jmpbuf *prev = mrb->jmp, here;
    MRB_TRY(&here) {
      mrb->jmp = &here;
      v = view_new(mrb, c, of, (const struct node *)(t->mem + at));
      mrb->jmp = prev;
    } MRB_CATCH(&here) {
      mrb->jmp = prev;
      vm->views = of->next;
      ractor_free(of);
      ractor_shared_release(&t->shared);
      MRB_THROW(prev);
    } MRB_END_EXC(&here);
    of->n--;
    return v;
  }
  return view_new(mrb, c, of, (const struct node *)(t->mem + at));
}

static struct view *
view_of(mrb_state *mrb, mrb_value self)
{
  return mrb_data_get_ptr(mrb, self, &view_type);
}

ractor_shared *
ractor_table_ptr(mrb_value v, uint64_t *at)
{
  if (mrb_type(v) != MRB_TT_CDATA || RDATA(v)->type != &view_type || RDATA(v)->data == NULL) return NULL;
  struct view *w = RDATA(v)->data;
  *at = (uint64_t)((const char *)w->u.node - w->of->t->mem);
  return &w->of->t->shared;
}

mrb_value
ractor_table_view(mrb_state *mrb, ractor_shared *s, uint64_t at)
{
  return table_view(mrb, (struct table *)s, (size_t)at);
}

/* ---- making one ---- */

struct maker {
  mrb_state *mrb;
  struct table *t;
  uint32_t *strs;      /* the Strings that are there, by their bytes: 1 + the place / 8 */
  size_t strs_n, strs_cap;
  int depth;
};

static size_t
take(struct maker *m, size_t n)
{
  struct table *t = m->t;
  size_t at = (t->len + 7) & ~(size_t)7;
  if (at + n > t->cap) {
    size_t cap = t->cap ? t->cap : 256;
    while (cap < at + n) cap += cap / 2;
    char *p = ractor_realloc(t->mem, cap);
    if (p == NULL) RACTOR_OOM(m->mrb);
    t->mem = p;
    t->cap = cap;
  }
  memset(t->mem + t->len, 0, at + n - t->len);
  t->len = at + n;
  return at;
}

static uint32_t
hash_bytes(const char *p, size_t n, uint32_t h)
{
  h ^= (uint32_t)n * 0x9e3779b1u;
  for (; n >= 4; p += 4, n -= 4) {
    uint32_t v;
    memcpy(&v, p, 4);
    h = (h ^ v) * 0x85ebca6bu;
    h ^= h >> 15;
  }
  for (; n > 0; p++, n--) h = (h ^ (uint8_t)*p) * 0x01000193u;
  return h ^ h >> 13;
}

/* The bytes of a String, once for all that have the same. Before them: how many. */
static size_t
put_bytes(struct maker *m, const char *p, size_t n)
{
  if (m->strs_n * 2 >= m->strs_cap) {
    size_t cap = m->strs_cap ? m->strs_cap * 2 : 64;
    uint32_t *tab = ractor_malloc(cap * sizeof(*tab));
    if (tab == NULL) RACTOR_OOM(m->mrb);
    memset(tab, 0, cap * sizeof(*tab));
    for (size_t i = 0; i < m->strs_cap; i++) {
      if (m->strs[i] == 0) continue;
      const char *s = m->t->mem + (size_t)(m->strs[i] - 1) * 8;
      uint32_t len;
      memcpy(&len, s, 4);
      size_t j = hash_bytes(s + 4, len, 0) & (cap - 1);
      while (tab[j]) j = (j + 1) & (cap - 1);
      tab[j] = m->strs[i];
    }
    ractor_free(m->strs);
    m->strs = tab;
    m->strs_cap = cap;
  }
  size_t j = hash_bytes(p, n, 0) & (m->strs_cap - 1);
  for (; m->strs[j]; j = (j + 1) & (m->strs_cap - 1)) {
    const char *s = m->t->mem + (size_t)(m->strs[j] - 1) * 8;
    uint32_t len;
    memcpy(&len, s, 4);
    if (len == n && memcmp(s + 4, p, n) == 0) return (size_t)(m->strs[j] - 1) * 8 + 4;
  }
  size_t at = take(m, 4 + n + 1);
  uint32_t len = (uint32_t)n;
  memcpy(m->t->mem + at, &len, 4);
  memcpy(m->t->mem + at + 4, p, n);
  m->strs[j] = (uint32_t)(at / 8) + 1;
  m->strs_n++;
  return at + 4;
}

static uint32_t
hash_cell(const struct cell *c, const char *bytes)
{
  uint32_t kind = KIND(c);
  if (kind == C_STR || kind == C_SYM) return hash_bytes(bytes, c->len, kind);
  return hash_bytes((const char *)&c->u, sizeof(c->u), kind);
}

static mrb_noreturn void
refuse(mrb_state *mrb, mrb_value v, const char *what)
{
  mrb_raisef(mrb, ractor_error(mrb, "Error"), "a Ractor::Table can not have %s: %T", what, v);
}

/* A value without others in it; false for a Hash or an Array. A String's `at` is left open: bytes has it. */
static bool
plain_cell(mrb_state *mrb, mrb_value v, struct cell *c, const char **bytes)
{
  memset(c, 0, sizeof(*c));
  if (mrb_nil_p(v)) return true; /* C_NIL */
  switch (mrb_type(v)) {
  case MRB_TT_FALSE: c->kind = C_FALSE; return true;
  case MRB_TT_TRUE: c->kind = C_TRUE; return true;
  case MRB_TT_INTEGER: c->kind = C_INT; c->u.i = mrb_integer(v); return true;
#ifndef MRB_NO_FLOAT
  case MRB_TT_FLOAT: c->kind = C_FLOAT; c->u.f = mrb_float(v); return true;
#endif
  case MRB_TT_SYMBOL: {
    mrb_int n;
    *bytes = mrb_sym_name_len(mrb, mrb_symbol(v), &n); /* of a short one: in a buffer until the next call */
    c->kind = C_SYM;
    c->len = (uint32_t)n;
    return true;
  }
  case MRB_TT_STRING:
    if (mrb_obj_class(mrb, v) != mrb->string_class) break;
    if (RSTRING_LEN(v) > UINT32_MAX - 16) mrb_raise(mrb, E_ARGUMENT_ERROR, "the String is too long");
    c->kind = C_STR | (mrb_str_ptr(v)->flags & (MRB_STR_CODERANGE_MASK | MRB_STR_ENCODING_MASK)) << 8;
    c->len = (uint32_t)RSTRING_LEN(v);
    *bytes = RSTRING_PTR(v);
    return true;
  case MRB_TT_ARRAY:
    if (mrb_obj_class(mrb, v) == mrb->array_class) return false;
    break;
  case MRB_TT_HASH:
    if (MRB_RHASH_DEFAULT_P(v) || (RHASH(v)->flags & MRB_HASH_COMPARE_BY_IDENTITY)) {
      refuse(mrb, v, "a Hash with a default or that compares by identity");
    }
    if (mrb_obj_class(mrb, v) == mrb->hash_class) return false;
    break;
  default:
    break;
  }
  refuse(mrb, v, "an object of this class");
}

static void put(struct maker *m, mrb_value v, size_t to);

struct filling { struct maker *m; size_t at; uint32_t i; };

static int
put_pair(mrb_state *mrb, mrb_value k, mrb_value v, void *ud)
{
  struct filling *f = ud;
  size_t at = f->at + f->i++ * sizeof(struct pair);
  struct cell c;
  const char *bytes = NULL;
  if (!plain_cell(mrb, k, &c, &bytes)) refuse(mrb, k, "a key of this class");
  uint32_t h = hash_cell(&c, bytes);
  memcpy(f->m->t->mem + at, &h, sizeof(h));
  put(f->m, k, at + offsetof(struct pair, key));
  put(f->m, v, at + offsetof(struct pair, val));
  return 0;
}

static void
put(struct maker *m, mrb_value v, size_t to)
{
  mrb_state *mrb = m->mrb;
  struct cell c;
  const char *bytes = NULL;
  if (plain_cell(mrb, v, &c, &bytes)) {
    if (bytes) c.u.at = put_bytes(m, bytes, c.len);
    memcpy(m->t->mem + to, &c, sizeof(c));
    return;
  }
  if (++m->depth > 200) mrb_raise(mrb, E_ARGUMENT_ERROR, "a Ractor::Table can not hold itself, or more than 200 levels");
  bool hash = mrb_hash_p(v);
  mrb_int n = hash ? mrb_hash_size(mrb, v) : RARRAY_LEN(v);
  if ((uint64_t)n > UINT32_MAX / 4) mrb_raise(mrb, E_ARGUMENT_ERROR, "too many elements");
  struct node node = { hash ? C_HASH : C_ARY, (uint32_t)n, 0, 0 };
  if (hash && n > 8) for (node.places = 16; node.places < (uint32_t)n * 2; node.places *= 2);
  size_t at = take(m, sizeof(node) + (size_t)n * (hash ? sizeof(struct pair) : sizeof(struct cell)) + node.places * sizeof(uint32_t));
  size_t first = at + sizeof(node);
  memcpy(m->t->mem + at, &node, sizeof(node));
  if (hash) {
    struct filling f = { m, first, 0 };
    mrb_hash_foreach(mrb, mrb_hash_ptr(v), put_pair, &f);
    const struct pair *pairs = (const struct pair *)(m->t->mem + first);
    uint32_t *places = (uint32_t *)(pairs + n);
    for (uint32_t i = 0; i < node.places / 2 && i < (uint32_t)n; i++) {
      uint32_t j = pairs[i].hash & (node.places - 1);
      while (places[j]) j = (j + 1) & (node.places - 1);
      places[j] = i + 1;
    }
  }
  else {
    for (mrb_int i = 0; i < n && i < RARRAY_LEN(v); i++) put(m, RARRAY_PTR(v)[i], first + (size_t)i * sizeof(struct cell));
  }
  c = (struct cell){ node.kind, (uint32_t)n, { .at = at } };
  memcpy(m->t->mem + to, &c, sizeof(c));
  m->depth--;
}

static mrb_value
make_body(mrb_state *mrb, void *ud)
{
  struct maker *m = ((void **)ud)[0];
  mrb_value v = *(mrb_value *)((void **)ud)[1];
  size_t root = take(m, sizeof(struct cell));
  put(m, v, root);
  char *p = ractor_realloc(m->t->mem, m->t->len);
  if (p) m->t->mem = p;
  struct cell *c = (struct cell *)(m->t->mem + root);
  return table_view(mrb, m->t, (size_t)c->u.at);
}

/* Ractor::Table.new(hash or array) */
static mrb_value
table_s_new(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_value v;
  mrb_get_args(mrb, "o", &v);
  if (mrb_data_check_get_ptr(mrb, v, &view_type)) return v;
  if (!mrb_hash_p(v) && !mrb_array_p(v)) mrb_raisef(mrb, E_TYPE_ERROR, "a Ractor::Table is made from a Hash or an Array, not %T", v);
  struct table *t = ractor_malloc(sizeof(*t));
  if (t == NULL) RACTOR_OOM(mrb);
  memset(t, 0, sizeof(*t));
  ractor_shared_init(&t->shared, &table_type);
  struct maker m = { .mrb = mrb, .t = t };
  void *ud[] = { &m, &v };
  mrb_bool raised = FALSE;
  mrb_value made = mrb_protect_error(mrb, make_body, ud, &raised);
  ractor_free(m.strs);
  ractor_shared_release(&t->shared); /* the view has one */
  if (raised) mrb_exc_raise(mrb, made);
  return made;
}

/* ---- reading ---- */

static mrb_value
string_at(mrb_state *mrb, mrb_value holder, const struct table *t, const struct cell *c)
{
  mrb_value v;
  if (c->len <= RSTRING_EMBED_LEN_MAX) v = mrb_str_new(mrb, t->mem + c->u.at, (mrb_int)c->len);
  else {
    v = mrb_str_new(mrb, NULL, 0);
    string_reads(mrb, mrb_str_ptr(v), t->mem + c->u.at, (mrb_int)c->len, mrb_basic_ptr(holder));
  }
  struct RString *s = mrb_str_ptr(v);
  s->flags = (s->flags & ~(MRB_STR_CODERANGE_MASK | MRB_STR_ENCODING_MASK)) | c->kind >> 8;
  s->frozen = 1;
  return v;
}

static mrb_value
value_at(mrb_state *mrb, mrb_value self, struct view *v, const struct cell *c)
{
  const struct table *t = v->of->t;
  switch (KIND(c)) {
  case C_FALSE: return mrb_false_value();
  case C_TRUE: return mrb_true_value();
  case C_INT: return mrb_int_value(mrb, (mrb_int)c->u.i);
#ifndef MRB_NO_FLOAT
  case C_FLOAT: return mrb_float_value(mrb, (mrb_float)c->u.f);
#endif
  case C_SYM: return mrb_symbol_value(mrb_intern(mrb, t->mem + c->u.at, c->len));
  case C_STR: return string_at(mrb, self, t, c);
  case C_HASH: case C_ARY: return view_new(mrb, mrb_obj_class(mrb, self), v->of, (const struct node *)(t->mem + c->u.at));
  default: return mrb_nil_value();
  }
}

static const struct cell *
find(mrb_state *mrb, const struct view *v, mrb_value key)
{
  const struct node *node = v->u.node;
  if (node->kind == C_ARY) {
    mrb_int i = mrb_as_int(mrb, key);
    if (i < 0) i += node->n;
    return i >= 0 && (uint64_t)i < node->n ? (const struct cell *)(node + 1) + i : NULL;
  }
  struct cell c;
  const char *bytes = NULL;
  if (!mrb_nil_p(key)) {
    switch (mrb_type(key)) { /* a key of another kind is not there */
    case MRB_TT_FALSE: case MRB_TT_TRUE: case MRB_TT_INTEGER: case MRB_TT_FLOAT: case MRB_TT_SYMBOL: break;
    case MRB_TT_STRING: if (mrb_obj_class(mrb, key) == mrb->string_class) break; /* fall through */
    default: return NULL;
    }
  }
  plain_cell(mrb, key, &c, &bytes);
  const struct pair *pairs = (const struct pair *)(node + 1);
  const uint32_t *places = (const uint32_t *)(pairs + node->n);
  const char *mem = v->of->t->mem;
  uint32_t h = hash_cell(&c, bytes), kind = KIND(&c), mask = node->places - 1;
  for (uint32_t i = node->places ? h & mask : 0; node->places ? places[i] != 0 : i < node->n; i = node->places ? (i + 1) & mask : i + 1) {
    const struct pair *p = &pairs[node->places ? places[i] - 1 : i];
    if (p->hash != h || KIND(&p->key) != kind || p->key.len != c.len) continue;
    if (bytes ? memcmp(mem + p->key.u.at, bytes, c.len) == 0 : p->key.u.i == c.u.i) return &p->val;
  }
  return NULL;
}

static mrb_value
table_aref(mrb_state *mrb, mrb_value self)
{
  struct view *v = view_of(mrb, self);
  const struct cell *c = find(mrb, v, mrb_get_arg1(mrb));
  return c ? value_at(mrb, self, v, c) : mrb_nil_value();
}

static mrb_value
table_key_p(mrb_state *mrb, mrb_value self)
{
  struct view *v = view_of(mrb, self);
  return mrb_bool_value(find(mrb, v, mrb_get_arg1(mrb)) != NULL);
}

static mrb_value
table_size(mrb_state *mrb, mrb_value self)
{
  return mrb_int_value(mrb, view_of(mrb, self)->u.node->n);
}

static mrb_value
table_hash_p(mrb_state *mrb, mrb_value self)
{
  return mrb_bool_value(view_of(mrb, self)->u.node->kind == C_HASH);
}

static const struct pair *
pair_at(mrb_state *mrb, struct view *v)
{
  mrb_int i;
  mrb_get_args(mrb, "i", &i);
  if (v->u.node->kind != C_HASH || i < 0 || (uint64_t)i >= v->u.node->n) mrb_raise(mrb, E_INDEX_ERROR, "no such pair");
  return (const struct pair *)(v->u.node + 1) + i;
}

static mrb_value
table_key_at(mrb_state *mrb, mrb_value self)
{
  struct view *v = view_of(mrb, self);
  return value_at(mrb, self, v, &pair_at(mrb, v)->key);
}

static mrb_value
table_value_at(mrb_state *mrb, mrb_value self)
{
  struct view *v = view_of(mrb, self);
  return value_at(mrb, self, v, &pair_at(mrb, v)->val);
}

/* All of it as objects of this VM, which the program can change. */
static mrb_value
copy_node(mrb_state *mrb, mrb_value self, struct view *v, const struct node *node)
{
  const struct table *t = v->of->t;
  bool hash = node->kind == C_HASH;
  mrb_value made = hash ? mrb_hash_new_capa(mrb, node->n) : mrb_ary_new_capa(mrb, node->n);
  int ai = mrb_gc_arena_save(mrb);
  for (uint32_t i = 0; i < node->n; i++) {
    const struct pair *p = (const struct pair *)(node + 1) + i;
    const struct cell *c = hash ? &p->val : (const struct cell *)(node + 1) + i;
    mrb_value x = KIND(c) == C_HASH || KIND(c) == C_ARY ? copy_node(mrb, self, v, (const struct node *)(t->mem + c->u.at))
                                                        : value_at(mrb, self, v, c);
    if (mrb_string_p(x)) mrb_basic_ptr(x)->frozen = 0;
    if (hash) mrb_hash_set(mrb, made, value_at(mrb, self, v, &p->key), x);
    else mrb_ary_push(mrb, made, x);
    mrb_gc_arena_restore(mrb, ai);
  }
  return made;
}

static mrb_value
table_copy(mrb_state *mrb, mrb_value self)
{
  struct view *v = view_of(mrb, self);
  return copy_node(mrb, self, v, v->u.node);
}

static mrb_value
table_eq(mrb_state *mrb, mrb_value self)
{
  struct view *a = view_of(mrb, self), *b = mrb_data_check_get_ptr(mrb, mrb_get_arg1(mrb), &view_type);
  return mrb_bool_value(b && a->u.node == b->u.node);
}

void
ractor_table_init(mrb_state *mrb, struct RClass *ractor)
{
  struct RClass *b = mrb_define_class_under_id(mrb, ractor, MRB_SYM(Bytes), mrb->object_class);
  MRB_SET_INSTANCE_TT(b, MRB_TT_CDATA);
  mrb_undef_class_method_id(mrb, b, MRB_SYM(new));
  struct RClass *c = mrb_define_class_under_id(mrb, ractor, MRB_SYM(Table), mrb->object_class);
  MRB_SET_INSTANCE_TT(c, MRB_TT_CDATA);
  mrb_define_class_method_id(mrb, c, MRB_SYM(new), table_s_new, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_OPSYM(aref), table_aref, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM_Q(key), table_key_p, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM(size), table_size, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_SYM_Q(hash), table_hash_p, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_SYM(__key_at), table_key_at, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM(__value_at), table_value_at, MRB_ARGS_REQ(1));
  mrb_define_method_id(mrb, c, MRB_SYM(__copy), table_copy, MRB_ARGS_NONE());
  mrb_define_method_id(mrb, c, MRB_OPSYM(eq), table_eq, MRB_ARGS_REQ(1));
}

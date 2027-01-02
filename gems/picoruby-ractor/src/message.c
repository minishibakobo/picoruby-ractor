/* Messages: a value written out of one VM and read into another.
 *
 * The bytes stay in this process, so numbers are in the machine's own order. An object met twice is
 * written once: its first tag gets TAG_AGAIN, and the second time is TAG_BACK with the first's place. */
#include "internal.h"
#include <mruby/range.h>

enum tag {
  T_NIL, T_FALSE, T_TRUE, T_INT, T_FLOAT, T_SYM, T_STR, T_STR_MOVED, T_ARY, T_HASH, T_RANGE, T_OBJECT,
  T_EXC, T_CLASS, T_SHARED, T_PROC, T_STRUCT, T_BIGINT, T_RATIONAL, T_COMPLEX, T_SET, T_SHARED_KEY, T_TIME, T_IVARS, T_MOVED_DATA, T_STR_SHARED, T_TABLE, TAG_BACK,
  TAG_MASK = 0x3f, TAG_FROZEN = 0x40, TAG_AGAIN = 0x80
};

/* What the bytes point to: a shared object, the bytes of a moved string, or the parcel of a moved data object. */
struct ref { ractor_shared *shared; char *str; mrb_int len, capa; const ractor_movable *kind; void *parcel; };

struct ractor_message {
  uint8_t *data;
  size_t len;
  struct ref *refs;
  uint32_t refs_n;
  bool again;   /* some object is there twice */
};

struct seen { void *obj; uint32_t at; };

struct writer {
  mrb_state *mrb;
  uint8_t *p;
  size_t len, cap;
  struct ref *refs;
  uint32_t refs_n;
  size_t refs_cap;
  struct seen *seen;       /* open addressing by address; cap is a power of 2 */
  size_t seen_n, seen_cap;
  struct RClass **classes; /* written so far; each one's path is there once */
  uint32_t classes_n;
  size_t classes_cap;
  mrb_value *moved;
  size_t moved_n, moved_cap;
  bool move, again;
  bool carried; /* in a variable of a socket that moves: see leaves_p */
  bool key;     /* the bytes are to be compared: nothing that eql? does not look at */
  int depth;
  mrb_value keep; /* what was made only to be written; see w_new */
};

#define MAX_DEPTH 2000

/* What this takes is not counted by the GC of the VM, so when there is no more, nobody has collected the garbage yet: on
 * a board that is often enough. Not while a lock is held, for what goes away may take it. */
static void *
take(mrb_state *mrb, void *p, size_t n)
{
#ifdef MRB_GC_STRESS
  mrb_full_gc(mrb); /* does it bear that here? */
#endif
  void *q = ractor_realloc(p, n);
  if (q == NULL) {
    mrb_full_gc(mrb);
    q = ractor_realloc(p, n);
  }
  return q;
}

static void *
grow(mrb_state *mrb, void *p, size_t *cap, size_t need, size_t size)
{
  if (need <= *cap) return p;
  size_t n = *cap ? *cap * 2 : 16;
  while (n < need) n *= 2;
  void *q = take(mrb, p, n * size);
  if (q == NULL) RACTOR_OOM(mrb);
  *cap = n;
  return q;
}

static uint8_t *
w_room(writer *w, size_t n)
{
  w->p = grow(w->mrb, w->p, &w->cap, w->len + n, 1);
  uint8_t *at = w->p + w->len;
  w->len += n;
  return at;
}

mrb_state *w_mrb(writer *w) { return w->mrb; }
void w_u8(writer *w, uint8_t v) { *w_room(w, 1) = v; }

/* Seven bits in each byte, the low ones first, and the top bit when more follow: most numbers here are small, and the
 * classes that a program exports stay in memory in this form. */
static uint8_t *
put_u32(uint8_t *p, uint32_t v)
{
  for (; v > 0x7f; v >>= 7) *p++ = (uint8_t)(v | 0x80);
  *p++ = (uint8_t)v;
  return p;
}

void
w_u32(writer *w, uint32_t v)
{
  uint8_t bytes[5];
  w_bytes(w, bytes, (size_t)(put_u32(bytes, v) - bytes));
}

void w_bytes(writer *w, const void *p, size_t n) { if (n) memcpy(w_room(w, n), p, n); }
void w_cstr(writer *w, const char *s) { w_bytes(w, s, strlen(s) + 1); }

/* The numbers of the symbols that are in the build are the same in every VM; the others go by name. */
void
w_sym(writer *w, mrb_sym s)
{
  bool fixed = s <= mrb_presym_max();
  w_u8(w, fixed);
  if (fixed) {
    w_u32(w, s);
    return;
  }
  mrb_int len;
  const char *name = mrb_sym_name_len(w->mrb, s, &len);
  w_u32(w, (uint32_t)len);
  w_bytes(w, name, (size_t)len);
}

static uint32_t
w_ref(writer *w, struct ref r)
{
  w->refs = grow(w->mrb, w->refs, &w->refs_cap, w->refs_n + 1, sizeof(struct ref));
  w->refs[w->refs_n] = r;
  return w->refs_n++;
}

static struct seen *
seen_slot(struct seen *tab, size_t cap, void *obj)
{
  size_t i = ractor_slot_of(obj, cap);
  while (tab[i].obj != NULL && tab[i].obj != obj) i = (i + 1) & (cap - 1);
  return &tab[i];
}

static struct seen *
seen_at(writer *w, void *obj)
{
  if (w->seen_cap == 0) return NULL;
  struct seen *s = seen_slot(w->seen, w->seen_cap, obj);
  return s->obj ? s : NULL;
}

/* True when obj was written before: a TAG_BACK is written then. Notes that it is written here if not. */
static bool
w_seen(writer *w, void *obj)
{
  if (w->seen_n * 2 >= w->seen_cap) {
    size_t cap = w->seen_cap ? w->seen_cap * 2 : 32;
    struct seen *tab = take(w->mrb, NULL, cap * sizeof(*tab));
    if (tab == NULL) RACTOR_OOM(w->mrb);
    memset(tab, 0, cap * sizeof(*tab));
    for (size_t i = 0; i < w->seen_cap; i++) {
      if (w->seen[i].obj) *seen_slot(tab, cap, w->seen[i].obj) = w->seen[i];
    }
    ractor_free(w->seen);
    w->seen = tab;
    w->seen_cap = cap;
  }
  struct seen *s = seen_slot(w->seen, w->seen_cap, obj);
  if (s->obj != NULL) {
    w->p[s->at] |= TAG_AGAIN;
    w->again = true;
    w_u8(w, TAG_BACK);
    w_u32(w, s->at);
    return true;
  }
  s->obj = obj;
  s->at = (uint32_t)w->len;
  w->seen_n++;
  return false;
}

static void
w_class(writer *w, struct RClass *c)
{
  for (uint32_t i = 0; i < w->classes_n; i++) {
    if (w->classes[i] == c) {
      w_u32(w, i);
      return;
    }
  }
  ractor_class_export(w->mrb, c);
  char *path = ractor_class_path(w->mrb, c);
  w_u32(w, w->classes_n);
  w_cstr(w, path);
  ractor_free(path);
  w->classes = grow(w->mrb, w->classes, &w->classes_cap, w->classes_n + 1, sizeof(struct RClass *));
  w->classes[w->classes_n++] = c;
}

/* The class of an object that isn't of the plain builtin class: 0, or 1 and the class. */
static void
w_class_unless(writer *w, mrb_value v, struct RClass *plain)
{
  struct RClass *c = mrb_obj_class(w->mrb, v);
  w_u8(w, c != plain);
  if (c != plain) w_class(w, c);
}

struct ivars { writer *w; uint32_t n; };

/* "@a", but not what C keeps by a name of its own, like the default of a Hash */
static bool
ivar_name_p(mrb_state *mrb, mrb_sym name)
{
  return mrb_sym_name(mrb, name)[0] == '@';
}

static int
ivar_count(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  (void)v;
  ((struct ivars *)ud)->n += ivar_name_p(mrb, name);
  return 0;
}

static int
ivar_write(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  writer *w = ((struct ivars *)ud)->w;
  if (!ivar_name_p(mrb, name)) return 0;
  w_sym(w, name);
  w_value(w, v);
  return 0;
}

static void
w_ivars(writer *w, mrb_value v)
{
  struct ivars iv = { w, 0 };
  mrb_iv_foreach(w->mrb, v, ivar_count, &iv);
  w_u32(w, iv.n);
  if (iv.n) mrb_iv_foreach(w->mrb, v, ivar_write, &iv);
}

static int
pair_write(mrb_state *mrb, mrb_value k, mrb_value v, void *ud)
{
  (void)mrb;
  w_value((writer *)ud, k);
  w_value((writer *)ud, v);
  return 0;
}

static mrb_noreturn void
refuse(writer *w, mrb_value v)
{
  mrb_state *mrb = w->mrb;
  if (w->move) {
    mrb_raisef(mrb, ractor_error(mrb, "Error"), "can not move a %C object", mrb_obj_class(mrb, v));
  }
  mrb_raisef(mrb, ractor_error(mrb, "Error"), "can not copy %C object.", mrb_obj_class(mrb, v));
}

static int
hidden_ivar(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  (void)v;
  return (*(bool *)ud = !ivar_name_p(mrb, name));
}

/* Whether C code keeps something in the object, under a name without "@": a Method, a Binding. A copy would lack it. */
static bool
made_in_c_p(mrb_state *mrb, mrb_value v)
{
  bool hidden = false;
  mrb_iv_foreach(mrb, v, hidden_ivar, &hidden);
  return hidden;
}

/* Whether v goes away from here with this message. A String in a variable of a socket does not: it goes over as a copy.
 * Each socket from TCPServer#accept has one, the address of the other end, and with MRB_NO_BOXING a String that moves
 * has the whole VM looked through (ractor_moved_from_references): a server did that for each connection. */
static bool
leaves_p(writer *w, mrb_value v)
{
  return w->move && !mrb_frozen_p(mrb_basic_ptr(v)) && !(w->carried && mrb_type(v) == MRB_TT_STRING);
}

/* v is to be left as a Ractor::MovedObject when the message is done. */
static void
w_moves(writer *w, mrb_value v)
{
  w->moved = grow(w->mrb, w->moved, &w->moved_cap, w->moved_n + 1, sizeof(mrb_value));
  w->moved[w->moved_n++] = v;
}

static void
w_string(writer *w, mrb_value v, uint8_t frozen)
{
  struct RString *s = mrb_str_ptr(v);
  ractor_shared *bytes = frozen ? ractor_bytes_of(w->mrb, v) : NULL; /* may find out more for the flags */
  uint32_t flags = s->flags & (w->key ? MRB_STR_ENCODING_MASK : MRB_STR_CODERANGE_MASK | MRB_STR_ENCODING_MASK);
  if (leaves_p(w, v) && ractor_str_handover_p(s)) {
    w_u8(w, T_STR_MOVED);
    w_u32(w, w_ref(w, (struct ref){ .str = s->as.heap.ptr, .len = s->as.heap.len, .capa = s->as.heap.aux.capa }));
  }
  else if (bytes) {
    ractor_shared_retain(bytes);
    w_u8(w, T_STR_SHARED | frozen);
    w_u32(w, w_ref(w, (struct ref){ .shared = bytes }));
  }
  else {
    w_u8(w, T_STR | frozen);
    w_u32(w, (uint32_t)RSTRING_LEN(v));
    w_bytes(w, RSTRING_PTR(v), (size_t)RSTRING_LEN(v));
  }
  w_u32(w, flags);
  w_class_unless(w, v, w->mrb->string_class);
}

static void
w_object(writer *w, mrb_value v)
{
  mrb_state *mrb = w->mrb;
  uint8_t frozen = mrb_frozen_p(mrb_basic_ptr(v)) && !w->key ? TAG_FROZEN : 0;

  ractor_shared *shared = ractor_shared_ptr(v);
  if (shared) {
    ractor_shared_retain(shared);
    w_u8(w, w->key ? T_SHARED_KEY : T_SHARED);
    w_u32(w, w_ref(w, (struct ref){ .shared = shared }));
    if (w->key) w_bytes(w, &shared, sizeof(shared)); /* the number of the reference says nothing */
    return;
  }
  uint64_t at;
  if ((shared = ractor_table_ptr(v, &at))) {
    ractor_shared_retain(shared);
    w_u8(w, T_TABLE);
    w_u32(w, w_ref(w, (struct ref){ .shared = shared }));
    w_bytes(w, &shared, sizeof(shared)); /* for a key: the number of the reference says nothing */
    w_bytes(w, &at, sizeof(at));
    return;
  }
  if (w_seen(w, mrb_ptr(v))) return;
  if (leaves_p(w, v) && mrb_type(v) != MRB_TT_CDATA) w_moves(w, v);

  switch (mrb_type(v)) {
  case MRB_TT_STRING:
    w_string(w, v, frozen);
    return;
  case MRB_TT_ARRAY:
  case MRB_TT_STRUCT:
    w_u8(w, (mrb_array_p(v) ? T_ARY : T_STRUCT) | frozen);
    w_class_unless(w, v, mrb->array_class);
    w_u32(w, (uint32_t)RARRAY_LEN(v));
    for (mrb_int i = 0; i < RARRAY_LEN(v); i++) w_value(w, RARRAY_PTR(v)[i]);
    return;
  case MRB_TT_HASH:
    if (MRB_RHASH_PROCDEFAULT_P(v)) refuse(w, v);
    w_u8(w, T_HASH | frozen);
    w_class_unless(w, v, mrb->hash_class);
    w_u8(w, (MRB_RHASH_DEFAULT_P(v) ? 1 : 0) | (RHASH(v)->flags & MRB_HASH_COMPARE_BY_IDENTITY ? 2 : 0));
    if (MRB_RHASH_DEFAULT_P(v)) w_value(w, RHASH_IFNONE(v));
    w_u32(w, (uint32_t)mrb_hash_size(mrb, v));
    mrb_hash_foreach(mrb, mrb_hash_ptr(v), pair_write, w);
    return;
  case MRB_TT_RANGE: {
    struct RRange *r = mrb_range_ptr(mrb, v);
    w_u8(w, T_RANGE | frozen);
    w_u8(w, RANGE_EXCL(r));
    w_value(w, RANGE_BEG(r));
    w_value(w, RANGE_END(r));
    return;
  }
  case MRB_TT_OBJECT:
    if (made_in_c_p(mrb, v)) refuse(w, v);
    w_u8(w, T_OBJECT | frozen);
    w_class(w, mrb_obj_class(mrb, v));
    w_ivars(w, v);
    return;
  case MRB_TT_EXCEPTION: {
    struct RException *e = mrb_exc_ptr(v);
    w_u8(w, T_EXC | frozen);
    w_class(w, mrb_obj_class(mrb, v));
    w_value(w, e->mesg ? mrb_obj_value(e->mesg) : mrb_nil_value());
    w_new(w, mrb_exc_backtrace(mrb, v));
    w_value(w, mrb_iv_get(mrb, v, MRB_SYM(cause)));
    w_ivars(w, v);
    return;
  }
  case MRB_TT_CLASS:
  case MRB_TT_MODULE:
    w_u8(w, T_CLASS);
    w_class(w, mrb_class_ptr(v));
    return;
  case MRB_TT_PROC:
    if (!ractor_shareable_proc_p(mrb, v)) refuse(w, v);
    w_u8(w, T_PROC | frozen);
    ractor_code_write(w, mrb_proc_ptr(v), mrb_undef_value());
    return;
  case MRB_TT_BIGINT:
    w_u8(w, T_BIGINT);
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(to_s), 1, mrb_int_value(mrb, 16)));
    return;
  case MRB_TT_RATIONAL:
    w_u8(w, T_RATIONAL);
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(numerator), 0));
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(denominator), 0));
    return;
  case MRB_TT_COMPLEX:
    w_u8(w, T_COMPLEX);
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(real), 0));
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(imaginary), 0));
    return;
  case MRB_TT_CDATA: {
    const ractor_movable *kind = w->move ? ractor_movable_of(v) : NULL;
    if (kind) {
      if (frozen) refuse(w, v);
      w_u8(w, T_MOVED_DATA);
      uint32_t at = w_ref(w, (struct ref){ .kind = kind });
      w->refs[at].parcel = kind->pack(mrb, v);
      w_u32(w, at);
      w_class(w, mrb_obj_class(mrb, v));
      bool carried = w->carried;
      w->carried = true;
      w_ivars(w, v);
      w->carried = carried;
      w_moves(w, v);
      return;
    }
    if (mrb_const_defined_at(mrb, mrb_obj_value(mrb->object_class), MRB_SYM(Time)) &&
        mrb_obj_class(mrb, v) == mrb_class_get_id(mrb, MRB_SYM(Time))) {
      w_u8(w, T_TIME | frozen);
      w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(to_i), 0));
      w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(usec), 0));
      w_new(w, mrb_funcall_id(mrb, v, MRB_SYM_Q(utc), 0));
      return;
    }
    refuse(w, v);
  }
  case MRB_TT_SET:
    w_u8(w, T_SET | frozen);
    w_new(w, mrb_funcall_id(mrb, v, MRB_SYM(to_a), 0));
    return;
  default:
    refuse(w, v);
  }
}

void
w_value(writer *w, mrb_value v)
{
  switch (mrb_type(v)) {
  case MRB_TT_FALSE:
    w_u8(w, mrb_nil_p(v) ? T_NIL : T_FALSE);
    return;
  case MRB_TT_TRUE:
    w_u8(w, T_TRUE);
    return;
  case MRB_TT_INTEGER: {
    mrb_int i = mrb_integer(v);
    w_u8(w, T_INT);
    w_bytes(w, &i, sizeof(i));
    return;
  }
  case MRB_TT_FLOAT: {
    mrb_float f = mrb_float(v);
    w_u8(w, T_FLOAT);
    w_bytes(w, &f, sizeof(f));
    return;
  }
  case MRB_TT_SYMBOL:
    w_u8(w, T_SYM);
    w_sym(w, mrb_symbol(v));
    return;
  case MRB_TT_CPTR:
  case MRB_TT_UNDEF:
    refuse(w, v);
  default: {
    mrb_state *mrb = w->mrb;
    if (++w->depth > MAX_DEPTH) mrb_raise(mrb, E_ARGUMENT_ERROR, "the object is nested too deep to be sent");
    int ai = mrb_gc_arena_save(w->mrb);
    struct ivars iv = { w, 0 };
    if (mrb_type(v) == MRB_TT_STRING || mrb_type(v) == MRB_TT_ARRAY || mrb_type(v) == MRB_TT_HASH) {
      if (!w->key && seen_at(w, mrb_ptr(v)) == NULL) mrb_iv_foreach(mrb, v, ivar_count, &iv);
    }
    if (iv.n > 0) w_u8(w, T_IVARS);
    w_object(w, v);
    if (iv.n > 0) {
      w_u32(w, iv.n);
      mrb_iv_foreach(mrb, v, ivar_write, &iv);
    }
    mrb_gc_arena_restore(w->mrb, ai);
    w->depth--;
  }
  }
}

/* For an object made only to be written. Objects are known by their address, so it has to live until
   the message is done: the GC would give the address to another one. */
void
w_new(writer *w, mrb_value v)
{
  mrb_ary_push(w->mrb, w->keep, v);
  w_value(w, v);
}

struct build { writer *w; void (*body)(writer *, void *); void *ud; };

static mrb_value
build_body(mrb_state *mrb, void *ud)
{
  struct build *b = ud;
  b->w->keep = mrb_ary_new(mrb);
  b->body(b->w, b->ud);
  return mrb_nil_value();
}

static void
refs_free(struct ref *refs, uint32_t n, bool owns)
{
  for (uint32_t i = 0; i < n; i++) {
    if (refs[i].shared) ractor_shared_release(refs[i].shared);
    if (refs[i].str && owns) mrb_basic_alloc_func(refs[i].str, 0);
    if (refs[i].parcel) refs[i].kind->drop(refs[i].parcel, owns);
  }
  ractor_free(refs);
}

static ractor_message *
build(mrb_state *mrb, bool move, bool key, void (*body)(writer *, void *), void *ud)
{
  writer w = { .mrb = mrb, .move = move, .key = key };
  struct build b = { &w, body, ud };
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, build_body, &b, &error);
  ractor_free(w.seen);
  ractor_free(w.classes);
  ractor_message *m = error ? NULL : take(mrb, NULL, sizeof(*m));
  if (m == NULL) {
    /* what was to move still belongs to its VM */
    refs_free(w.refs, w.refs_n, false);
    ractor_free(w.moved);
    ractor_free(w.p);
    if (error) mrb_exc_raise(mrb, v);
    RACTOR_OOM(mrb);
  }
  *m = (ractor_message){ w.p, w.len, w.refs, w.refs_n, w.again };
  bool looks = false; /* whether a reference that is left would be taken for an empty object */
  for (size_t i = 0; i < w.moved_n; i++) {
    ractor_mark_moved(mrb, w.moved[i]);
    looks = looks || ractor_moved_looks_empty_p(w.moved[i]);
  }
  if (looks) ractor_moved_from_references(mrb);
  ractor_free(w.moved);
  return m;
}

/* Gives back the room that is left at its end: for a message that stays. */
void
ractor_message_fit(ractor_message *m)
{
  uint8_t *p = m->len > 0 ? ractor_realloc(m->data, m->len) : NULL;
  if (p) m->data = p;
}

size_t ractor_message_bytes(const ractor_message *m) { return m->len; }
uint8_t ractor_message_first(const ractor_message *m) { return m->data[0]; }

ractor_message *
ractor_message_build(mrb_state *mrb, bool move, void (*body)(writer *, void *), void *ud)
{
  return build(mrb, move, false, body, ud);
}

static void
value_body(writer *w, void *ud)
{
  w_value(w, *(mrb_value *)ud);
}

/* v may be the result of a block, which only the caller's C code knows */
static ractor_message *
build_value(mrb_state *mrb, mrb_value v, bool move, bool key)
{
  int ai = mrb_gc_arena_save(mrb);
  mrb_gc_protect(mrb, v);
  ractor_message *m = build(mrb, move, key, value_body, &v);
  mrb_gc_arena_restore(mrb, ai);
  return m;
}

ractor_message *
ractor_message_new(mrb_state *mrb, mrb_value v, bool move)
{
  return build_value(mrb, v, move, false);
}

ractor_message *
ractor_message_new_key(mrb_state *mrb, mrb_value v)
{
  return build_value(mrb, v, false, true);
}

bool
ractor_message_eql(const ractor_message *a, const ractor_message *b)
{
  return a->len == b->len && memcmp(a->data, b->data, a->len) == 0;
}

bool
ractor_message_same(const ractor_message *a, const ractor_message *b)
{
  if (a->refs_n != b->refs_n || !ractor_message_eql(a, b)) return false;
  for (uint32_t i = 0; i < a->refs_n; i++) {
    if (a->refs[i].shared != b->refs[i].shared || a->refs[i].str || b->refs[i].str) return false;
  }
  return true;
}

uint32_t
ractor_message_hash(const ractor_message *m)
{
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < m->len; i++) h = (h ^ m->data[i]) * 16777619u;
  return h;
}

void
ractor_message_free(ractor_message *m)
{
  if (m == NULL) return;
  refs_free(m->refs, m->refs_n, true);
  ractor_free(m->data);
  ractor_free(m);
}

/* ---- reading ---- */

struct reader {
  mrb_state *mrb;
  ractor_message *m;
  size_t at;
  struct RClass **classes;
  uint32_t classes_n;
  size_t classes_cap;
  uint32_t *again_at;     /* the places of the objects that come again, */
  size_t again_n, again_cap;
  mrb_value again;        /* and the objects */
  mrb_value scopes;       /* see r_scopes */
};

mrb_state *r_mrb(reader *r) { return r->mrb; }

/* The scopes around the methods of the class that is being read (code.c): an Array, or nil. */
mrb_value *r_scopes(reader *r) { return &r->scopes; }

const uint8_t *
r_bytes(reader *r, size_t n)
{
  const uint8_t *p = r->m->data + r->at;
  r->at += n;
  return p;
}

uint8_t r_u8(reader *r) { return *r_bytes(r, 1); }

uint32_t
r_u32(reader *r)
{
  uint32_t v = 0;
  uint8_t b;
  int shift = 0;
  do {
    b = *r_bytes(r, 1);
    v |= (uint32_t)(b & 0x7f) << shift;
    shift += 7;
  } while (b & 0x80);
  return v;
}

const char *
r_cstr(reader *r)
{
  const char *s = (const char *)r->m->data + r->at;
  r->at += strlen(s) + 1;
  return s;
}

mrb_sym
r_sym(reader *r)
{
  if (r_u8(r)) return r_u32(r);
  uint32_t len = r_u32(r);
  return mrb_intern(r->mrb, (const char *)r_bytes(r, len), len);
}

static struct RClass *
r_class(reader *r)
{
  uint32_t i = r_u32(r);
  if (i < r->classes_n) return r->classes[i];
  struct RClass *c = ractor_class_find(r->mrb, r_cstr(r));
  r->classes = grow(r->mrb, r->classes, &r->classes_cap, r->classes_n + 1, sizeof(struct RClass *));
  return r->classes[r->classes_n++] = c;
}

static struct RClass *
r_class_or(reader *r, struct RClass *plain)
{
  return r_u8(r) ? r_class(r) : plain;
}

static mrb_value
r_again(reader *r, uint32_t at, uint8_t tag, mrb_value v)
{
  if (tag & TAG_AGAIN) {
    r->again_at = grow(r->mrb, r->again_at, &r->again_cap, r->again_n + 1, sizeof(uint32_t));
    r->again_at[r->again_n++] = at;
    mrb_ary_push(r->mrb, r->again, v);
  }
  return v;
}

static void
r_ivars(reader *r, mrb_value v)
{
  for (uint32_t n = r_u32(r); n > 0; n--) {
    mrb_sym name = r_sym(r);
    int ai = mrb_gc_arena_save(r->mrb);
    mrb_iv_set(r->mrb, v, name, r_value(r));
    mrb_gc_arena_restore(r->mrb, ai);
  }
}

static mrb_value
r_string(reader *r, uint8_t tag)
{
  mrb_state *mrb = r->mrb;
  mrb_value v;
  if ((tag & TAG_MASK) == T_STR_MOVED) {
    struct ref *ref = &r->m->refs[r_u32(r)];
    v = mrb_str_new(mrb, NULL, 0);
    struct RString *s = mrb_str_ptr(v);
    s->flags &= ~(MRB_STR_TYPE_MASK | MRB_STR_EMBED_LEN_MASK);
    s->as.heap.ptr = ref->str;
    s->as.heap.len = (mrb_ssize)ref->len;
    s->as.heap.aux.capa = (mrb_ssize)ref->capa;
    ref->str = NULL;
  }
  else if ((tag & TAG_MASK) == T_STR_SHARED) {
    v = ractor_bytes_string(mrb, r->m->refs[r_u32(r)].shared);
  }
  else {
    uint32_t len = r_u32(r);
    v = mrb_str_new(mrb, (const char *)r_bytes(r, len), len);
  }
  struct RString *s = mrb_str_ptr(v);
  s->flags = (s->flags & ~(MRB_STR_CODERANGE_MASK | MRB_STR_ENCODING_MASK)) | r_u32(r);
  s->c = r_class_or(r, mrb->string_class);
  return v;
}

mrb_value
r_value(reader *r)
{
  mrb_state *mrb = r->mrb;
  uint32_t at = (uint32_t)r->at;
  uint8_t tag = r_u8(r);
  mrb_value v;

  switch (tag & TAG_MASK) {
  case T_NIL: return mrb_nil_value();
  case T_FALSE: return mrb_false_value();
  case T_TRUE: return mrb_true_value();
  case T_INT: {
    mrb_int i;
    memcpy(&i, r_bytes(r, sizeof(i)), sizeof(i));
    return mrb_int_value(mrb, i);
  }
  case T_FLOAT: {
    mrb_float f;
    memcpy(&f, r_bytes(r, sizeof(f)), sizeof(f));
    return mrb_float_value(mrb, f);
  }
  case T_SYM: return mrb_symbol_value(r_sym(r));
  case T_CLASS: return r_again(r, at, tag, mrb_obj_value(r_class(r)));
  case T_SHARED:
  case T_SHARED_KEY: {
    ractor_shared *s = r->m->refs[r_u32(r)].shared;
    if ((tag & TAG_MASK) == T_SHARED_KEY) r_bytes(r, sizeof(s));
    ractor_shared_retain(s);
    return ractor_shared_wrap(mrb, s);
  }
  case TAG_BACK: {
    uint32_t first = r_u32(r);
    for (size_t i = 0; i < r->again_n; i++) {
      if (r->again_at[i] == first) return RARRAY_PTR(r->again)[i];
    }
    mrb_raise(mrb, E_RUNTIME_ERROR, "broken message");
  }
  case T_TABLE: {
    ractor_shared *t = r->m->refs[r_u32(r)].shared;
    uint64_t part;
    r_bytes(r, sizeof(t));
    memcpy(&part, r_bytes(r, sizeof(part)), sizeof(part));
    return ractor_table_view(mrb, t, part);
  }
  case T_STR:
  case T_STR_SHARED:
  case T_STR_MOVED:
    v = r_again(r, at, tag, r_string(r, tag));
    break;
  case T_ARY:
  case T_STRUCT: {
    struct RClass *c = r_class_or(r, mrb->array_class);
    uint32_t n = r_u32(r);
    if ((tag & TAG_MASK) == T_ARY) {
      v = mrb_ary_new_capa(mrb, n);
      mrb_ary_ptr(v)->c = c;
    }
    else {
      v = mrb_obj_value(mrb_obj_alloc(mrb, MRB_TT_STRUCT, c));
    }
    r_again(r, at, tag, v);
    int ai = mrb_gc_arena_save(mrb);
    for (uint32_t i = 0; i < n; i++) {
      mrb_ary_push(mrb, v, r_value(r));
      mrb_gc_arena_restore(mrb, ai);
    }
    break;
  }
  case T_HASH: {
    struct RClass *c = r_class_or(r, mrb->hash_class);
    v = mrb_hash_new(mrb);
    mrb_hash_ptr(v)->c = c;
    r_again(r, at, tag, v);
    int ai = mrb_gc_arena_save(mrb);
    uint8_t kind = r_u8(r);
    if (kind & 1) {
      mrb_iv_set(mrb, v, MRB_SYM(ifnone), r_value(r));
      RHASH(v)->flags |= MRB_HASH_DEFAULT;
    }
    if (kind & 2) mrb_funcall_id(mrb, v, MRB_SYM(compare_by_identity), 0);
    for (uint32_t n = r_u32(r); n > 0; n--) {
      mrb_value key = r_value(r);
      mrb_hash_set(mrb, v, key, r_value(r));
      mrb_gc_arena_restore(mrb, ai);
    }
    break;
  }
  case T_RANGE: {
    bool excl = r_u8(r);
    mrb_value beg = r_value(r);
    v = r_again(r, at, tag, mrb_range_new(mrb, beg, r_value(r), excl));
    break;
  }
  case T_OBJECT:
    v = r_again(r, at, tag, mrb_obj_value(mrb_obj_alloc(mrb, MRB_TT_OBJECT, r_class(r))));
    r_ivars(r, v);
    break;
  case T_MOVED_DATA: {
    struct ref *ref = &r->m->refs[r_u32(r)];
    v = r_again(r, at, tag, mrb_obj_value(mrb_data_object_alloc(mrb, r_class(r), NULL, NULL)));
    void *parcel = ref->parcel;
    if (parcel == NULL) mrb_raise(mrb, E_RUNTIME_ERROR, "it was received already");
    ref->parcel = NULL;
    ref->kind->unpack(mrb, v, parcel);
    r_ivars(r, v);
    break;
  }
  case T_EXC: {
    struct RClass *c = r_class(r);
    v = r_again(r, at, tag, mrb_obj_value(mrb_obj_alloc(mrb, MRB_TT_EXCEPTION, c)));
    mrb_value mesg = r_value(r);
    if (!mrb_nil_p(mesg)) {
      mrb_exc_ptr(v)->mesg = mrb_basic_ptr(mesg);
      mrb_field_write_barrier(mrb, mrb_basic_ptr(v), mrb_basic_ptr(mesg));
    }
    mrb_value backtrace = r_value(r);
    if (mrb_array_p(backtrace)) mrb_funcall_id(mrb, v, MRB_SYM(set_backtrace), 1, backtrace);
    mrb_value cause = r_value(r);
    if (!mrb_nil_p(cause)) mrb_iv_set(mrb, v, MRB_SYM(cause), cause);
    r_ivars(r, v);
    break;
  }
  case T_PROC:
    v = r_again(r, at, tag, ractor_code_read(r));
    ractor_shareable_proc_mark(mrb, v); /* only such a one is sent: it can go on */
    break;
  case T_BIGINT:
    return r_again(r, at, tag, mrb_funcall_id(mrb, r_value(r), MRB_SYM(to_i), 1, mrb_int_value(mrb, 16)));
  case T_RATIONAL:
  case T_COMPLEX: {
    mrb_sym make = (tag & TAG_MASK) == T_RATIONAL ? MRB_SYM(Rational) : MRB_SYM(Complex);
    mrb_value a = r_value(r);
    mrb_value b = r_value(r);
    return r_again(r, at, tag, mrb_funcall_id(mrb, mrb_top_self(mrb), make, 2, a, b));
  }
  case T_IVARS: {
    v = r_value(r);
    bool closed = mrb_basic_ptr(v)->frozen;
    mrb_basic_ptr(v)->frozen = 0;
    r_ivars(r, v);
    mrb_basic_ptr(v)->frozen = closed;
    return v;
  }
  case T_TIME: {
    mrb_value when[2];
    when[0] = r_value(r);
    when[1] = r_value(r);
    v = mrb_funcall_argv(mrb, mrb_obj_value(mrb_class_get_id(mrb, MRB_SYM(Time))), MRB_SYM(at), 2, when);
    if (mrb_test(r_value(r))) mrb_funcall_id(mrb, v, MRB_SYM(utc), 0);
    r_again(r, at, tag, v);
    break;
  }
  case T_SET:
    v = mrb_funcall_id(mrb, mrb_obj_value(mrb_class_get(mrb, "Set")), MRB_SYM(new), 1, r_value(r));
    r_again(r, at, tag, v);
    break;
  default:
    mrb_raise(mrb, E_RUNTIME_ERROR, "broken message");
  }
  if (tag & TAG_FROZEN) mrb_basic_ptr(v)->frozen = 1;
  return v;
}

struct load { reader r; mrb_value (*body)(reader *, void *); void *ud; };

static mrb_value
load_body(mrb_state *mrb, void *ud)
{
  struct load *l = ud;
  if (l->r.m->again) l->r.again = mrb_ary_new(mrb);
  return l->body(&l->r, l->ud);
}

mrb_value
ractor_message_read(mrb_state *mrb, ractor_message *m, mrb_value (*body)(reader *, void *), void *ud)
{
  struct load l = { { .mrb = mrb, .m = m, .again = mrb_nil_value(), .scopes = mrb_nil_value() }, body, ud };
  mrb_bool error = FALSE;
  int ai = mrb_gc_arena_save(mrb);
  bool room = ractor_room_take(mrb, m->len);
  mrb_value v = mrb_protect_error(mrb, load_body, &l, &error);
  if (room) ractor_room_give();
  mrb_gc_arena_restore(mrb, ai);
  mrb_gc_protect(mrb, v);
  ractor_free(l.r.classes);
  ractor_free(l.r.again_at);
  if (error) mrb_exc_raise(mrb, v);
  return v;
}

static mrb_value
value_read(reader *r, void *ud)
{
  (void)ud;
  return r_value(r);
}

mrb_value
ractor_message_load(mrb_state *mrb, ractor_message *m)
{
  return ractor_message_read(mrb, m, value_read, NULL);
}

static mrb_value
take_body(mrb_state *mrb, void *ud)
{
  return ractor_message_load(mrb, ud);
}

mrb_value
ractor_message_take(mrb_state *mrb, ractor_message *m)
{
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, take_body, m, &error);
  ractor_message_free(m);
  if (error) mrb_exc_raise(mrb, v);
  return v;
}

ractor_message *
ractor_message_pair(ractor_shared *s, mrb_sym name)
{
  uint8_t bytes[17] = { T_ARY, 0 }, *p = put_u32(bytes + 2, 2);
  *p++ = T_SHARED;
  p = put_u32(p, 0);
  *p++ = T_SYM;
  *p++ = 1;
  p = put_u32(p, name);
  ractor_message *m = ractor_malloc(sizeof(*m));
  uint8_t *data = ractor_malloc(sizeof(bytes));
  struct ref *refs = ractor_malloc(sizeof(*refs));
  if (m == NULL || data == NULL || refs == NULL) {
    ractor_free(m);
    ractor_free(data);
    ractor_free(refs);
    return NULL;
  }
  memcpy(data, bytes, sizeof(bytes));
  ractor_shared_retain(s);
  *refs = (struct ref){ .shared = s };
  *m = (ractor_message){ data, (size_t)(p - bytes), refs, 1, false };
  return m;
}

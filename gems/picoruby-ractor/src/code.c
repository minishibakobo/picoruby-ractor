/* Ruby code and classes between VMs.
 *
 * In CRuby every Ractor sees the same classes. Here each VM has its own, so a class goes over the first
 * time another Ractor needs it: its Ruby methods as bytecode, its constants and its class instance
 * variables as values. What a VM has given away is in `exports`, which any VM reads.
 *
 * The bytecode of a block says which constants and methods it can reach, so they are exported when the
 * block is: nothing of the first VM is asked for later, while it runs. */
#include "internal.h"
#include <mruby/dump.h>
#include <mruby/opcode.h>
#include <mruby/range.h>

/* ---- what has been exported ---- */

/* One export: a class ("App::Point"), another constant ("LIMIT"), or a method added to a builtin class
 * ("Object#fib"). */
struct export { int refs; ractor_message *m; uintptr_t version; };

/* ---- classes with methods in C that may go over (ractor.h) ---- */

#define C_CLASSES_MAX 16
static struct { const ractor_c_class *c; uint32_t stamp; } c_classes[C_CLASSES_MAX]; /* the main VM's thread writes */
static int c_classes_n;

void
ractor_c_classes_add(const ractor_c_class *list, int n)
{
  for (int i = 0; i < n && c_classes_n < C_CLASSES_MAX; i++) {
    c_classes[c_classes_n].stamp = 0;
    c_classes[c_classes_n++].c = &list[i];
  }
}

static int
c_class_at(const char *path)
{
  for (int i = 0; i < c_classes_n; i++) {
    if (strcmp(c_classes[i].c->path, path) == 0) return i;
  }
  return -1;
}

static bool
listed_p(const char *names, const char *name)
{
  size_t n = strlen(name);
  for (const char *p = names; p && (p = strstr(p, name)); p += n) {
    if ((p == names || p[-1] == ' ') && (p[n] == ' ' || p[n] == '\0')) return true;
  }
  return false;
}

static uintptr_t exports_version;  /* goes up when one is replaced by another */

static ractor_mutex exports_mutex = RACTOR_MUTEX_INITIALIZER;
static strmap exports;

static void
export_release(struct export *x)
{
  if (x == NULL || __atomic_sub_fetch(&x->refs, 1, __ATOMIC_ACQ_REL) != 0) return;
  ractor_message_free(x->m);
  ractor_free(x);
}

static struct export *
export_get(const char *key)
{
  ractor_mutex_lock(&exports_mutex);
  struct strmap_entry *e = strmap_find(&exports, key);
  struct export *x = e ? e->val : NULL;
  if (x) __atomic_add_fetch(&x->refs, 1, __ATOMIC_RELAXED);
  ractor_mutex_unlock(&exports_mutex);
  return x;
}

static void
export_put(mrb_state *mrb, const char *key, ractor_message *m)
{
  struct export *x = ractor_malloc(sizeof(*x)), *old = NULL;
  if (x) {
    ractor_mutex_lock(&exports_mutex);
    struct strmap_entry *e = strmap_put(&exports, key);
    ractor_message_fit(m);
    *x = (struct export){ 1, m, exports_version };
    if (e) {
      old = e->val;
      if (old && ractor_message_same(old->m, m)) {
        old = x; /* there is nothing new in it */
      }
      else {
        if (old) x->version = __atomic_add_fetch(&exports_version, 1, __ATOMIC_ACQ_REL);
        e->val = x;
      }
    }
    ractor_mutex_unlock(&exports_mutex);
    if (e) {
      export_release(old);
      return;
    }
    ractor_free(x);
  }
  ractor_message_free(m);
  RACTOR_OOM(mrb);
}

/* Whether key is still to be exported in this round. A round begins with each Ractor.new and each
 * shareable proc of the main Ractor, so that they see its classes as they are then. */
static bool
export_due(mrb_state *mrb, const char *key)
{
  ractor_vm *vm = ractor_vm_now;
  if (strmap_find(&vm->exported, key)) return false;
  if (!vm->main) {
    struct export *x = export_get(key);
    if (x) {
      export_release(x);
      return false;
    }
  }
  if (strmap_put(&vm->exported, key) == NULL) RACTOR_OOM(mrb);
  return true;
}

void
ractor_export_begin(void)
{
  strmap_clear(&ractor_vm_now->exported, NULL);
  ractor_vm_now->in_round = true;
  ractor_vm_now->looked = false;
}

/* ---- names ---- */

/* "A::B::C": the place of the last "::", or NULL. */
static const char *
last_sep(const char *path)
{
  const char *at = NULL;
  for (const char *p = path; (p = strstr(p, "::")); p += 2) at = p;
  return at;
}

/* A class without a name, Class.new or Struct.new(:a), goes by a number: "\1" "12". It stays for as long as
 * the VM does, so that the number finds it. */
static void
nameless_put(mrb_state *mrb, const char *key, struct RClass *c)
{
  mrb_gc_register(mrb, mrb_obj_value(c));
  mrb_obj_iv_set_force(mrb, (struct RObject *)c, MRB_SYM(__ractor_number), mrb_str_new_cstr(mrb, key));
  struct strmap_entry *e = strmap_put(&ractor_vm_now->nameless, key);
  if (e == NULL) RACTOR_OOM(mrb);
  e->val = c;
}

static mrb_value
path_value(mrb_state *mrb, struct RClass *c)
{
  static uint32_t last;
  mrb_value v = mrb_class_path(mrb, c);
  if (mrb_string_p(v) && RSTRING_LEN(v) > 0 && RSTRING_PTR(v)[0] != '#') return v; /* "#<Class:0x...>" */
  v = mrb_iv_get(mrb, mrb_obj_value(c), MRB_SYM(__ractor_number));
  if (!mrb_nil_p(v)) return v;
  char key[16];
  key[0] = '\1';
  char *p = key + sizeof(key);
  *--p = '\0';
  for (uint32_t n = __atomic_add_fetch(&last, 1, __ATOMIC_RELAXED); n > 0; n /= 10) *--p = (char)('0' + n % 10);
  memmove(key + 1, p, strlen(p) + 1);
  nameless_put(mrb, key, c);
  return mrb_str_new_cstr(mrb, key);
}

char *
ractor_class_path(mrb_state *mrb, struct RClass *c)
{
  mrb_value v = path_value(mrb, c);
  size_t n = (size_t)RSTRING_LEN(v);
  char *s = ractor_malloc(n + 1);
  if (s == NULL) RACTOR_OOM(mrb);
  memcpy(s, RSTRING_PTR(v), n);
  s[n] = '\0';
  return s;
}

/* A String of the VM, so that nothing leaks when something raises. */
static const char *
join(mrb_state *mrb, const char *a, const char *sep, const char *b)
{
  mrb_value s = mrb_str_new_cstr(mrb, a);
  mrb_str_cat_cstr(mrb, s, sep);
  mrb_str_cat_cstr(mrb, s, b);
  return RSTRING_CSTR(mrb, s);
}

static const char *
path_of(mrb_state *mrb, struct RClass *c)
{
  mrb_value s = mrb_str_dup(mrb, path_value(mrb, c));
  return RSTRING_CSTR(mrb, s);
}

/* The name of a symbol, to keep: mrb_sym_name uses one buffer for the short ones. */
static const char *
name_of(mrb_state *mrb, mrb_sym name)
{
  mrb_value s = mrb_str_dup(mrb, mrb_sym_str(mrb, name));
  return RSTRING_CSTR(mrb, s);
}

/* The class or module that c stands for: the one that a singleton class belongs to, or whose place among the ancestors
 * of a class c is, as for the code in a method of an included module; c itself otherwise. */
static struct RClass *
attached(mrb_state *mrb, struct RClass *c)
{
  if (c && c->tt == MRB_TT_ICLASS) c = c->c;
  while (c && c->tt == MRB_TT_SCLASS) {
    mrb_value a = mrb_iv_get(mrb, mrb_obj_value(c), MRB_SYM(__attached__));
    if (mrb_type(a) != MRB_TT_CLASS && mrb_type(a) != MRB_TT_MODULE && mrb_type(a) != MRB_TT_SCLASS) return NULL;
    c = mrb_class_ptr(a);
  }
  return c;
}

/* ---- reading bytecode ---- */

enum operands { K_Z, K_B, K_BB, K_BBB, K_BS, K_BSS, K_S, K_W };
static const uint8_t operands_of[] = {
#define OPCODE(name, kind) K_##kind,
#include <mruby/ops.h>
#undef OPCODE
};

struct insn { uint8_t op; uint32_t a, b, c; };

static uint32_t
operand(const mrb_code **pc, int bytes)
{
  uint32_t v = 0;
  while (bytes--) v = v << 8 | *(*pc)++;
  return v;
}

static const mrb_code *
decode(const mrb_code *pc, struct insn *i)
{
  int ext = 0;
  *i = (struct insn){ *pc++, 0, 0, 0 };
  if (i->op == OP_EXT1 || i->op == OP_EXT2 || i->op == OP_EXT3) {
    ext = i->op == OP_EXT1 ? 1 : i->op == OP_EXT2 ? 2 : 3;
    i->op = *pc++;
  }
  int a = ext & 1 ? 2 : 1, b = ext & 2 ? 2 : 1;
  switch (operands_of[i->op]) {
  case K_Z: break;
  case K_B: i->a = operand(&pc, a); break;
  case K_BB: i->a = operand(&pc, a); i->b = operand(&pc, b); break;
  case K_BBB: i->a = operand(&pc, a); i->b = operand(&pc, b); i->c = operand(&pc, 1); break;
  case K_BS: i->a = operand(&pc, a); i->b = operand(&pc, 2); break;
  case K_BSS: i->a = operand(&pc, a); i->b = operand(&pc, 2); i->c = operand(&pc, 2); break;
  case K_S: i->a = operand(&pc, 2); break;
  case K_W: i->a = operand(&pc, 3); break;
  }
  return pc;
}

/* What a piece of code reaches outside itself. */
struct reach {
  mrb_state *mrb;
  const struct RProc *proc;
  struct RClass *self;                       /* the class whose singleton method it is */
  struct { uint32_t level, reg; } vars[32];  /* outer variables it reads */
  int vars_n;
  strmap patches;                            /* methods added to builtin classes */
  strmap unshareable;                        /* "@a", "@@b": variables of classes it names but may not read */
  mrb_value problem;                         /* an exception, when it cannot leave its VM */
  mrb_value keep;                            /* holds it, for the GC does not see this struct */
};

#define NO_OUTSIDE 100000

static void export_const(mrb_state *mrb, struct RClass *owner, mrb_sym name, mrb_value v);
static void export_patch(struct reach *s, mrb_sym name);
static void patch_export(mrb_state *mrb, const char *key, struct RClass *c, mrb_sym name, mrb_method_t m);
static mrb_value install(mrb_state *mrb, const char *key);
static bool later_p(mrb_state *mrb, struct RClass *c, mrb_sym name);
static bool install_later(mrb_state *mrb, struct RClass *c, const char *key);
/* a constant whose message is at least so long waits until it is read; a smaller one costs less than the mark for it */
#define LATER_MIN 1024
#define LATER "ractor:"
static void export_again(mrb_state *mrb, const char *key, size_t len);

static void
problem(struct reach *s, struct RClass *c, mrb_value mesg)
{
  if (!mrb_nil_p(s->problem)) return;
  s->problem = mrb_exc_new_str(s->mrb, c, mesg);
  mrb_ary_push(s->mrb, s->keep, s->problem);
}

static mrb_value
var_name(struct reach *s, uint32_t level, uint32_t reg)
{
  const struct RProc *p = s->proc->upper;
  while (level-- && p) p = p->upper;
  if (p && !MRB_PROC_CFUNC_P(p) && p->body.irep->lv && reg >= 1 && reg < p->body.irep->nlocals) {
    mrb_sym name = p->body.irep->lv[reg - 1];
    if (name) return mrb_sym_str(s->mrb, name);
  }
  return mrb_str_new_lit(s->mrb, "?");
}

/* How often the code writes the register of a local variable, the setting of an argument aside. */
static int
writes_to(const mrb_irep *irep, uint32_t reg, uint32_t depth)
{
  const mrb_code *pc = irep->iseq, *end = pc + irep->ilen;
  int n = 0;
  while (pc < end) {
    struct insn i;
    pc = decode(pc, &i);
    switch (i.op) {
    case OP_SETUPVAR:
      n += depth > 0 && i.c == depth - 1 && i.b == reg;
      break;
    case OP_BLOCK: case OP_LAMBDA:
      n += writes_to(irep->reps[i.b], reg, depth + 1);
      break;
    case OP_ENTER:
      if (depth == 0) {
        /* a default value is a write that is part of the call */
        uint32_t req = MRB_ASPEC_REQ(i.a), opt = MRB_ASPEC_OPT(i.a);
        uint32_t last = req + opt + MRB_ASPEC_REST(i.a) + MRB_ASPEC_POST(i.a);
        if (reg <= last && !(reg > req && reg <= req + opt)) n++;
      }
      break;
    case OP_KEY_P: /* an optional keyword: the default or the KARG */
      n -= depth == 0 && i.a == reg;
      break;
    case OP_SETGV: case OP_SETSV: case OP_SETIV: case OP_SETCV: case OP_SETCONST: case OP_SETMCNST:
    case OP_SETIDX: case OP_JMP: case OP_JMPIF: case OP_JMPNOT: case OP_JMPNIL: case OP_JMPUW: case OP_RAISEIF:
    case OP_MATCHERR: case OP_RETURN: case OP_RETURN_BLK: case OP_BREAK: case OP_ARYPUSH: case OP_ARYCAT:
    case OP_STRCAT: case OP_HASHADD: case OP_ASET: case OP_DEBUG: case OP_ERR: case OP_ALIAS: case OP_UNDEF:
      break;
    default:
      n += depth == 0 && operands_of[i.op] != K_Z && i.a == reg;
      break;
    }
  }
  return n;
}

static void
outer_var(struct reach *s, uint32_t level, uint32_t reg, bool write)
{
  mrb_state *mrb = s->mrb;
  if (write) {
    problem(s, ractor_error(mrb, "IsolationError"),
            mrb_format(mrb, "can not make a Proc shareable because it accesses outer variables (%v).", var_name(s, level, reg)));
    return;
  }
  const struct RProc *at = s->proc->upper;
  for (uint32_t i = level; i > 0 && at; i--) at = at->upper;
  if (at && !MRB_PROC_CFUNC_P(at) && writes_to(at->body.irep, reg, 0) > 1) {
    problem(s, ractor_error(mrb, "IsolationError"),
            mrb_format(mrb, "cannot make a shareable Proc because the outer variable '%v' may be reassigned.", var_name(s, level, reg)));
    return;
  }
  for (int i = 0; i < s->vars_n; i++) {
    if (s->vars[i].level == level && s->vars[i].reg == reg) return;
  }
  if (s->vars_n == (int)(sizeof(s->vars) / sizeof(s->vars[0]))) {
    problem(s, ractor_error(mrb, "IsolationError"), mrb_str_new_lit(mrb, "the block reads too many outer variables"));
    return;
  }
  s->vars[s->vars_n].level = level;
  s->vars[s->vars_n++].reg = reg;
}

extern const char *const ractor_own_globals[]; /* ractor_vm_gems.c, which the build writes */

bool
ractor_own_global_p(const char *name)
{
  for (const char *const *own = ractor_own_globals; *own; own++) {
    if (strcmp(*own, name) == 0) return true;
  }
  return name[1] >= '1' && name[1] <= '9'; /* $1; but $0 is the program's name */
}

/* A constant as the code finds it: the scopes it is written in, then the ancestors, then Object. */
static bool
const_lookup(struct reach *s, struct RClass *base, mrb_sym name, struct RClass **owner)
{
  mrb_state *mrb = s->mrb;
  struct RClass *cref = NULL;
  if (base == NULL) {
    for (const struct RProc *p = s->proc; p && !MRB_PROC_CFUNC_P(p); p = p->upper) {
      struct RClass *c = attached(mrb, MRB_PROC_TARGET_CLASS(p));
      if (c == NULL) continue;
      if (cref == NULL) cref = c;
      if (c != mrb->object_class && mrb_const_defined_at(mrb, mrb_obj_value(c), name)) {
        *owner = c;
        return true;
      }
    }
  }
  for (struct RClass *c = base ? base : cref; c; c = c->super) {
    struct RClass *at = c->tt == MRB_TT_ICLASS ? c->c : c;
    if (at && at != mrb->object_class && (at->tt == MRB_TT_CLASS || at->tt == MRB_TT_MODULE) &&
        mrb_const_defined_at(mrb, mrb_obj_value(at), name)) {
      *owner = at;
      return true;
    }
  }
  *owner = mrb->object_class;
  return mrb_const_defined_at(mrb, mrb_obj_value(mrb->object_class), name);
}

/* Whether another Ractor may read what @name or @@name of a class holds now. */
static bool
class_var_shareable_p(mrb_state *mrb, struct RClass *c, mrb_sym name)
{
  mrb_value cv = mrb_obj_value(c);
  if (mrb_sym_name(mrb, name)[1] != '@') return ractor_shareable_p(mrb, mrb_iv_get(mrb, cv, name));
  return !mrb_cv_defined(mrb, cv, name) || ractor_shareable_p(mrb, mrb_cv_get(mrb, cv, name));
}

/* Looking through the code leaves many short strings. With GC.scheduler_driven nobody collects them before the whole
 * export is done: the VM takes page after page, and when there is no memory for one it raises, even if the collection
 * that it does then has freed enough. So this collects before they are many: on a board a few pages of them, elsewhere
 * as many as there are other objects, as the GC does by itself. */
#if defined(PICORB_PLATFORM_RP2) || defined(PICORB_PLATFORM_ESP32)
#define STRINGS_PER_COLLECTION(gc) 256
#else
#define STRINGS_PER_COLLECTION(gc) ((gc)->live_after_mark + 256)
#endif

static void
collect_strings(mrb_state *mrb)
{
  mrb_gc *gc = &mrb->gc;
  if (!gc->auto_step && gc->live >= gc->live_after_mark + STRINGS_PER_COLLECTION(gc)) mrb_full_gc(mrb);
}

static void
reach_irep(struct reach *s, const mrb_irep *irep, uint32_t depth)
{
  mrb_state *mrb = s->mrb;
  const mrb_code *pc = irep->iseq, *end = pc + irep->ilen;
  struct RClass *last = NULL;   /* the class in register last_reg, just loaded: for A::B */
  uint32_t last_reg = 0;

  while (pc < end) {
    struct insn i;
    pc = decode(pc, &i);
    int ai = mrb_gc_arena_save(mrb);
    collect_strings(mrb);
    struct RClass *now = NULL;
    switch (i.op) {
    case OP_GETUPVAR:
      if (i.c >= depth) outer_var(s, i.c - depth, i.b, false);
      break;
    case OP_SETUPVAR:
      if (i.c >= depth) outer_var(s, i.c - depth, i.b, true);
      break;
    case OP_BLKPUSH:
    case OP_ARGARY:
      if ((i.b & 0xf) > depth) {
        problem(s, ractor_error(mrb, "IsolationError"),
                mrb_str_new_lit(mrb, "can not make a Proc shareable because it uses 'yield'."));
      }
      break;
    case OP_GETIV:
    case OP_GETCV: {
      /* the variables of a class: self is one in its singleton methods */
      struct RClass *c = i.op == OP_GETIV ? s->self : attached(mrb, MRB_PROC_TARGET_CLASS(s->proc));
      if (c && !class_var_shareable_p(mrb, c, irep->syms[i.b])) {
        if (strmap_put(&s->unshareable, name_of(mrb, irep->syms[i.b])) == NULL) RACTOR_OOM(mrb);
      }
      break;
    }
    case OP_OCLASS:
      now = mrb->object_class;
      break;
    case OP_GETCONST:
    case OP_GETMCNST: {
      struct RClass *owner, *base = i.op == OP_GETMCNST && last_reg == i.a ? last : NULL;
      if (i.op == OP_GETMCNST && base == NULL) break;
      if (const_lookup(s, base, irep->syms[i.b], &owner) && !later_p(mrb, owner, irep->syms[i.b])) {
        mrb_value v = mrb_const_get(mrb, mrb_obj_value(owner), irep->syms[i.b]);
        if (mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE) now = mrb_class_ptr(v);
        export_const(mrb, owner, irep->syms[i.b], v);
      }
      break;
    }
    case OP_SEND: case OP_SEND0: case OP_SENDB: case OP_SSEND: case OP_SSEND0: case OP_SSENDB: case OP_LOADSYM:
      export_patch(s, irep->syms[i.b]);
      break;
    case OP_BLOCK: case OP_LAMBDA:
      reach_irep(s, irep->reps[i.b], depth + 1);
      break;
    case OP_METHOD: case OP_EXEC:
      reach_irep(s, irep->reps[i.b], NO_OUTSIDE);
      break;
    case OP_TDEF: case OP_SDEF:
      reach_irep(s, irep->reps[i.c], NO_OUTSIDE);
      break;
    default:
      break;
    }
    last = now;
    last_reg = i.a;
    mrb_gc_arena_restore(mrb, ai);
  }
}

/* Its maps must be cleared afterwards. */
static void
reach_end(struct reach *s)
{
  strmap_clear(&s->patches, NULL);
  strmap_clear(&s->unshareable, NULL);
}

static void
reach_begin(mrb_state *mrb, struct reach *s, const struct RProc *proc, struct RClass *self)
{
  *s = (struct reach){ .mrb = mrb, .proc = proc, .self = self, .problem = mrb_nil_value(), .keep = mrb_ary_new(mrb) };
  reach_irep(s, proc->body.irep, 0);
}

/* ---- code ---- */

#define PROC_FLAGS (MRB_PROC_STRICT | MRB_PROC_SCOPE | MRB_PROC_CREF | MRB_PROC_GIVEN)

/* The env of the frame `level` scopes out of the block. */
static struct REnv *
env_at(const struct RProc *p, uint32_t level)
{
  while (level-- && p) p = p->upper;
  return p && !MRB_PROC_CFUNC_P(p) ? MRB_PROC_ENV(p) : NULL;
}

/* A scope: what the running code finds its constants, and its outer variables, by. */
static void
w_scope(writer *w, struct reach *s, const struct RProc *p, uint32_t level)
{
  mrb_state *mrb = w_mrb(w);
  struct RClass *c = attached(mrb, MRB_PROC_TARGET_CLASS(p));
  w_u32(w, p->flags & PROC_FLAGS);
  w_value(w, mrb_obj_value(c ? c : mrb->object_class));
  uint32_t n = 0;
  for (int i = 0; i < s->vars_n; i++) n += s->vars[i].level == level;
  w_u32(w, n);
  for (int i = 0; i < s->vars_n; i++) {
    if (s->vars[i].level != level) continue;
    struct REnv *e = env_at(s->proc, level);
    mrb_value v = e && s->vars[i].reg < (uint32_t)MRB_ENV_LEN(e) ? e->stack[s->vars[i].reg] : mrb_nil_value();
    if (!ractor_shareable_p(mrb, v)) {
      mrb_raisef(mrb, ractor_error(mrb, "IsolationError"),
                 "cannot make a shareable Proc because it can refer to an unshareable instance of %T from variable '%v'",
                 v, var_name(s, level, s->vars[i].reg));
    }
    w_u32(w, s->vars[i].reg);
    w_value(w, v);
  }
}

/* Whether another VM can run this very code. That of the gems is in the program itself and never changes (on a board: in
 * the flash), so there is no need to take memory for a copy. Its symbols have to be those that the build numbered, which
 * are the same in all VMs, and guard_irep must have nothing to turn in it. */
static bool
fixed_irep(struct reach *s, const mrb_irep *irep)
{
  if ((irep->flags & MRB_IREP_STATIC) != MRB_IREP_STATIC) return false;
  for (int i = 0; i < irep->slen; i++) {
    if (irep->syms[i] > mrb_presym_max()) return false;
  }
  for (int i = 0; irep->lv && i + 1 < irep->nlocals; i++) {
    if (irep->lv[i] > mrb_presym_max()) return false;
  }
  const mrb_code *pc = irep->iseq, *end = pc + irep->ilen;
  while (pc < end) {
    struct insn i;
    pc = decode(pc, &i);
    if (i.op == OP_GETGV || i.op == OP_SETGV) {
      if (!ractor_own_global_p(mrb_sym_name(s->mrb, irep->syms[i.b]))) return false;
    }
    else if (i.op == OP_GETIV || i.op == OP_GETCV) {
      if (strmap_find(&s->unshareable, mrb_sym_name(s->mrb, irep->syms[i.b]))) return false;
    }
  }
  for (int i = 0; i < irep->rlen; i++) {
    if (!fixed_irep(s, irep->reps[i])) return false;
  }
  return true;
}

struct code { struct reach *reach; writer *w; const struct RProc *proc; mrb_value self; struct RClass *self_class; };

static mrb_value
code_write_body(mrb_state *mrb, void *ud)
{
  struct code *c = ud;
  writer *w = c->w;
  struct reach *s = c->reach;

  reach_begin(mrb, s, c->proc, c->self_class);
  if (!mrb_nil_p(s->problem)) mrb_exc_raise(mrb, s->problem);

  w_u32(w, (uint32_t)s->patches.n);
  for (size_t i = 0; i < s->patches.cap; i++) {
    if (s->patches.tab[i].key) w_cstr(w, s->patches.tab[i].key);
  }
  w_u32(w, (uint32_t)s->unshareable.n);
  for (size_t i = 0; i < s->unshareable.cap; i++) {
    if (s->unshareable.tab[i].key) w_cstr(w, s->unshareable.tab[i].key);
  }
  const mrb_irep *irep = c->proc->body.irep;
  if (fixed_irep(s, irep)) {
    w_u32(w, 0); /* not a copy, but where it is */
    w_bytes(w, &irep, sizeof(irep));
  }
  else {
    uint8_t *bin = NULL;
    size_t size = 0;
    if (mrb_dump_irep(mrb, irep, MRB_DUMP_DEBUG_INFO, &bin, &size) != MRB_DUMP_OK) {
      mrb_raise(mrb, ractor_error(mrb, "Error"), "the code of the block can not be written out");
    }
    w_u32(w, (uint32_t)size);
    w_bytes(w, bin, size);
    mrb_free(mrb, bin);
  }

  mrb_value self = c->self;
  if (mrb_undef_p(self)) {
    struct REnv *e = MRB_PROC_ENV(c->proc);
    self = e && MRB_ENV_LEN(e) > 0 ? e->stack[0] : mrb_nil_value();
  }
  w_value(w, self);
  uint32_t level = 0;
  for (const struct RProc *p = c->proc; p && !MRB_PROC_CFUNC_P(p); p = p->upper) {
    w_u8(w, 1);
    w_scope(w, s, p, level++);
  }
  w_u8(w, 0);
  return mrb_nil_value();
}

static void
code_write(writer *w, struct RProc *proc, mrb_value self, struct RClass *self_class)
{
  mrb_state *mrb = w_mrb(w);
  if (MRB_PROC_CFUNC_P(proc)) {
    mrb_raise(mrb, ractor_error(mrb, "IsolationError"), "can not isolate a Proc made from a method written in C");
  }
  struct reach s;
  memset(&s, 0, sizeof(s));
  struct code c = { &s, w, proc, self, self_class };
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, code_write_body, &c, &error);
  reach_end(&s);
  if (error) mrb_exc_raise(mrb, v);
}

void
ractor_code_write(writer *w, struct RProc *proc, mrb_value self)
{
  code_write(w, proc, self, NULL);
}

static void
code_body(writer *w, void *ud)
{
  ractor_code_write(w, ud, mrb_undef_value());
}

/* The checks of code_write_body, for a proc that stays where it is. */
void
ractor_code_check(mrb_state *mrb, struct RProc *proc)
{
  struct REnv *e = MRB_PROC_ENV(proc);
  mrb_value self = e && MRB_ENV_LEN(e) > 0 ? e->stack[0] : mrb_nil_value();
  if (!ractor_shareable_p(mrb, self)) {
    mrb_raisef(mrb, ractor_error(mrb, "IsolationError"), "Proc's self is not shareable: %v",
               mrb_inspect(mrb, mrb_obj_value(proc)));
  }
  ractor_message_free(ractor_message_build(mrb, false, code_body, proc));
}

/* The code of the scopes around a block did not come with it. An empty one, for its writes to outer variables were looked
 * for where the block was made (writes_to), and must not be taken for the block's own when it goes on from here. */
static const mrb_irep no_code = { .nlocals = 1, .nregs = 1, .flags = MRB_IREP_STATIC };

/* The methods of a class have the same scopes around them, which hold nothing but the class: one for all of them, in
 * place of two or three more objects for each method. */
static struct RProc *
shared_scope(reader *r, struct RProc *p)
{
  mrb_value seen = *r_scopes(r);
  if (mrb_nil_p(seen)) return p;
  for (mrb_int i = 0; i < RARRAY_LEN(seen); i++) {
    struct RProc *q = mrb_proc_ptr(RARRAY_PTR(seen)[i]);
    if (q->flags == p->flags && q->e.target_class == p->e.target_class && q->upper == p->upper) return q;
  }
  mrb_ary_push(r_mrb(r), seen, mrb_obj_value(p));
  return p;
}

static struct RProc *
r_scope(reader *r, mrb_irep *irep, mrb_value self)
{
  mrb_state *mrb = r_mrb(r);
  if (!r_u8(r)) return NULL;
  uint32_t flags = r_u32(r);
  struct RClass *c = mrb_class_ptr(r_value(r));

  struct RProc *p = MRB_OBJ_ALLOC(mrb, MRB_TT_PROC, mrb->proc_class);
  mrb_irep_incref(mrb, irep);
  p->body.irep = irep;
  p->flags |= flags;
  p->upper = NULL;
  p->e.target_class = c;

  uint32_t n = r_u32(r);
  /* a method gets its self from the call: an env for each would only take memory */
  if (n > 0 || (!mrb_undef_p(self) && !(flags & MRB_PROC_SCOPE))) {
    mrb_value vals = mrb_ary_new_capa(mrb, n + 1);
    mrb_ary_push(mrb, vals, mrb_undef_p(self) ? mrb_nil_value() : self);
    for (uint32_t i = 0; i < n; i++) {
      uint32_t reg = r_u32(r);
      mrb_ary_set(mrb, vals, reg, r_value(r));
    }
    mrb_int len = RARRAY_LEN(vals);
    mrb_value *stack = mrb_malloc(mrb, sizeof(mrb_value) * (size_t)len);
    memcpy(stack, RARRAY_PTR(vals), sizeof(mrb_value) * (size_t)len);
    struct REnv *e = MRB_OBJ_ALLOC(mrb, MRB_TT_ENV, NULL);
    e->c = c;
    e->stack = stack;
    e->cxt = NULL;
    e->mid = 0;
    MRB_ENV_SET_LEN(e, len);
    MRB_ENV_SET_BIDX(e, 1);
    p->e.env = e;
    p->flags |= MRB_PROC_ENVSET;
  }
  p->upper = r_scope(r, (mrb_irep *)&no_code, mrb_undef_value());
  mrb_write_barrier(mrb, (struct RBasic *)p);
  return irep == &no_code && !MRB_PROC_ENV_P(p) ? shared_scope(r, p) : p;
}

static void install_patch(mrb_state *mrb, const char *key);

/* Turns the reads and writes that a Ractor has to refuse when it comes to them into the lookup of a
 * constant of that name ("$a", "@a", "@@a"), which const_missing answers with the exception. The three
 * instructions have the same form. The bytecode is this VM's own copy: see fixed_irep. */
static void
guard_irep(mrb_state *mrb, const mrb_irep *irep, const mrb_sym *names, uint32_t n)
{
  const mrb_code *pc = irep->iseq, *end = pc + irep->ilen;
  while (pc < end) {
    struct insn i;
    mrb_code *op = (mrb_code *)pc;
    pc = decode(pc, &i);
    if (*op != i.op) op++;
    bool refuse = false;
    if (i.op == OP_GETGV || i.op == OP_SETGV) {
      refuse = !ractor_own_global_p(mrb_sym_name(mrb, irep->syms[i.b]));
    }
    else if (i.op == OP_GETIV || i.op == OP_GETCV) {
      for (uint32_t k = 0; k < n && !refuse; k++) refuse = names[k] == irep->syms[i.b];
    }
    if (refuse) *op = OP_GETCONST;
  }
  for (int i = 0; i < irep->rlen; i++) guard_irep(mrb, irep->reps[i], names, n);
}

mrb_value
ractor_code_read(reader *r)
{
  mrb_state *mrb = r_mrb(r);
  for (uint32_t n = r_u32(r); n > 0; n--) install_patch(mrb, r_cstr(r));
  uint32_t guards_n = r_u32(r);
  mrb_sym *guards = (mrb_sym *)RSTRING_PTR(mrb_str_new(mrb, NULL, (mrb_int)((guards_n + 1) * sizeof(mrb_sym))));
  guards = (mrb_sym *)(((uintptr_t)guards + sizeof(mrb_sym) - 1) & ~(uintptr_t)(sizeof(mrb_sym) - 1));
  for (uint32_t i = 0; i < guards_n; i++) guards[i] = mrb_intern_cstr(mrb, r_cstr(r));
  uint32_t size = r_u32(r);
  mrb_irep *irep;
  if (size == 0) memcpy(&irep, r_bytes(r, sizeof(irep)), sizeof(irep));
  else irep = mrb_read_irep_buf(mrb, r_bytes(r, size), size);
  if (irep == NULL) mrb_raise(mrb, ractor_error(mrb, "Error"), "the code of the block can not be read");
  /* a proc holds the irep from here on, also when something raises */
  struct RProc *holder = MRB_OBJ_ALLOC(mrb, MRB_TT_PROC, mrb->proc_class);
  holder->body.irep = irep;
  if (size > 0 && !ractor_vm_now->main) guard_irep(mrb, irep, guards, guards_n);
  mrb_value self = r_value(r);
  return mrb_obj_value(r_scope(r, irep, self));
}

/* ---- classes: writing ---- */

enum export_kind { X_CLASS, X_MODULE, X_VALUE, X_ISOLATED, X_METHOD };
enum method_kind { M_CODE, M_READER, M_WRITER, M_ALIAS, M_UNDEF, M_STUB, M_C };
enum super_kind { S_PATH, S_MEMBERS };

/* The members of a class made by Data.define or Struct.new, or nil. */
static mrb_value
members_of(mrb_state *mrb, struct RClass *c)
{
  return mrb_iv_get(mrb, mrb_obj_value(c), MRB_SYM(__members__));
}

struct methods {
  writer *w;
  struct RClass *c;
  bool singleton;
  uint32_t n;
  bool count;
  const ractor_c_class *in_c; /* NULL for most */
  struct RClass *own;         /* the module with the methods that a Ractor's VM has in place of these, or NULL */
  bool of_own;
};

static mrb_value
try_code(mrb_state *mrb, void *proc)
{
  ractor_message_free(ractor_message_build(mrb, false, code_body, proc));
  return mrb_nil_value();
}

/* attr_reader and attr_writer make methods in C, but these go over like Ruby ones. */
static bool
attr_func_p(mrb_func_t f)
{
  return f == mrb_attr_reader || f == mrb_attr_writer;
}

static bool
attr_method_p(mrb_method_t m)
{
  return !MRB_METHOD_FUNC_P(m) && MRB_PROC_CFUNC_P(MRB_METHOD_PROC(m)) && attr_func_p(MRB_PROC_CFUNC(MRB_METHOD_PROC(m)));
}

/* The name of a method of a builtin ancestor that is the C function f: `alias old to_s` in a class. */
struct find_func { mrb_func_t f; mrb_sym name; };

static int
find_func(mrb_state *mrb, mrb_sym name, mrb_method_t m, void *ud)
{
  (void)mrb;
  struct find_func *s = ud;
  if (MRB_METHOD_UNDEF_P(m) || !MRB_METHOD_FUNC_P(m) || MRB_METHOD_FUNC(m) != s->f) return 0;
  s->name = name;
  return 1;
}

static mrb_sym
builtin_method(mrb_state *mrb, struct RClass *c, mrb_func_t f)
{
  for (c = c->super; c; c = c->super) {
    struct RClass *at = c->tt == MRB_TT_ICLASS ? c->c : c;
    const char *path = at ? path_of(mrb, at) : NULL;
    if (path == NULL || !ractor_builtin_p(mrb, path)) continue;
    struct find_func s = { f, 0 };
    mrb_mt_foreach(mrb, c, find_func, &s);
    if (s.name) return s.name;
  }
  return 0;
}

static void
w_stub(writer *w, const char *error, mrb_value mesg)
{
  w_u8(w, M_STUB);
  w_cstr(w, error);
  w_new(w, mesg);
}

/* The message for a variable that only the Ractor of the class may read: "@a" or "@@a". */
static mrb_value
unshareable_var(mrb_state *mrb, mrb_sym name, struct RClass *c)
{
  if (mrb_sym_name(mrb, name)[1] == '@') {
    return mrb_format(mrb, "can not read non-shareable class variable %n of %C, which was created by another Ractor", name, c);
  }
  return mrb_format(mrb, "can not get unshareable values from instance variables of classes/modules "
                         "created by another Ractor (%n from %C)", name, c);
}

/* Writes how a method is made. */
static void
w_method(writer *w, struct RClass *c, mrb_sym name, mrb_method_t m, bool singleton, const ractor_c_class *in_c)
{
  mrb_state *mrb = w_mrb(w);
  const struct RProc *p = MRB_METHOD_FUNC_P(m) ? NULL : MRB_METHOD_PROC(m);
  if (MRB_METHOD_UNDEF_P(m)) {
    w_u8(w, M_UNDEF);
    return;
  }
  if (p && MRB_PROC_ALIAS_P(p)) p = p->upper;
  if (p && !MRB_PROC_CFUNC_P(p)) {
    if (MRB_PROC_ENV_P(p)) {
      /* define_method with a block: fine as long as the block can leave */
      mrb_bool error = FALSE;
      mrb_protect_error(mrb, try_code, (void *)p, &error);
      if (error) {
        w_stub(w, "RuntimeError", mrb_str_new_lit(mrb, "defined with an un-shareable Proc in a different Ractor"));
        return;
      }
    }
    struct reach s;
    reach_begin(mrb, &s, p, NULL);
    reach_end(&s);
    if (!mrb_nil_p(s.problem)) {
      w_stub(w, "Ractor::IsolationError", mrb_obj_as_string(mrb, s.problem));
      return;
    }
    w_u8(w, M_CODE);
    code_write(w, (struct RProc *)p, mrb_undef_value(), singleton ? attached(mrb, c) : NULL);
    return;
  }
  mrb_func_t f = MRB_METHOD_FUNC_P(m) ? MRB_METHOD_FUNC(m) : MRB_PROC_CFUNC(p);
  if (p && attr_func_p(f)) {
    mrb_value ivar = MRB_PROC_ENV(p)->stack[0];
    if (f == mrb_attr_reader && singleton && !class_var_shareable_p(mrb, attached(mrb, c), mrb_symbol(ivar))) {
      w_stub(w, "Ractor::IsolationError", unshareable_var(mrb, mrb_symbol(ivar), attached(mrb, c)));
      return;
    }
    w_u8(w, f == mrb_attr_reader ? M_READER : M_WRITER);
    w_value(w, ivar);
    return;
  }
  if (in_c && listed_p(singleton ? in_c->class_methods : in_c->methods, name_of(mrb, name))) {
    /* the same function in each VM; what it may be called with goes along */
    uint32_t flags = m.flags;
    w_u8(w, M_C);
    w_bytes(w, &f, sizeof(f));
    w_bytes(w, &flags, sizeof(flags));
    return;
  }
  mrb_sym alias = builtin_method(mrb, c, f);
  if (alias) {
    w_u8(w, M_ALIAS);
    w_sym(w, alias);
    return;
  }
  w_stub(w, "Ractor::Error", mrb_format(mrb, "%C%s%n is written in C, in a gem that a non-main Ractor does not have",
                                        attached(mrb, c), singleton ? "." : "#", name));
}

static bool
comes_with_class_p(mrb_state *mrb, struct RClass *c, mrb_sym name, mrb_method_t m, bool singleton)
{
  if (MRB_METHOD_UNDEF_P(m)) {
    return !mrb_nil_p(members_of(mrb, attached(mrb, c))); /* Data undefs `define` in the class */
  }
  if (!MRB_METHOD_CFUNC_P(m)) return false;
  if (singleton && name == MRB_SYM(allocate)) return true;
  if (attr_method_p(m)) return false;
  return !mrb_nil_p(members_of(mrb, attached(mrb, c)));
}

static int
method_each(mrb_state *mrb, mrb_sym name, mrb_method_t m, void *ud)
{
  struct methods *s = ud;
  if (comes_with_class_p(mrb, s->c, name, m, s->singleton)) return 0;
  if (s->own && !s->of_own) {
    struct RClass *k = s->own;
    mrb_method_t mine = mrb_method_search_vm(mrb, &k, name);
    if (!MRB_METHOD_UNDEF_P(mine) && k == s->own) {
      if (!MRB_METHOD_CFUNC_P(m)) return 0;
      if (!s->count) {
        int ai = mrb_gc_arena_save(mrb);
        w_sym(s->w, mrb_intern_cstr(mrb, join(mrb, name_of(mrb, name), "_in_", "c")));
        w_u32(s->w, m.flags & MRB_METHOD_VISIBILITY_MASK);
        w_method(s->w, s->c, name, m, s->singleton, s->in_c);
        mrb_gc_arena_restore(mrb, ai);
      }
      s->n += s->count;
      return 0;
    }
  }
  if (s->count) {
    s->n++;
    return 0;
  }
  int ai = mrb_gc_arena_save(mrb);
  w_sym(s->w, name);
  w_u32(s->w, m.flags & MRB_METHOD_VISIBILITY_MASK);
  w_method(s->w, s->c, name, m, s->singleton, s->in_c);
  mrb_gc_arena_restore(mrb, ai);
  return 0;
}

/* The methods of a class, or of its singleton class, and the modules mixed into it. */
static void
w_methods(writer *w, struct RClass *c, bool singleton)
{
  mrb_state *mrb = w_mrb(w);
  struct RClass *own = c;
  mrb_value before = mrb_ary_new(mrb), after = mrb_ary_new(mrb);
  if (singleton && c->tt != MRB_TT_SCLASS) { /* a module has none until it needs it */
    w_new(w, before);
    w_new(w, after);
    w_u32(w, 0);
    return;
  }
  bool prepended = c->flags & MRB_FL_CLASS_IS_PREPENDED;
  for (struct RClass *k = c->super; k && k->tt == MRB_TT_ICLASS; k = k->super) {
    if (prepended && (k->flags & MRB_FL_CLASS_IS_ORIGIN)) {
      own = k;
      prepended = false;
    }
    else if (k->c && k->c->tt == MRB_TT_MODULE) {
      mrb_ary_push(mrb, prepended ? before : after, mrb_obj_value(k->c));
    }
  }
  w_new(w, before);
  w_new(w, after);
  struct methods s = { .w = w, .c = c, .singleton = singleton, .count = true };
  int listed = c_class_at(path_of(mrb, attached(mrb, c)));
  if (listed >= 0) {
    s.in_c = c_classes[listed].c;
    const char *from = singleton ? s.in_c->own_class_methods : s.in_c->own;
    if (from) s.own = ractor_class_find(mrb, from);
  }
  for (int pass = 0; pass < 2; pass++) {
    s.count = pass == 0;
    s.of_own = false;
    mrb_mt_foreach(mrb, own, method_each, &s);
    s.of_own = true;
    if (s.own) mrb_mt_foreach(mrb, s.own, method_each, &s);
    if (pass == 0) w_u32(w, s.n);
  }
}

struct names { mrb_value consts, ivars; };

static int
class_var_each(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  (void)v;
  struct names *s = ud;
  const char *n = mrb_sym_name(mrb, name);
  if (n[0] >= 'A' && n[0] <= 'Z') mrb_ary_push(mrb, s->consts, mrb_symbol_value(name));
  else if (n[0] == '@') mrb_ary_push(mrb, s->ivars, mrb_symbol_value(name));
  return 0;
}

static void
class_body(writer *w, void *ud)
{
  mrb_state *mrb = w_mrb(w);
  struct RClass *c = ud;
  mrb_value cv = mrb_obj_value(c);

  w_u8(w, c->tt == MRB_TT_MODULE ? X_MODULE : X_CLASS);
  if (c->tt == MRB_TT_CLASS) {
    struct RClass *super = mrb_class_real(c->super); /* without the modules mixed in */
    mrb_value members = members_of(mrb, c);
    bool own_members = !mrb_nil_p(members);
    if (!own_members && super && path_of(mrb, super)[0] == '\1' && !mrb_nil_p(members_of(mrb, super))) {
      /* class Point < Data.define(:x) */
      members = members_of(mrb, super);
      super = mrb_class_real(super->super);
    }
    w_u8(w, mrb_nil_p(members) ? S_PATH : S_MEMBERS);
    w_value(w, mrb_obj_value(super ? super : mrb->object_class));
    w_u8(w, MRB_INSTANCE_TT(c));
    if (!mrb_nil_p(members)) {
      w_u8(w, own_members);
      w_new(w, mrb_ary_new_from_values(mrb, RARRAY_LEN(members), RARRAY_PTR(members)));
    }
  }

  struct names s = { mrb_ary_new(mrb), mrb_ary_new(mrb) };
  mrb_iv_foreach(mrb, cv, class_var_each, &s);

  /* the constants under it: each is an export of its own, and this is the list */
  const char *path = path_of(mrb, c);
  w_u32(w, (uint32_t)RARRAY_LEN(s.consts));
  for (mrb_int i = 0; i < RARRAY_LEN(s.consts); i++) {
    mrb_sym name = mrb_symbol(RARRAY_PTR(s.consts)[i]);
    int ai = mrb_gc_arena_save(mrb);
    export_const(mrb, c, name, mrb_const_get(mrb, cv, name));
    w_cstr(w, join(mrb, path, "::", name_of(mrb, name)));
    mrb_gc_arena_restore(mrb, ai);
  }

  w_methods(w, c, false);
  w_methods(w, c->c, true);

  for (mrb_int i = 0; i < RARRAY_LEN(s.ivars); i++) {
    mrb_sym name = mrb_symbol(RARRAY_PTR(s.ivars)[i]);
    mrb_value v = mrb_iv_get(mrb, cv, name);
    if (!ractor_shareable_p(mrb, v)) continue;
    w_u8(w, 1);
    w_sym(w, name);
    w_value(w, v);
  }
  w_u8(w, 0);
}

static struct RClass *
class_if_there(mrb_state *mrb, mrb_sym name)
{
  mrb_value top = mrb_obj_value(mrb->object_class);
  return mrb_const_defined_at(mrb, top, name) ? mrb_class_ptr(mrb_const_get(mrb, top, name)) : NULL;
}

/* The builtin classes that programs extend. */
#define PATCH_ROOTS 13
static void
patch_roots(mrb_state *mrb, struct RClass *roots[PATCH_ROOTS])
{
  struct RClass *const all[PATCH_ROOTS] = {
    mrb->object_class, mrb->string_class, mrb->array_class, mrb->hash_class, mrb->integer_class,
#ifndef MRB_NO_FLOAT
    mrb->float_class,
#endif
    mrb->symbol_class, mrb->nil_class, mrb->range_class, mrb->proc_class, mrb->eException_class,
    class_if_there(mrb, MRB_SYM(TCPSocket)), class_if_there(mrb, MRB_SYM(TCPServer)) /* and so IO */
  };
  memcpy(roots, all, sizeof(all));
}

static int
stamp_method(mrb_state *mrb, mrb_sym name, mrb_method_t m, void *ud)
{
  (void)mrb;
  uint32_t *sum = ud;
  uintptr_t p = MRB_METHOD_FUNC_P(m) ? (uintptr_t)MRB_METHOD_FUNC(m) : (uintptr_t)MRB_METHOD_PROC(m);
  *sum = (*sum ^ (uint32_t)name ^ (uint32_t)(p >> 3)) * 16777619u;
  return 0;
}

/* Whether a class of c_classes is still as it was when it was exported last: each Ractor.new of the main one asks. */
static bool
as_exported_p(mrb_state *mrb, const char *path, struct RClass *c)
{
  int i = ractor_vm_now->main ? c_class_at(path) : -1;
  if (i < 0) return false;
  uint32_t sum = 2166136261u;
  mrb_mt_foreach(mrb, c, stamp_method, &sum);
  mrb_mt_foreach(mrb, c->c, stamp_method, &sum);
  if (sum == c_classes[i].stamp) return true;
  c_classes[i].stamp = sum;
  return false;
}

/* ---- whether anything has changed since the last round ----
 *
 * A round exports all that its code reaches, and what that reaches, for any of it may have changed. With many classes this
 * takes long (on a board, half a second for those of Ract), and mostly nothing has changed. So a number is made of what
 * the exports were made from, and as long as it stays the same a class that is there is not looked at again. The number is
 * made when a round comes to the first such class: a Ractor that needs none does not pay for it.
 *
 * It counts methods by their address. So that no other can get the address of one that is gone, the objects are kept. */
struct look { uint64_t h; mrb_value objects, known; mrb_int at; };

static void
look_add(struct look *l, uintptr_t v)
{
  l->h = (l->h ^ v) * 1099511628211u;
  l->h ^= l->h >> 32;
}

/* ractor_shareable_p, but what was shareable in the last look, and is the same object, still is: nothing in it can change.
 * To walk through a large constant at each Ractor.new would take long, and memory too. They come in the same order. */
static bool
look_shareable(mrb_state *mrb, struct look *l, mrb_value v)
{
  ractor_vm *vm = ractor_vm_now;
  mrb_int n = vm->known_any ? RARRAY_LEN(vm->known) : 0;
  bool known = false;
  for (mrb_int k = 0; !known && k < n; k++) {
    mrb_int i = (l->at + k) % n;
    known = mrb_ptr(RARRAY_PTR(vm->known)[i]) == mrb_ptr(v);
    if (known) l->at = i + 1;
  }
  if (!known && !ractor_shareable_p(mrb, v)) return false;
  mrb_ary_push(mrb, l->known, v);
  return true;
}

static void
look_value(mrb_state *mrb, struct look *l, mrb_value v, bool shareable)
{
  look_add(l, mrb_type(v));
  switch (mrb_type(v)) {
  case MRB_TT_FALSE: look_add(l, mrb_nil_p(v)); return;
  case MRB_TT_TRUE: case MRB_TT_UNDEF: return;
  case MRB_TT_INTEGER: look_add(l, (uintptr_t)mrb_integer(v)); return;
  case MRB_TT_SYMBOL: look_add(l, mrb_symbol(v)); return;
  case MRB_TT_CPTR: look_add(l, (uintptr_t)mrb_cptr(v)); return;
#ifndef MRB_NO_FLOAT
  case MRB_TT_FLOAT: {
    mrb_float f = mrb_float(v);
    uint32_t part[sizeof(f) / sizeof(uint32_t)];
    memcpy(part, &f, sizeof(part));
    for (size_t i = 0; i < sizeof(part) / sizeof(part[0]); i++) look_add(l, part[i]);
    return;
  }
#endif
  case MRB_TT_CLASS: case MRB_TT_MODULE: case MRB_TT_SCLASS:
    look_add(l, (uintptr_t)mrb_ptr(v));
    return;
  default:
    look_add(l, (uintptr_t)mrb_ptr(v));
    if (shareable) look_add(l, look_shareable(mrb, l, v));
    mrb_ary_push(mrb, l->objects, v);
  }
}

static int
look_var(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  look_add(ud, name);
  look_value(mrb, ud, v, true);
  return 0;
}

static int
look_top(mrb_state *mrb, mrb_sym name, mrb_value v, void *ud)
{
  look_add(ud, name);
  look_value(mrb, ud, v, false);
  return 0;
}

static int
look_method(mrb_state *mrb, mrb_sym name, mrb_method_t m, void *ud)
{
  struct look *l = ud;
  look_add(l, name);
  look_add(l, m.flags);
  if (MRB_METHOD_UNDEF_P(m)) return 0;
  if (MRB_METHOD_FUNC_P(m)) {
    look_add(l, (uintptr_t)MRB_METHOD_FUNC(m));
    return 0;
  }
  const struct RProc *p = MRB_METHOD_PROC(m);
  if (MRB_PROC_ALIAS_P(p)) { /* it holds a name, and what that one stands for is counted too */
    look_add(l, p->body.mid);
    look_add(l, (uintptr_t)MRB_PROC_TARGET_CLASS(p));
    return 0;
  }
  if (!MRB_PROC_CFUNC_P(p) && (p->body.irep->flags & MRB_IREP_STATIC) == MRB_IREP_STATIC && !MRB_PROC_ENV_P(p)) {
    look_add(l, (uintptr_t)p->body.irep); /* in the program itself: it stays */
    return 0;
  }
  look_add(l, (uintptr_t)p);
  mrb_ary_push(mrb, l->objects, mrb_obj_value((void *)p));
  struct REnv *e = MRB_PROC_ENV_P(p) ? MRB_PROC_ENV(p) : NULL;
  for (mrb_int i = 0; e && i < MRB_ENV_LEN(e); i++) look_value(mrb, l, e->stack[i], true);
  return 0;
}

/* The methods of a class, and which classes and modules come after it. */
static void
look_class(mrb_state *mrb, struct look *l, struct RClass *c)
{
  look_add(l, (uintptr_t)c);
  mrb_mt_foreach(mrb, c, look_method, l);
  for (struct RClass *k = c->super; k; k = k->super) {
    look_add(l, (uintptr_t)(k->tt == MRB_TT_ICLASS ? k->c : k));
    if (k->tt == MRB_TT_ICLASS && (k->flags & MRB_FL_CLASS_IS_ORIGIN)) mrb_mt_foreach(mrb, k, look_method, l);
  }
}

/* What a name of an export stands for now. */
static bool
export_value(mrb_state *mrb, const char *key, size_t len, mrb_value *v)
{
  if (*key == '\1') {
    struct strmap_entry *e = strmap_find(&ractor_vm_now->nameless, key);
    if (e) *v = mrb_obj_value((struct RClass *)e->val);
    return e != NULL;
  }
  *v = mrb_obj_value(mrb->object_class);
  for (const char *p = key, *end = key + len; p < end;) {
    const char *sep = strstr(p, "::");
    size_t n = sep && sep < end ? (size_t)(sep - p) : (size_t)(end - p);
    mrb_sym name = mrb_intern_check(mrb, p, n);
    if (mrb_type(*v) != MRB_TT_CLASS && mrb_type(*v) != MRB_TT_MODULE) return false;
    if (name == 0 || !mrb_const_defined_at(mrb, *v, name)) return false;
    *v = mrb_const_get(mrb, *v, name);
    p += n + 2;
  }
  return true;
}

/* The key at a place of the table, for the others may add to it meanwhile; 0 where there is none, -1 when it is too long. */
#define KEY_MAX 128
static int
export_key_at(size_t i, char *key)
{
  int n = 0;
  ractor_mutex_lock(&exports_mutex);
  if (i < exports.cap && exports.tab[i].key) {
    size_t len = strlen(exports.tab[i].key);
    n = len < KEY_MAX ? (int)len : -1;
    if (n > 0) memcpy(key, exports.tab[i].key, len + 1);
  }
  ractor_mutex_unlock(&exports_mutex);
  return n;
}

static size_t
exports_count(size_t *cap)
{
  ractor_mutex_lock(&exports_mutex);
  size_t n = exports.n;
  if (cap) *cap = exports.cap;
  ractor_mutex_unlock(&exports_mutex);
  return n;
}

static void
look(mrb_state *mrb, struct look *l)
{
  *l = (struct look){ 14695981039346656037u, mrb_ary_new(mrb), mrb_ary_new(mrb), 0 };
  struct RClass *roots[PATCH_ROOTS];
  patch_roots(mrb, roots);
  for (int i = 0; i < PATCH_ROOTS; i++) {
    for (struct RClass *k = roots[i]; k && (i == 0 || k != mrb->object_class); k = k->super) {
      look_add(l, (uintptr_t)(k->tt == MRB_TT_ICLASS ? k->c : k));
      mrb_mt_foreach(mrb, k, look_method, l);
    }
  }
  mrb_iv_foreach(mrb, mrb_obj_value(mrb->object_class), look_top, l);
  size_t cap;
  exports_count(&cap);
  for (size_t i = 0; i < cap; i++) {
    char key[KEY_MAX];
    int n = export_key_at(i, key);
    mrb_value v;
    if (n <= 0 || strchr(key, '#') || !export_value(mrb, key, (size_t)n, &v)) continue;
    int ai = mrb_gc_arena_save(mrb);
    if (mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE) {
      struct RClass *c = mrb_class_ptr(v);
      look_class(mrb, l, c);
      if (c->c) look_class(mrb, l, c->c);
      mrb_iv_foreach(mrb, v, look_var, l);
    }
    else {
      look_value(mrb, l, v, true);
    }
    mrb_gc_arena_restore(mrb, ai);
  }
  ractor_vm *vm = ractor_vm_now;
  if (!vm->known_any) {
    vm->known = mrb_ary_new(mrb);
    mrb_gc_register(mrb, vm->known);
    vm->known_any = true;
  }
  mrb_ary_replace(mrb, vm->known, l->known);
}

static bool
as_before_p(mrb_state *mrb)
{
  ractor_vm *vm = ractor_vm_now;
  if (!vm->stamped || exports_count(NULL) != vm->stamped_n) return false;
  int ai = mrb_gc_arena_save(mrb);
  struct look l;
  look(mrb, &l);
  mrb_ary_clear(mrb, l.objects);
  mrb_gc_arena_restore(mrb, ai);
  return l.h == vm->stamp;
}

/* Whether a class or another constant is there for the Ractors as it is now. */
static bool
export_stands(mrb_state *mrb, const char *path)
{
  ractor_vm *vm = ractor_vm_now;
  if (!vm->main || strmap_find(&vm->exported, path)) return false;
  if (vm->in_round) {
    if (!vm->looked) {
      vm->same = as_before_p(mrb);
      vm->looked = true;
    }
    if (!vm->same) return false;
  }
  struct export *x = export_get(path);
  if (x == NULL) return false;
  export_release(x);
  if (strmap_put(&vm->exported, path) == NULL) RACTOR_OOM(mrb);
  return true;
}

/* When something has changed, the round has exported what its own code reaches. The rest follows here, so that the number
 * stands for all. */
static mrb_value
round_end(mrb_state *mrb, void *ud)
{
  (void)ud;
  ractor_vm *vm = ractor_vm_now;
  size_t cap, n = exports_count(&cap);
  int ai = mrb_gc_arena_save(mrb);
  bool all = !(vm->looked && vm->same);
  for (size_t i = 0; all && i < cap; i++) {
    char key[KEY_MAX];
    int len = export_key_at(i, key);
    if (len < 0) return mrb_false_value(); /* too long to ask for: each round exports all, as if this were not here */
    if (len == 0 || strmap_find(&vm->exported, key)) continue;
    export_again(mrb, key, (size_t)len);
    mrb_gc_arena_restore(mrb, ai);
    size_t now = exports_count(&cap);
    if (now != n) { /* it led to more, and the table may have moved */
      n = now;
      i = (size_t)-1;
    }
  }
  struct look l;
  look(mrb, &l);
  mrb_gc_register(mrb, l.objects);
  if (vm->stamped_n > 0) mrb_gc_unregister(mrb, vm->stamped_objects);
  vm->stamped_objects = l.objects;
  vm->stamp = l.h;
  vm->stamped_n = n;
  return mrb_true_value();
}

/* Ends what ractor_export_begin began. An error in here only means that the next round exports all. */
void
ractor_export_end(mrb_state *mrb)
{
  ractor_vm *vm = ractor_vm_now;
  if (!vm->main || !vm->in_round) return;
  size_t n = exports_count(NULL);
  if (n > 0 && !(vm->stamped && n == vm->stamped_n && (!vm->looked || vm->same))) {
    mrb_bool error = FALSE;
    int ai = mrb_gc_arena_save(mrb);
    mrb_value done = mrb_protect_error(mrb, round_end, NULL, &error);
    vm->stamped = !error && mrb_true_p(done);
    mrb_gc_arena_restore(mrb, ai);
  }
  vm->in_round = false;
}

/* A class leads to others, and these to more. Each is written when the one before it is done: inside each other, what all
 * of them have half written would be in memory at once. */
static mrb_value
export_classes(mrb_state *mrb, void *ud)
{
  (void)ud;
  ractor_vm *vm = ractor_vm_now;
  while (vm->to_export_n > 0) {
    struct RClass *c = vm->to_export[--vm->to_export_n];
    int ai = mrb_gc_arena_save(mrb);
    export_put(mrb, path_of(mrb, c), ractor_message_build(mrb, false, class_body, c));
    mrb_gc_arena_restore(mrb, ai);
  }
  return mrb_nil_value();
}

void
ractor_class_export(mrb_state *mrb, struct RClass *c)
{
  const char *path = path_of(mrb, c);
  if (ractor_builtin_p(mrb, path) || export_stands(mrb, path) || !export_due(mrb, path) || as_exported_p(mrb, path, c)) return;
  ractor_vm *vm = ractor_vm_now;
  if (vm->to_export_n == vm->to_export_cap) {
    size_t cap = vm->to_export_cap ? vm->to_export_cap * 2 : 16;
    struct RClass **p = ractor_realloc(vm->to_export, cap * sizeof(*p));
    if (p == NULL) RACTOR_OOM(mrb);
    vm->to_export = p;
    vm->to_export_cap = cap;
  }
  vm->to_export[vm->to_export_n++] = c;
  if (vm->exporting) return; /* its turn comes below */

  mrb_bool error = FALSE;
  vm->exporting = true;
  mrb_value v = mrb_protect_error(mrb, export_classes, NULL, &error);
  vm->exporting = false;
  vm->to_export_n = 0;
  if (error) {
    /* those that were still to come are not there: all are looked at again the next time */
    for (int i = 0; i < c_classes_n; i++) c_classes[i].stamp = 0;
    mrb_exc_raise(mrb, v);
  }
}

struct constant { struct RClass *owner; mrb_sym name; mrb_value v; };

static void
value_body(writer *w, void *ud)
{
  w_u8(w, X_VALUE);
  w_value(w, ((struct constant *)ud)->v);
}

static void
isolated_body(writer *w, void *ud)
{
  struct constant *k = ud;
  w_u8(w, X_ISOLATED);
  w_new(w, mrb_format(w_mrb(w), "can not access non-shareable objects in constant %C::%n of a class/module created by another Ractor.",
                        k->owner, k->name));
}

static mrb_value
value_try(mrb_state *mrb, void *ud)
{
  return mrb_cptr_value(mrb, ractor_message_build(mrb, false, value_body, ud));
}

static void
export_const(mrb_state *mrb, struct RClass *owner, mrb_sym name, mrb_value v)
{
  const char *key = name_of(mrb, name);
  if (owner != mrb->object_class) {
    const char *path = path_of(mrb, owner);
    key = join(mrb, path, "::", key);
  }
  if (ractor_builtin_p(mrb, key)) return;
  if (mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE) {
    const char *path = path_of(mrb, mrb_class_ptr(v));
    if (strcmp(path, key) == 0) {
      ractor_class_export(mrb, mrb_class_ptr(v));
      return;
    }
  }
  if (export_stands(mrb, key) || !export_due(mrb, key)) return;
  struct constant k = { owner, name, v };
  if (ractor_shareable_p(mrb, v)) {
    mrb_bool error = FALSE;
    mrb_value m = mrb_protect_error(mrb, value_try, &k, &error);
    if (!error) {
      export_put(mrb, key, mrb_cptr(m));
      return;
    }
  }
  export_put(mrb, key, ractor_message_build(mrb, false, isolated_body, &k));
}

/* A method that Ruby code added to a builtin class. The bytecode names it but not its receiver, so it is
 * looked for in the classes that programs extend. */
static void
export_patch(struct reach *s, mrb_sym name)
{
  mrb_state *mrb = s->mrb;
  struct RClass *roots[PATCH_ROOTS];
  patch_roots(mrb, roots);
  for (int i = 0; i < PATCH_ROOTS; i++) {
    struct RClass *c = roots[i];
    if (c == NULL) continue;
    mrb_method_t m = mrb_method_search_vm(mrb, &c, name);
    if (MRB_METHOD_UNDEF_P(m) || (MRB_METHOD_CFUNC_P(m) && !attr_method_p(m))) continue;
    if (c->tt == MRB_TT_ICLASS) c = c->c;
    const char *path = path_of(mrb, c);
    if (!ractor_builtin_p(mrb, path)) continue;
    const char *key = join(mrb, path, "#", name_of(mrb, name));
    if (ractor_builtin_p(mrb, key)) continue;
    if (strmap_put(&s->patches, key) == NULL) RACTOR_OOM(mrb);
    if (!export_due(mrb, key)) continue;
    patch_export(mrb, key, c, name, m);
  }
}

struct patch { struct RClass *c; mrb_sym name; mrb_method_t m; };

static void
patch_body(writer *w, void *ud)
{
  struct patch *k = ud;
  w_u8(w, X_METHOD);
  w_value(w, mrb_obj_value(k->c));
  w_sym(w, k->name);
  w_u32(w, k->m.flags & MRB_METHOD_VISIBILITY_MASK);
  w_method(w, k->c, k->name, k->m, false, NULL);
}

static void
patch_export(mrb_state *mrb, const char *key, struct RClass *c, mrb_sym name, mrb_method_t m)
{
  struct patch k = { c, name, m };
  export_put(mrb, key, ractor_message_build(mrb, false, patch_body, &k));
}

/* Exports what has this name once more, as it is now. What is gone stays with the Ractors as it was. */
static void
export_again(mrb_state *mrb, const char *key, size_t len)
{
  const char *method = strchr(key, '#'), *sep = last_sep(key);
  mrb_value v;
  if (!export_value(mrb, key, method ? (size_t)(method - key) : len, &v)) return;
  bool class_p = mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE;
  if (method) {
    if (!class_p) return;
    struct RClass *c = mrb_class_ptr(v);
    mrb_sym name = mrb_intern_cstr(mrb, method + 1);
    mrb_method_t m = mrb_method_search_vm(mrb, &c, name);
    if (MRB_METHOD_UNDEF_P(m) || (MRB_METHOD_CFUNC_P(m) && !attr_method_p(m)) || !export_due(mrb, key)) return;
    patch_export(mrb, key, mrb_class_ptr(v), name, m);
    return;
  }
  if (*key == '\1') {
    ractor_class_export(mrb, mrb_class_ptr(v));
    return;
  }
  mrb_value owner = mrb_obj_value(mrb->object_class);
  if (sep && !export_value(mrb, key, (size_t)(sep - key), &owner)) return;
  export_const(mrb, mrb_class_ptr(owner), mrb_intern_cstr(mrb, sep ? sep + 2 : key), v);
}

/* ---- classes: reading ---- */

static mrb_value
stub_call(mrb_state *mrb, mrb_value self)
{
  (void)self;
  mrb_value error = mrb_proc_cfunc_env_get(mrb, 0);
  mrb_exc_raise(mrb, mrb_exc_new_str(mrb, ractor_class_find(mrb, RSTRING_CSTR(mrb, error)),
                                     mrb_str_dup(mrb, mrb_proc_cfunc_env_get(mrb, 1))));
}

static void
r_method(reader *r, struct RClass *c, mrb_sym name, uint32_t visibility)
{
  mrb_state *mrb = r_mrb(r);
  mrb_method_t m;
  struct RProc *p;
  uint8_t kind = r_u8(r);
  switch (kind) {
  case M_CODE:
    p = mrb_proc_ptr(ractor_code_read(r));
    if (!MRB_PROC_ENV_P(p) || MRB_PROC_SCOPE_P(p)) MRB_PROC_SET_TARGET_CLASS(p, c);
    break;
  case M_READER:
  case M_WRITER: {
    mrb_value ivar = r_value(r);
    p = mrb_proc_new_cfunc_with_env(mrb, kind == M_READER ? mrb_attr_reader : mrb_attr_writer, 1, &ivar);
    mrb_proc_set_cfunc_aspec(p, kind == M_READER ? MRB_ARGS_NONE() : MRB_ARGS_REQ(1));
    break;
  }
  case M_C: {
    mrb_func_t f;
    uint32_t flags;
    memcpy(&f, r_bytes(r, sizeof(f)), sizeof(f));
    memcpy(&flags, r_bytes(r, sizeof(flags)), sizeof(flags));
    MRB_METHOD_FROM_FUNC(m, f);
    m.flags = flags;
    c->frozen = 0;
    mrb_define_method_raw(mrb, c, name, m);
    return;
  }
  case M_ALIAS:
    mrb_define_alias_id(mrb, c, name, r_sym(r));
    return;
  case M_UNDEF:
    mrb_undef_method_id(mrb, c, name);
    return;
  default: {
    mrb_value env[2];
    env[0] = mrb_str_new_cstr(mrb, r_cstr(r));
    env[1] = r_value(r);
    p = mrb_proc_new_cfunc_with_env(mrb, stub_call, 2, env);
    mrb_proc_set_cfunc_aspec(p, MRB_ARGS_ANY());
  }
  }
  MRB_METHOD_FROM_PROC(m, p);
  m.flags |= visibility;
  c->frozen = 0; /* reading the code may have come by here */
  mrb_define_method_raw(mrb, c, name, m);
}

static void
r_methods(reader *r, struct RClass *c)
{
  mrb_state *mrb = r_mrb(r);
  mrb_value before = r_value(r), after = r_value(r);
  mrb_value outer_scopes = *r_scopes(r);
  *r_scopes(r) = mrb_ary_new(mrb);
  c->frozen = 0;
  for (mrb_int i = RARRAY_LEN(before); i > 0; i--) mrb_prepend_module(mrb, c, mrb_class_ptr(RARRAY_PTR(before)[i - 1]));
  for (mrb_int i = RARRAY_LEN(after); i > 0; i--) mrb_include_module(mrb, c, mrb_class_ptr(RARRAY_PTR(after)[i - 1]));
  for (uint32_t n = r_u32(r); n > 0; n--) {
    int ai = mrb_gc_arena_save(mrb);
    mrb_sym name = r_sym(r);
    uint32_t visibility = r_u32(r);
    r_method(r, c, name, visibility);
    mrb_gc_arena_restore(mrb, ai);
  }
  *r_scopes(r) = outer_scopes;
}

/* The class or module that the rest of the message fills: the one that is there, or a new one. */
static struct RClass *
r_class_made(reader *r, uint8_t kind, struct RClass *outer, mrb_sym name, struct RClass *have, bool nameless)
{
  mrb_state *mrb = r_mrb(r);
  if (kind == X_MODULE) {
    if (have) return have;
    return nameless ? mrb_module_new(mrb) : mrb_define_module_under_id(mrb, outer, name);
  }
  uint8_t super_kind = r_u8(r);
  struct RClass *super = mrb_class_ptr(r_value(r));
  enum mrb_vtype makes = (enum mrb_vtype)r_u8(r);
  outer->frozen = 0; /* reading it may have come by here */
  if (super_kind == S_MEMBERS) {
    bool own = r_u8(r);
    mrb_value members = r_value(r);
    if (have) return have;
    mrb_sym make = mrb_respond_to(mrb, mrb_obj_value(super), MRB_SYM(define)) ? MRB_SYM(define) : MRB_SYM(new);
    mrb_value made = mrb_funcall_argv(mrb, mrb_obj_value(super), make, RARRAY_LEN(members), RARRAY_PTR(members));
    super = mrb_class_ptr(made);
    if (own) {
      if (!nameless) mrb_const_set(mrb, mrb_obj_value(outer), name, made);
      return super;
    }
  }
  if (have) return have;
  struct RClass *c = nameless ? mrb_class_new(mrb, super) : mrb_define_class_under_id(mrb, outer, name, super);
  if (makes == MRB_TT_CDATA) MRB_SET_INSTANCE_TT(c, makes); /* its methods in C look for that */
  return c;
}

static mrb_value
install_read(reader *r, void *ud)
{
  mrb_state *mrb = r_mrb(r);
  const char *path = ud, *sep = path ? last_sep(path) : NULL;
  uint8_t kind = r_u8(r);

  if (kind == X_METHOD) {
    struct RClass *c = mrb_class_ptr(r_value(r));
    mrb_sym name = r_sym(r);
    uint32_t visibility = r_u32(r);
    struct RClass *own = c;
    MRB_CLASS_ORIGIN(own);
    own->frozen = 0;
    r_method(r, c, name, visibility);
    ractor_class_shut(own);
    return mrb_nil_value();
  }
  if (kind == X_ISOLATED) {
    mrb_exc_raise(mrb, mrb_exc_new_str(mrb, ractor_error(mrb, "IsolationError"), r_value(r)));
  }

  struct RClass *outer = mrb->object_class;
  bool nameless = !sep && path[0] == '\1';
  if (sep) {
    mrb_value s = mrb_str_new(mrb, path, sep - path);
    outer = ractor_class_find(mrb, RSTRING_CSTR(mrb, s));
  }
  mrb_sym name = mrb_intern_cstr(mrb, sep ? sep + 2 : path);
  /* bringing in the class around it may have brought this one too */
  struct RClass *have = NULL;
  if (nameless) {
    struct strmap_entry *e = strmap_find(&ractor_vm_now->nameless, path);
    if (e) have = e->val;
  }
  else if (mrb_const_defined_at(mrb, mrb_obj_value(outer), name)) {
    mrb_value v = mrb_const_get(mrb, mrb_obj_value(outer), name);
    if (!ractor_vm_now->refreshing) return v;
    if (mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE) have = mrb_class_ptr(v);
  }
  outer->frozen = 0; /* frozen to the code that runs here, not to this */

  if (kind == X_VALUE) {
    mrb_value v = r_value(r);
    outer->frozen = 0; /* reading v may have come by here */
    mrb_const_set(mrb, mrb_obj_value(outer), name, v);
    ractor_class_shut(outer);
    return v;
  }

  struct RClass *c = r_class_made(r, kind, outer, name, have, nameless);
  mrb_value cv = mrb_obj_value(c);
  if (nameless && !have) nameless_put(mrb, path, c);
  ractor_class_shut(outer);

  for (uint32_t n = r_u32(r); n > 0; n--) {
    const char *inner = r_cstr(r);
    struct export *x = export_get(inner);
    if (x == NULL) continue;
    uint8_t what = ractor_message_first(x->m);
    bool large = ractor_message_bytes(x->m) >= LATER_MIN;
    export_release(x);
    if (what == X_ISOLATED) continue; /* const_missing raises when it is read */
    int ai = mrb_gc_arena_save(mrb);
    if (!large || what != X_VALUE || !install_later(mrb, c, inner)) install(mrb, inner);
    mrb_gc_arena_restore(mrb, ai);
  }
  r_methods(r, c);
  r_methods(r, mrb_singleton_class_ptr(mrb, cv));
  while (r_u8(r)) {
    mrb_sym ivar = r_sym(r);
    mrb_value v = r_value(r);
    c->frozen = 0; /* the constants under it froze it */
    if (mrb_sym_name(mrb, ivar)[1] == '@') mrb_mod_cv_set(mrb, c, ivar, v);
    else mrb_iv_set(mrb, cv, ivar, v);
  }
  if (!ractor_vm_now->main) ractor_class_freeze(c);
  return cv;
}

/* ---- large constants: mruby's autoload, with the name of the export as the file ---- */

/* Whether name of c is a large constant that has not been read here yet. */
static bool
later_p(mrb_state *mrb, struct RClass *c, mrb_sym name)
{
  if (ractor_vm_now->main) return false;
  mrb_value file = mrb_autoload_path(mrb, c, name, FALSE);
  return mrb_string_p(file) && strncmp(RSTRING_CSTR(mrb, file), LATER, sizeof(LATER) - 1) == 0;
}

/* Leaves the constant that key names to the first time that it is read: most Ractors that a class goes to read few of
 * its constants, and each has to keep a copy. False when it has to come now. */
static bool
install_later(mrb_state *mrb, struct RClass *c, const char *key)
{
  mrb_sym name = mrb_intern_cstr(mrb, last_sep(key) + 2);
  if (ractor_vm_now->main || ractor_prebuilt == NULL) return false; /* without our require */
  if (later_p(mrb, c, name)) return true;
  if (mrb_const_defined_at(mrb, mrb_obj_value(c), name)) return false;
  mrb_value args[2] = { mrb_symbol_value(name), mrb_str_new_cstr(mrb, join(mrb, LATER, key, "")) };
  c->frozen = 0;
  mrb_funcall_argv(mrb, mrb_obj_value(c), MRB_SYM(autoload), 2, args);
  return true;
}

/* require, when it is for such a constant */
bool
ractor_constant_load(mrb_state *mrb, const char *file)
{
  if (strncmp(file, LATER, sizeof(LATER) - 1) != 0) return false;
  return !mrb_undef_p(install(mrb, file + sizeof(LATER) - 1));
}

struct install { struct export *x; const char *key; };

static mrb_value
install_body(mrb_state *mrb, void *ud)
{
  struct install *a = ud;
  return ractor_message_read(mrb, a->x->m, install_read, (void *)a->key);
}

/* Puts the constant or method that `key` names into this VM; undef when no Ractor has exported it. */
static mrb_value
install(mrb_state *mrb, const char *key)
{
  struct install a = { export_get(key), key };
  if (a.x == NULL) return mrb_undef_value();
  mrb_bool error = FALSE;
  mrb_value v = mrb_protect_error(mrb, install_body, &a, &error);
  uintptr_t version = a.x->version;
  export_release(a.x);
  if (error) mrb_exc_raise(mrb, v);
  struct strmap_entry *e = RACTOR_VMS > 0 && !ractor_vm_now->main ? strmap_put(&ractor_vm_now->imported, key) : NULL;
  if (e) e->val = (void *)version;
  return v;
}

void
ractor_exports_refresh(mrb_state *mrb)
{
  ractor_vm *vm = ractor_vm_now;
  uintptr_t now = __atomic_load_n(&exports_version, __ATOMIC_ACQUIRE);
  if (vm->version == now) return;
  vm->version = now;
  /* a new class may bring in others: the table can grow meanwhile */
  mrb_value keys = mrb_ary_new(mrb);
  for (size_t i = 0; i < vm->imported.cap; i++) {
    if (vm->imported.tab[i].key) mrb_ary_push(mrb, keys, mrb_str_new_cstr(mrb, vm->imported.tab[i].key));
  }
  vm->refreshing = true;
  for (mrb_int i = 0; i < RARRAY_LEN(keys); i++) {
    int ai = mrb_gc_arena_save(mrb);
    const char *key = RSTRING_CSTR(mrb, RARRAY_PTR(keys)[i]);
    struct export *x = export_get(key);
    bool stale = x && (uintptr_t)strmap_find(&vm->imported, key)->val != x->version;
    bool isolated = stale && ractor_message_first(x->m) == X_ISOLATED;
    if (x) export_release(x);
    if (isolated) {
      /* a constant that holds something unshareable now: const_missing raises when it is read */
      const char *sep = last_sep(key);
      struct RClass *outer = sep ? ractor_class_find(mrb, RSTRING_CSTR(mrb, mrb_str_new(mrb, key, sep - key))) : mrb->object_class;
      outer->frozen = 0;
      mrb_const_remove(mrb, mrb_obj_value(outer), mrb_intern_cstr(mrb, sep ? sep + 2 : key));
      ractor_class_shut(outer);
    }
    else if (stale) {
      install(mrb, key);
    }
    mrb_gc_arena_restore(mrb, ai);
  }
  vm->refreshing = false;
}

static void
install_patch(mrb_state *mrb, const char *key)
{
  ractor_vm *vm = ractor_vm_now;
  if (vm->main || strmap_find(&vm->installed, key)) return;
  if (strmap_put(&vm->installed, key) == NULL) RACTOR_OOM(mrb);
  install(mrb, key);
}

struct RClass *
ractor_class_find(mrb_state *mrb, const char *path)
{
  struct RClass *c = mrb->object_class;
  const char *p = path;
  while (true) {
    const char *sep = strstr(p, "::");
    size_t n = sep ? (size_t)(sep - p) : strlen(p);
    mrb_sym name = mrb_intern(mrb, p, n);
    mrb_value v;
    struct strmap_entry *e;
    if (p == path && *p == '\1' && (e = strmap_find(&ractor_vm_now->nameless, RSTRING_CSTR(mrb, mrb_str_new(mrb, p, (mrb_int)n))))) {
      v = mrb_obj_value((struct RClass *)e->val);
    }
    else if (mrb_const_defined_at(mrb, mrb_obj_value(c), name)) {
      v = mrb_const_get(mrb, mrb_obj_value(c), name);
    }
    else {
      mrb_value here = mrb_str_new(mrb, path, (mrb_int)(p - path) + (mrb_int)n);
      v = install(mrb, RSTRING_CSTR(mrb, here));
      /* the main VM makes the class of an error of the system when it is first named, and a Ractor's has them all */
      if (mrb_undef_p(v) && strncmp(path, "Errno::", 7) == 0 && c != mrb->object_class) v = mrb_const_get(mrb, mrb_obj_value(c), name);
    }
    if (mrb_type(v) != MRB_TT_CLASS && mrb_type(v) != MRB_TT_MODULE) {
      mrb_raisef(mrb, ractor_error(mrb, "Error"), "this Ractor does not have the class %s", path);
    }
    c = mrb_class_ptr(v);
    if (sep == NULL) return c;
    p = sep + 2;
  }
}

static mrb_value
install_under(mrb_state *mrb, struct RClass *c, const char *name)
{
  if (c == NULL || c == mrb->object_class || c->tt == MRB_TT_SCLASS) return mrb_undef_value();
  return install(mrb, join(mrb, path_of(mrb, c), "::", name));
}

/* Module#const_missing of a VM that isn't the main one: brings in what another Ractor exported. */
mrb_value
ractor_const_missing(mrb_state *mrb, mrb_value mod)
{
  mrb_sym name;
  mrb_get_args(mrb, "n", &name);
  const char *base = name_of(mrb, name);
  struct RClass *self = attached(mrb, mrb_class_ptr(mod));
  if (base[0] == '$' || base[0] == '@') { /* see guard_irep */
    mrb_value why = base[0] == '@' ? unshareable_var(mrb, name, self)
                                   : mrb_format(mrb, "can not access global variable %n from non-main Ractor", name);
    mrb_exc_raise(mrb, mrb_exc_new_str(mrb, ractor_error(mrb, "IsolationError"), why));
  }

  /* where the code is written, from the inside out, unless it says where (::A, B::A); then in each ancestor; then at
   * the top */
  mrb_callinfo *ci = mrb->c->ci;
  while (ci > mrb->c->cibase && (ci->proc == NULL || MRB_PROC_CFUNC_P(ci->proc))) ci--;
  const struct RProc *code = ci->proc;
  bool bare = code && !MRB_PROC_CFUNC_P(code) && attached(mrb, MRB_PROC_TARGET_CLASS(code)) == self;
  for (const struct RProc *p = bare ? code : NULL; p && !MRB_PROC_CFUNC_P(p); p = p->upper) {
    mrb_value v = install_under(mrb, attached(mrb, MRB_PROC_TARGET_CLASS(p)), base);
    if (!mrb_undef_p(v)) return v;
  }
  for (struct RClass *c = self; c; c = c->super) {
    mrb_value v = install_under(mrb, c->tt == MRB_TT_ICLASS ? c->c : c, base);
    if (!mrb_undef_p(v)) return v;
  }
  mrb_value v = install(mrb, base);
  if (!mrb_undef_p(v)) return v;
  return mrb_const_missing(mrb, mod, name);
}

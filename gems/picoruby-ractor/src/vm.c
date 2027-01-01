/* The VM of a Ractor: which gems it has, and which names it knows from the start. */
#include "internal.h"

/* ractor_vm_gems.c, which the build writes: the gems that run in several VMs at once */
extern const struct ractor_vm_gem { void (*init)(mrb_state *); void (*final)(mrb_state *); } ractor_vm_gems[];
extern const int ractor_vm_gems_n;

int mrb_core_init_protect(mrb_state *mrb, void (*body)(mrb_state *, void *), void *opaque);

#if defined(RACTOR_BY_CORE)
ractor_vm *ractor_vm_by_core[2];
#else
RACTOR_THREAD_LOCAL ractor_vm *ractor_vm_now;
#endif
static ractor_vm main_vm;

static void
gems_final(mrb_state *mrb)
{
  for (int i = ractor_vm_gems_n - 1; i >= 0; i--) {
    int ai = mrb_gc_arena_save(mrb);
    ractor_vm_gems[i].final(mrb);
    mrb_gc_arena_restore(mrb, ai);
  }
}

/* ---- Kernel#require ---- */

/* what the build answers to require; NULL where it has no picoruby-require. ractor_vm_gems.c */
extern const char **const ractor_prebuilt;
extern const bool ractor_has_threads;

/* The files that the main Ractor has loaded, a line each. Only its thread writes them. */
static char *loaded;
static mrb_int loaded_n;
static ractor_mutex loaded_mutex = RACTOR_MUTEX_INITIALIZER;

void
ractor_loaded_note(mrb_state *mrb)
{
  mrb_value list = mrb_gv_get(mrb, mrb_intern_lit(mrb, "$LOADED_FEATURES"));
  if (!mrb_array_p(list) || RARRAY_LEN(list) == loaded_n) return;
  mrb_value lines = mrb_str_new_lit(mrb, "\n");
  for (mrb_int i = 0; i < RARRAY_LEN(list); i++) {
    if (!mrb_string_p(RARRAY_PTR(list)[i])) continue;
    mrb_str_cat_str(mrb, lines, RARRAY_PTR(list)[i]);
    mrb_str_cat_lit(mrb, lines, "\n");
  }
  char *now = ractor_malloc((size_t)RSTRING_LEN(lines) + 1);
  if (now == NULL) return;
  memcpy(now, RSTRING_CSTR(mrb, lines), (size_t)RSTRING_LEN(lines) + 1);
  ractor_mutex_lock(&loaded_mutex);
  char *old = loaded;
  loaded = now;
  loaded_n = RARRAY_LEN(list);
  ractor_mutex_unlock(&loaded_mutex);
  ractor_free(old);
}

/* Whether a line is the name, or the path of a file of that name */
static bool
loaded_p(const char *name)
{
  size_t n = strlen(name);
  bool found = false;
  ractor_mutex_lock(&loaded_mutex);
  for (const char *p = loaded; p && n > 0 && !found && (p = strstr(p, name)); p++) {
    const char *end = p + n;
    if (p == loaded || (p[-1] != '\n' && p[-1] != '/')) continue;
    found = *end == '\n' || strncmp(end, ".rb\n", 4) == 0 || strncmp(end, ".mrb\n", 5) == 0;
  }
  ractor_mutex_unlock(&loaded_mutex);
  return found;
}

/* The gems of a Ractor's VM are there from the start, and the classes of the files that the main Ractor has loaded go
 * over when a block names them: nothing is left to do for either. Any other file only the main Ractor can load. */
static mrb_value
require_loaded(mrb_state *mrb, mrb_value self)
{
  (void)self;
  const char *name;
  mrb_get_args(mrb, "z", &name);
  for (const char **p = ractor_prebuilt; p && *p; p++) {
    if (strcmp(*p, name) == 0) return mrb_false_value();
  }
  if (loaded_p(name)) return mrb_false_value();
  mrb_raisef(mrb, mrb_class_get(mrb, "LoadError"),
             "cannot load such file -- %s (in a Ractor: the main Ractor has to require it before it makes the Ractor)", name);
}

mrb_value
ractor_no_thread(mrb_state *mrb, mrb_value klass)
{
  mrb_raisef(mrb, ractor_error(mrb, "Error"),
             "can not make a %C in a Ractor other than the main one: make a Ractor", mrb_class_ptr(klass));
}

/* ---- Errno ---- */

/* mruby-errno makes the class of an error when it is first asked for, but the modules of a Ractor's VM are frozen, and all
 * the classes from the start would take 30 KB for each VM. So these methods open Errno for as long as they run. */
static const struct { bool of_errno, singleton; const char *name; } errno_methods[] = {
  { true, true, "__errno_define" }, { false, true, "_sys_fail" }, { false, false, "initialize" }
};
enum { ERRNO_METHODS = sizeof(errno_methods) / sizeof(errno_methods[0]) };

struct errno_call { mrb_func_t func; mrb_value self; };

static mrb_value
errno_call_body(mrb_state *mrb, void *ud)
{
  struct errno_call *c = ud;
  return c->func(mrb, c->self);
}

static mrb_value
with_errno_open(mrb_state *mrb, mrb_value self, int i)
{
  struct RClass *errno_module = mrb_module_get_id(mrb, MRB_SYM(Errno));
  struct errno_call c = { ractor_vm_now->errno_calls[i], self };
  mrb_bool raised = FALSE;
  errno_module->frozen = 0;
  mrb_value v = mrb_protect_error(mrb, errno_call_body, &c, &raised);
  /* the class that it made, if it did: the answer, that of the error raised, or the new one of self */
  struct RClass *k = mrb_class_p(v) ? mrb_class_ptr(v) : mrb_obj_class(mrb, raised ? v : self);
  if (strncmp(mrb_class_name(mrb, k), "Errno::", 7) == 0) ractor_class_freeze(k);
  errno_module->frozen = 1;
  if (raised) mrb_exc_raise(mrb, v);
  return v;
}

static mrb_value errno_define(mrb_state *mrb, mrb_value self) { return with_errno_open(mrb, self, 0); }
static mrb_value errno_sys_fail(mrb_state *mrb, mrb_value self) { return with_errno_open(mrb, self, 1); }
static mrb_value errno_initialize(mrb_state *mrb, mrb_value self) { return with_errno_open(mrb, self, 2); }

static void
errno_init(mrb_state *mrb)
{
  static const mrb_func_t opens[ERRNO_METHODS] = { errno_define, errno_sys_fail, errno_initialize };
  mrb_value top = mrb_obj_value(mrb->object_class);
  if (!mrb_const_defined(mrb, top, MRB_SYM(Errno))) return;
  for (int i = 0; i < ERRNO_METHODS; i++) {
    mrb_value of = mrb_const_get(mrb, top, errno_methods[i].of_errno ? MRB_SYM(Errno) : MRB_SYM(SystemCallError));
    struct RClass *owner = errno_methods[i].singleton ? mrb_singleton_class_ptr(mrb, of) : mrb_class_ptr(of), *c = owner;
    mrb_sym name = mrb_intern_cstr(mrb, errno_methods[i].name);
    mrb_method_t m = mrb_method_search_vm(mrb, &c, name);
    if (MRB_METHOD_UNDEF_P(m) || !MRB_METHOD_CFUNC_P(m)) continue;
    ractor_vm_now->errno_calls[i] = MRB_METHOD_CFUNC(m);
    mrb_define_method_id(mrb, owner, name, opens[i], MRB_ARGS_ANY());
  }
}

static void
gems_init(mrb_state *mrb, void *ud)
{
  (void)ud;
  if (ractor_prebuilt) {
    mrb_define_class(mrb, "LoadError", E_STANDARD_ERROR);
    mrb_define_method_id(mrb, mrb->kernel_module, MRB_SYM(require), require_loaded, MRB_ARGS_REQ(1));
  }
  if (ractor_has_threads) {
    struct RClass *thread = mrb_define_class_id(mrb, MRB_SYM(Thread), mrb->object_class);
    static const char *const names[] = { "new", "start", "fork" };
    for (int i = 0; i < 3; i++) mrb_define_class_method(mrb, thread, names[i], ractor_no_thread, MRB_ARGS_ANY());
  }
  for (int i = 0; i < ractor_vm_gems_n; i++) {
    int ai = mrb_gc_arena_save(mrb);
    ractor_vm_gems[i].init(mrb);
    mrb_gc_arena_restore(mrb, ai);
    mrb_vm_ci_env_clear(mrb, mrb->c->cibase);
    if (mrb->exc) mrb_exc_raise(mrb, mrb_obj_value(mrb->exc));
  }
  errno_init(mrb);
#if defined(PICORB_PLATFORM_RP2)
  ractor_board_io_init(mrb);
#endif
  mrb_state_atexit(mrb, gems_final);
}

/* As in CRuby, a class belongs to the Ractor that made it, and those that come with a VM or from another
 * Ractor are not this one's to change. */
void
ractor_class_freeze(struct RClass *c)
{
  c->frozen = 1;
  if (c->c && c->c->tt == MRB_TT_SCLASS) c->c->frozen = 1;
  MRB_CLASS_ORIGIN(c);
  c->frozen = 1;
}

static int
freeze_each(mrb_state *mrb, struct RBasic *o, void *ud)
{
  (void)mrb; (void)ud;
  if (o->tt == MRB_TT_CLASS || o->tt == MRB_TT_MODULE) ractor_class_freeze((struct RClass *)o);
  return MRB_EACH_OBJ_OK;
}

ractor_vm *
ractor_vm_open(void)
{
  ractor_vm *vm = ractor_malloc(sizeof(*vm)), *before = ractor_vm_now;
  if (vm == NULL) return NULL;
  memset(vm, 0, sizeof(*vm));
  vm->heap = ractor_heap_open();
  ractor_vm_now = vm; /* what the gems' init belongs to */
  vm->mrb = mrb_open_core();
  if (vm->mrb && !vm->mrb->exc) mrb_core_init_protect(vm->mrb, gems_init, NULL);
  if (vm->mrb == NULL || vm->mrb->exc) {
    if (vm->mrb) mrb_print_error(vm->mrb);
    ractor_vm_close(vm);
    vm = NULL;
  }
  else {
    mrb_objspace_each_objects(vm->mrb, freeze_each, NULL);
  }
  ractor_vm_now = before;
  return vm;
}

void
ractor_vm_close(ractor_vm *vm)
{
  ractor_vm *before = ractor_vm_now;
  ractor_vm_now = vm;
  if (vm->mrb) mrb_close(vm->mrb);
  ractor_heap_close(vm->heap);
  ractor_free(vm->wrappers);
  strmap_clear(&vm->imported, NULL);
  strmap_clear(&vm->nameless, NULL);
  strmap_clear(&vm->installed, NULL);
  strmap_clear(&vm->exported, NULL);
  strmap_clear(&vm->noted, NULL);
  ractor_free(vm->to_export);
  ractor_vm_now = before == vm ? NULL : before;
  ractor_free(vm);
}

void
ractor_vm_init_main(mrb_state *mrb)
{
  main_vm.mrb = mrb;
  main_vm.main = true;
  ractor_vm_now = &main_vm;
}

bool
ractor_main_vm_p(void)
{
  return ractor_vm_now == NULL || ractor_vm_now->main;
}

/* ---- what every VM has from the start ---- */

/* The hashes of the names, sorted: 4 bytes a name. */
static uint32_t *builtins;
static size_t builtins_n, builtins_cap;
static ractor_vm *spare;  /* the VM the names were read from: the first Ractor gets it */
static ractor_mutex builtins_mutex = RACTOR_MUTEX_INITIALIZER;

static uint32_t
fnv(uint32_t h, const char *s)
{
  while (*s) h = (h ^ (uint8_t)*s++) * 16777619u;
  return h;
}
#define FNV_START 2166136261u

static void
builtin_add(mrb_state *mrb, uint32_t h)
{
  if (builtins_n == builtins_cap) {
    size_t cap = builtins_cap ? builtins_cap * 2 : 1024;
    uint32_t *p = ractor_realloc(builtins, cap * sizeof(*p));
    if (p == NULL) RACTOR_OOM(mrb);
    builtins = p;
    builtins_cap = cap;
  }
  builtins[builtins_n++] = h;
}

static int
by_value(const void *a, const void *b)
{
  uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
  return x < y ? -1 : x > y;
}

struct collect { struct RClass *c; const char *path; };

static int
collect_method(mrb_state *mrb, mrb_sym name, mrb_method_t m, void *ud)
{
  (void)m;
  struct collect *s = ud;
  builtin_add(mrb, fnv(fnv(fnv(FNV_START, s->path), "#"), mrb_sym_name(mrb, name)));
  return 0;
}

static void collect_class(mrb_state *mrb, struct RClass *c, const char *path);

static int
collect_const(mrb_state *mrb, mrb_sym sym, mrb_value v, void *ud)
{
  struct collect *s = ud;
  const char *name = mrb_sym_name(mrb, sym);
  if (name[0] < 'A' || name[0] > 'Z') return 0;
  int ai = mrb_gc_arena_save(mrb);
  mrb_value path = mrb_str_new_cstr(mrb, s->path);
  if (s->c == mrb->object_class) path = mrb_str_new(mrb, NULL, 0);
  else mrb_str_cat_lit(mrb, path, "::");
  mrb_str_cat_cstr(mrb, path, name);
  const char *key = RSTRING_CSTR(mrb, path);
  builtin_add(mrb, fnv(FNV_START, key));
  if (mrb_type(v) == MRB_TT_CLASS || mrb_type(v) == MRB_TT_MODULE) {
    mrb_value own = mrb_class_path(mrb, mrb_class_ptr(v));
    if (mrb_class_ptr(v) != s->c && mrb_string_p(own) && strcmp(RSTRING_CSTR(mrb, own), key) == 0) {
      collect_class(mrb, mrb_class_ptr(v), key);
    }
  }
  mrb_gc_arena_restore(mrb, ai);
  return 0;
}

static void
collect_class(mrb_state *mrb, struct RClass *c, const char *path)
{
  struct collect s = { c, path };
  struct RClass *own = c;
  MRB_CLASS_ORIGIN(own);
  mrb_mt_foreach(mrb, own, collect_method, &s);
  mrb_iv_foreach(mrb, mrb_obj_value(c), collect_const, &s);
}

static mrb_value
collect_all(mrb_state *mrb, void *ud)
{
  (void)ud;
  collect_class(mrb, mrb->object_class, "Object");
  return mrb_nil_value();
}

bool
ractor_builtin_p(mrb_state *mrb, const char *name)
{
  ractor_mutex_lock(&builtins_mutex);
  bool ready = builtins_n > 0;
  if (!ready) {
    ractor_hal_share_vm_allocator();
    ractor_vm *vm = ractor_vm_open();
    if (vm) {
      ractor_vm *before = ractor_vm_now;
      mrb_bool error = FALSE;
      ractor_vm_now = vm;
      mrb_protect_error(vm->mrb, collect_all, NULL, &error);
      ractor_vm_now = before;
      if (error) {
        builtins_n = 0;
        ractor_vm_close(vm);
      }
      else {
        qsort(builtins, builtins_n, sizeof(*builtins), by_value);
        uint32_t *fit = ractor_realloc(builtins, builtins_n * sizeof(*builtins)); /* there will be no more */
        if (fit) {
          builtins = fit;
          builtins_cap = builtins_n;
        }
        spare = vm;
        ready = true;
      }
    }
  }
  ractor_mutex_unlock(&builtins_mutex);
  if (!ready) RACTOR_OOM(mrb);
  uint32_t h = fnv(FNV_START, name);
  return bsearch(&h, builtins, builtins_n, sizeof(*builtins), by_value) != NULL;
}

ractor_vm *
ractor_vm_take_spare(void)
{
  ractor_mutex_lock(&builtins_mutex);
  ractor_vm *vm = spare;
  spare = NULL;
  ractor_mutex_unlock(&builtins_mutex);
  return vm;
}

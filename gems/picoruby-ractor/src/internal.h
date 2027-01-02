#ifndef PICORUBY_RACTOR_INTERNAL_H_
#define PICORUBY_RACTOR_INTERNAL_H_

#include <mruby.h>
#include <mruby/array.h>
#include <mruby/class.h>
#include <mruby/data.h>
#include <mruby/error.h>
#include <mruby/hash.h>
#include <mruby/internal.h>
#include <mruby/irep.h>
#include <mruby/presym.h>
#include <mruby/proc.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include <stdlib.h>
#include <string.h>

#include "../include/ractor.h"

/* Where to look first for an address in a table of cap places, a power of 2. */
static inline size_t
ractor_slot_of(const void *p, size_t cap)
{
  return ((uintptr_t)p >> 4) * 0x9E3779B1u & (cap - 1);
}

/* strmap.c: a set of strings, optionally with a pointer for each */
typedef struct strmap {
  struct strmap_entry { char *key; void *val; } *tab;
  size_t n, cap;
} strmap;
struct strmap_entry *strmap_find(strmap *m, const char *key);
/* The entry of key, made when there is none; NULL when out of memory. */
struct strmap_entry *strmap_put(strmap *m, const char *key);
void strmap_clear(strmap *m, void (*free_val)(void *));

/* ---- ractor.c ---- */

/* Where the messages for one Ractor wait. All its ports share the lock, so that it can wait on several.
 * Lives as long as a port or the Ractor does. */
typedef struct inbox {
  int refs;
  uint32_t ractor_id;
  ractor_mutex mutex;
  ractor_cond cond;       /* a message came, or a port was closed */
  struct port *ports;     /* the open ones, to close them when the Ractor ends */
  struct host *host;      /* the VM it shares with others; NULL when it has one of its own */
  bool fresh;             /* a message came, or a port was closed, since the task parked */
  struct guest *guest;    /* its task there; only the VM's thread looks at it */
  struct inbox *rung_next; /* in host->rung, once; under the lock of the host */
  bool rung;
} inbox;

struct monitor { struct monitor *next; struct port *to; };

typedef struct ractor {
  ractor_shared head;
  uint32_t id;
  char *name, *loc;
  inbox *in;
  struct port *default_port;
  ractor_message *start;      /* the block and its arguments */
  /* under in->mutex: */
  bool ended, failed;
  uint32_t taker;             /* the Ractor that took the value */
  bool taken;
  bool unsent;                /* the result is why there is no value */
  ractor_message *result;     /* or the exception, when it failed */
  ractor_cond ended_cond;
  struct monitor *monitors;
  struct ractor *next;        /* on its way to a shared VM */
} ractor;

void ractor_inbox_release(inbox *in);

bool ractor_ended_p(ractor *r);
/* Tells the world that r is over. */
void ractor_end(ractor *r, ractor_message *result, bool failed);
/* The message for an exception that ended r, which is told on the standard error output too. */
ractor_message *ractor_failed_with(mrb_state *mrb, ractor *r, mrb_value exc);

/* mruby-task: whether the running task is inside a block that a C function called, and can not stop */

/* guest.c: Ractors as tasks of so many VMs; 0 for a VM each */
#ifndef RACTOR_VMS
#define RACTOR_VMS (RACTOR_THREADS ? 0 : 1)
#endif
#if RACTOR_VMS > 0
bool ractor_guest_start(ractor *r);
void ractor_guest_end(ractor_message *result, bool failed);
/* Something came for in, with its lock held. */
void ractor_host_ring(struct host *h, inbox *in);
void ractor_host_leave(struct host *h);
void ractor_hosts_ring_all(void);
/* Each lets the other Ractors of the VM run meanwhile; false when the thread has to wait itself. */
bool ractor_park_for_inbox(mrb_state *mrb, inbox *in, int64_t deadline);
bool ractor_park_for_end(mrb_state *mrb, ractor *r);
/* The thread of this VM is going to wait for the end of r inside a C function. False when it would never come. */
bool ractor_host_blocks(ractor *r);
void ractor_host_unblocks(void);
bool ractor_park_for_time(mrb_state *mrb, int64_t deadline);
bool ractor_park_for_fd(mrb_state *mrb, int fd, bool write, int64_t deadline);
mrb_value *ractor_guest_storage(void);
#if !RACTOR_THREADS
void ractor_hosts_init(mrb_state *mrb);
/* Resumes the tasks of the main VM whose wait is over (src/ractor.c). */
void ractor_main_wake(mrb_state *mrb);
/* One turn for each VM of the Ractors. False when none had anything to do; next is then the first deadline. */
bool ractor_hosts_turn(int64_t *next);
/* Whether the main VM has kept the thread for so long that the page should have it again. */
bool ractor_hosts_turn_is_long(void);
#endif
#else
static inline void ractor_host_ring(struct host *h, inbox *in) { (void)h; (void)in; }
static inline void ractor_host_leave(struct host *h) { (void)h; }
static inline void ractor_hosts_ring_all(void) {}
static inline bool ractor_park_for_inbox(mrb_state *mrb, inbox *in, int64_t d) { (void)mrb; (void)in; (void)d; return false; }
static inline bool ractor_park_for_end(mrb_state *mrb, ractor *r) { (void)mrb; (void)r; return false; }
static inline bool ractor_host_blocks(ractor *r) { (void)r; return true; }
static inline void ractor_host_unblocks(void) {}
static inline bool ractor_park_for_time(mrb_state *mrb, int64_t d) { (void)mrb; (void)d; return false; }
static inline bool ractor_park_for_fd(mrb_state *mrb, int fd, bool w, int64_t d) { (void)mrb; (void)fd; (void)w; (void)d; return false; }
static inline mrb_value *ractor_guest_storage(void) { return NULL; }
#endif

/* room.c: the Ractors that have a VM each wait for room in the heap that all of these share */
#if RACTOR_VMS == 0 && RACTOR_THREADS && defined(PICORB_ALLOC_ESTALLOC)
#define RACTOR_ROOM 1
#endif

/* table.c: what all VMs read in one place */
#ifndef RACTOR_SHARED_BYTES_MIN
#define RACTOR_SHARED_BYTES_MIN 1024 /* a shorter String is copied as fast */
#endif
/* The bytes of a frozen String, which it reads there itself from then on; NULL when it is to be copied. The caller has
 * no reference of its own. */
ractor_shared *ractor_bytes_of(mrb_state *mrb, mrb_value str);
mrb_value ractor_bytes_string(mrb_state *mrb, ractor_shared *s);
/* The table that v is a view of, and which part; NULL when it is none */
ractor_shared *ractor_table_ptr(mrb_value v, uint64_t *at);
mrb_value ractor_table_view(mrb_state *mrb, ractor_shared *s, uint64_t at);
void ractor_table_init(mrb_state *mrb, struct RClass *ractor);

/* What the gem keeps for each VM. The running thread's one is ractor_vm. */
typedef struct ractor_vm {
  mrb_state *mrb;
  struct ractor *self;           /* the Ractor this VM is; NULL while it has none yet */
  struct wrapper **wrappers;     /* the wrapper of each shared object, by address */
  size_t wrappers_n, wrappers_cap;
  struct views *views;           /* of Ractor::Table (table.c), and the memory for more */
  struct view *views_spare;
  struct slab *views_slabs;
  struct guest *guest;           /* the task that runs, where Ractors share the VM */
  strmap imported;               /* what came from another Ractor, with the number of its version */
  bool refreshing;
  uintptr_t version;             /* of all exports, when imported was last looked through */
  strmap nameless;               /* the classes without a name that came here or went, by their number */
  strmap installed;              /* methods added to builtin classes here ("Object#fib") */
  strmap exported;               /* what this VM exported in the present round */
  struct RClass **to_export;  /* those that the class which is being exported has led to (code.c) */
  size_t to_export_n, to_export_cap;
  bool exporting;
  /* the main VM's: whether its classes are as they were when all of them were exported (code.c) */
  bool in_round, stamped, looked, same;
  uint64_t stamp;
  size_t stamped_n;              /* how many exports there were */
  mrb_value stamped_objects;
  mrb_value known;               /* those of them that are shareable, once known_any */
  bool known_any;
  struct RClass *open;           /* Errno, where RACTOR_ERRNO_OPEN */
  struct RObject *signal_raised; /* for ractor_again to raise */
  bool in_room;                  /* it has taken room (room.c) */
  bool main;
} ractor_vm;
#if defined(RACTOR_BY_CORE)
extern ractor_vm *ractor_vm_by_core[2];
#define ractor_vm_now (ractor_vm_by_core[RACTOR_CORE_NOW])
#else
extern RACTOR_THREAD_LOCAL ractor_vm *ractor_vm_now;
#endif

/* what the build answers to require; NULL where it has no picoruby-require. ractor_vm_gems.c */
extern const char **const ractor_prebuilt;

#if defined(RACTOR_ROOM)
#define RACTOR_ROOM_VM (128 * 1024)  /* what opening a VM takes: 136 KB with pointers of 32 bits */
#define RACTOR_ROOM_MIN (8 * 1024)   /* a message shorter than this is read without waiting */
void ractor_room_init(void);
/* ractor_thread_start, ractor_vm_open and ractor_vm_close for the thread of a Ractor */
bool ractor_room_start(void (*main)(void *), void *arg);
/* ... until ractor_room_give, for a Ractor whose start is a message of so many bytes */
ractor_vm *ractor_room_open(size_t bytes);
void ractor_room_close(ractor_vm *vm);
/* Around reading a message of so many bytes, where take says true. */
bool ractor_room_take(mrb_state *mrb, size_t bytes);
void ractor_room_give(void);
/* Around a wait of this Ractor. */
void ractor_room_idle(bool idle);
#else
static inline void ractor_room_init(void) {}
static inline bool ractor_room_take(mrb_state *mrb, size_t bytes) { (void)mrb; (void)bytes; return false; }
static inline void ractor_room_give(void) {}
static inline void ractor_room_idle(bool idle) { (void)idle; }
#endif

/* vm.c: opening and closing the VM of a Ractor */
void ractor_board_io_init(mrb_state *mrb); /* board.c, on the RP2350 only */
ractor_vm *ractor_vm_open(void);  /* NULL when out of memory */
void ractor_vm_close(ractor_vm *vm);
void ractor_vm_init_main(mrb_state *mrb);
/* Whether every VM has this from the start: a class path, or "String#upcase". */
bool ractor_builtin_p(mrb_state *mrb, const char *name);
/* On the main VM: keeps the names of the files it has loaded, for require in the Ractors. */
void ractor_loaded_note(mrb_state *mrb);
/* Task.new and Thread.new in a Ractor: a method that raises. */
mrb_value ractor_no_thread(mrb_state *mrb, mrb_value klass);
/* Closes a class that another Ractor owns to changes. */
void ractor_class_freeze(struct RClass *c);
ractor_vm *ractor_vm_take_spare(void);

/* message.c: the writer and the reader of messages, which code.c uses too */
typedef struct writer writer;
typedef struct reader reader;
void w_u8(writer *w, uint8_t v);
void w_u32(writer *w, uint32_t v);
void w_bytes(writer *w, const void *p, size_t n);
void w_cstr(writer *w, const char *s);
void w_sym(writer *w, mrb_sym s);
void w_value(writer *w, mrb_value v);
void w_new(writer *w, mrb_value v); /* for an object made only to be written */
mrb_state *w_mrb(writer *w);
uint8_t r_u8(reader *r);
uint32_t r_u32(reader *r);
const uint8_t *r_bytes(reader *r, size_t n);
const char *r_cstr(reader *r);
mrb_sym r_sym(reader *r);
mrb_value r_value(reader *r);
mrb_state *r_mrb(reader *r);
mrb_value *r_scopes(reader *r);
/* Whether two messages say the same, shared objects included. */
bool ractor_message_same(const ractor_message *a, const ractor_message *b);
/* Loads a message and frees it. */
mrb_value ractor_message_take(mrb_state *mrb, ractor_message *m);
/* [s, :name], made without a VM; the symbol is one of the build's. NULL when out of memory. */
ractor_message *ractor_message_pair(ractor_shared *s, mrb_sym name);
void ractor_message_fit(ractor_message *m);
size_t ractor_message_bytes(const ractor_message *m);
uint8_t ractor_message_first(const ractor_message *m);
ractor_message *ractor_message_build(mrb_state *mrb, bool move, void (*body)(writer *, void *), void *ud);
mrb_value ractor_message_read(mrb_state *mrb, ractor_message *m, mrb_value (*body)(reader *, void *), void *ud);

/* code.c: Ruby code and classes between VMs */
/* Writes a block so that another VM can run it. Raises Ractor::IsolationError when it reaches outside. */
void ractor_code_write(writer *w, struct RProc *proc, mrb_value self);
mrb_value ractor_code_read(reader *r);
/* Raises Ractor::IsolationError unless the proc could go to another Ractor as it is. */
void ractor_code_check(mrb_state *mrb, struct RProc *proc);
/* Makes a class known to the other Ractors; raises for an anonymous one. */
void ractor_class_export(mrb_state *mrb, struct RClass *c);
/* A class by its path, brought into this VM when it isn't there yet. */
struct RClass *ractor_class_find(mrb_state *mrb, const char *path);
/* Brings what was exported anew since into a VM that has the older one. */
void ractor_exports_refresh(mrb_state *mrb);
/* table.c: after mrb_close */
void ractor_views_close(ractor_vm *vm);
/* Brings in the constant that require was asked for (install_later); false for a real file. */
bool ractor_constant_load(mrb_state *mrb, const char *file);
mrb_value ractor_const_missing(mrb_state *mrb, mrb_value mod);
/* The classes known from now on are read again from this VM. */
void ractor_export_begin(void);
void ractor_export_end(mrb_state *mrb);
char *ractor_class_path(mrb_state *mrb, struct RClass *c); /* its name between VMs; ractor_free it */

/* Closes a class to the code that runs in a Ractor's VM, after this gem has changed it. */
static inline void
ractor_class_shut(struct RClass *c)
{
  c->frozen = !ractor_vm_now->main && c != ractor_vm_now->open;
}

/* share.c */
/* Whether a move hands over the string's buffer instead of copying it: a buffer that is its alone. */
static inline bool
ractor_str_handover_p(struct RString *s)
{
  return !(s->flags & MRB_STR_TYPE_MASK) && s->as.heap.len >= 64;
}
void ractor_mark_moved(mrb_state *mrb, mrb_value v);
bool ractor_moved_looks_empty_p(mrb_value v);
void ractor_moved_from_references(mrb_state *mrb);
const ractor_movable *ractor_movable_of(mrb_value v); /* NULL when v is not of such a kind */
bool ractor_shareable_proc_p(mrb_state *mrb, mrb_value v);
void ractor_shareable_proc_mark(mrb_state *mrb, mrb_value v);
/* The wrapper of s in this VM, or NULL; allocates nothing: the GC asks. */
struct RBasic *ractor_shared_wrapper(mrb_state *mrb, ractor_shared *s);
ractor_shared *ractor_shared_ptr(mrb_value v); /* NULL when v is no wrapper */

#ifndef RHASH_IFNONE
#define RHASH_IFNONE(hash) mrb_iv_get(mrb, (hash), MRB_SYM(ifnone))
#endif

#endif

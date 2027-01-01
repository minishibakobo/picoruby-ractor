/* The C interface of picoruby-ractor, for gems that make objects Ractors can share.
 *
 * Ractors run in VMs (mrb_state) beside the main one, each on a thread of its own: a VM for each Ractor, or a few
 * VMs that the Ractors share as tasks (src/guest.c). No VM ever touches an object of another. What goes between them
 * is either a message (a copy of a value outside any VM) or a shared object (reference counted, outside any VM, with
 * a small wrapper object in each VM that knows it). */
#ifndef PICORUBY_RACTOR_H_
#define PICORUBY_RACTOR_H_

#include <mruby.h>
#include <mruby/data.h>

#include "ractor_hal.h"

/* ---- messages ---- */

typedef struct ractor_message ractor_message;

/* A copy of v. With move, v and what it reaches are left as Ractor::MovedObject, and the bytes of long
 * strings change owner without a copy. Raises when v cannot leave its VM. */
ractor_message *ractor_message_new(mrb_state *mrb, mrb_value v, bool move);
/* The value in this VM. A message made without move can be loaded any number of times. */
mrb_value ractor_message_load(mrb_state *mrb, ractor_message *m);
void ractor_message_free(ractor_message *m);
/* A message to find things by: values that are eql? have the same bytes. The value must be shareable. */
ractor_message *ractor_message_new_key(mrb_state *mrb, mrb_value v);
bool ractor_message_eql(const ractor_message *a, const ractor_message *b);
uint32_t ractor_message_hash(const ractor_message *m);

/* ---- shared objects ---- */

typedef struct ractor_shared ractor_shared;

typedef struct ractor_shared_type {
  mrb_data_type data;            /* its dfree is ractor_shared_dfree */
  const char *class_path;        /* "Ractor::Port": the class of the wrapper in each VM */
  void (*free)(ractor_shared *); /* the last reference is gone; may run on any thread */
} ractor_shared_type;

/* The head of every shared object. */
struct ractor_shared {
  const ractor_shared_type *type;
  int refs;
};

void ractor_shared_init(ractor_shared *s, const ractor_shared_type *type); /* refs = 1 */
void ractor_shared_retain(ractor_shared *s);
void ractor_shared_release(ractor_shared *s);
void ractor_shared_dfree(mrb_state *mrb, void *p);
/* The object that stands for s in this VM; the same one as long as it lives. Takes over one reference. */
mrb_value ractor_shared_wrap(mrb_state *mrb, ractor_shared *s);
/* s of a wrapper, or a TypeError. */
void *ractor_shared_get(mrb_state *mrb, mrb_value v, const ractor_shared_type *type);

/* ---- objects that only move ---- */

/* A kind of data object that `send(obj, move: true)` hands over: a socket. What it stands for leaves its VM as a
 * parcel, memory from ractor_malloc. The instance variables go along. */
typedef struct ractor_movable {
  const mrb_data_type *data;
  void *(*pack)(mrb_state *mrb, mrb_value v);     /* leaves v as it is; raises when it can not move */
  void (*leave)(mrb_state *mrb, mrb_value v);     /* the parcel has gone: v does not own anything any more */
  void (*unpack)(mrb_state *mrb, mrb_value v, void *parcel); /* v is an object of the class without data */
  void (*drop)(void *parcel, bool owns);          /* nobody took it (owns), or it was not sent after all */
} ractor_movable;
/* Once for each kind, from the gem's init in the main VM. */
void ractor_movable_add(const ractor_movable *m);

/* ---- classes with methods in C ---- */

/* A class of the main VM goes to a Ractor's when it is needed there, its Ruby methods as code. This says which of its
 * methods in C may go along: those that keep nothing in static variables. Each of the others raises Ractor::Error when
 * a Ractor calls it. Names are separated by spaces. The class itself stays as its gem made it. */
typedef struct ractor_c_class {
  const char *path;              /* "TCPSocket" */
  const char *methods;           /* of its instances */
  const char *class_methods;     /* of the class */
  const char *own;               /* NULL, or a module: a Ractor's VM has its methods in place of those of the same
                                    name, and the one in C under the name with _in_c behind it */
  const char *own_class_methods; /* the same for the class */
} ractor_c_class;
/* From the gem's init in the main VM, with n of them that stay there. */
void ractor_c_classes_add(const ractor_c_class *list, int n);

/* ---- waiting for a descriptor ---- */

/* True once fd can be read (written), nil when the time is over, or Ractor::AGAIN: the Ruby code around it is to
 * call Task.pass and then this anew. Other Ractors of the VM run meanwhile. */
mrb_value ractor_wait_fd(mrb_state *mrb, int fd, bool write, int64_t deadline_us);

/* ---- shareable ---- */

bool ractor_shareable_p(mrb_state *mrb, mrb_value v);
/* Freezes v and what it reaches, or raises Ractor::Error. */
mrb_value ractor_make_shareable(mrb_state *mrb, mrb_value v);

/* ---- */

#define RACTOR_OOM(mrb) mrb_exc_raise((mrb), mrb_obj_value((mrb)->nomem_err))
/* An exception class of the gem by its name: "ClosedError". */
struct RClass *ractor_error(mrb_state *mrb, const char *name);
/* Whether the running Ractor shares its VM and thread with others (RACTOR_VMS): then it must not make the
 * thread wait for another Ractor, for that may be one of them. */
bool ractor_shares_vm(void);
/* With the mutex locked: waits until a broadcast or the clock reads until_us; may return early. True: the main VM is to
 * see to a signal or its other tasks, so the method must unlock the mutex and return ractor_again. */
bool ractor_wait_at(mrb_state *mrb, ractor_cond *cond, ractor_mutex *mutex, int64_t until_us);
/* Ractor::AGAIN, for a method to return that the Ruby code around it is to call anew; or raises what a signal raised
 * during ractor_wait_at */
mrb_value ractor_again(mrb_state *mrb);
/* The number of the running Ractor; 1 is the main one. */
uint32_t ractor_current_id(void);
/* Whether the running VM is the main one; also while a gem's init runs. */
bool ractor_main_vm_p(void);

#endif

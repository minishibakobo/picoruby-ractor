/* Sockets and Ractors: a socket that moves, and connect(2) without a wait in C. */
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <mruby.h>
#include <mruby/class.h>
#include <mruby/data.h>
#include <mruby/error.h>
#include <mruby/io.h>
#include <mruby/presym.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include <ractor.h>

#include "../include/one_for_each_vm.h"
#undef picorb_scheduler_service_add
#undef picorb_scheduler_service_remove

extern struct mrb_data_type mrb_io_type;

/* ---- what picoruby-socket keeps for each VM ---- */

struct ractor_socket_statics *
ractor_socket_statics(void)
{
  static struct ractor_socket_statics of_main;
  static RACTOR_THREAD_LOCAL struct ractor_socket_statics others; /* written by an init, never used */
  return ractor_main_vm_p() ? &of_main : &others;
}

void picorb_scheduler_service_add(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud);
void picorb_scheduler_service_remove(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud);

static mrb_value
yes(mrb_state *mrb, mrb_value self)
{
  (void)mrb; (void)self;
  return mrb_true_value();
}

/* Called from the C init of picoruby-socket. Its Ruby files, which are read right after, ask Machine.posix?, and the
 * VM of a Ractor has no picoruby-machine: a stand-in is there until this gem's own init. */
static RACTOR_THREAD_LOCAL bool stand_in;

void
ractor_socket_service_add(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud)
{
  if (ractor_main_vm_p()) {
    picorb_scheduler_service_add(mrb, fn, ud);
    return;
  }
  stand_in = !mrb_const_defined_at(mrb, mrb_obj_value(mrb->object_class), MRB_SYM(Machine));
  if (stand_in) {
    struct RClass *machine = mrb_define_class_id(mrb, MRB_SYM(Machine), mrb->object_class);
    mrb_define_class_method_id(mrb, machine, MRB_SYM_Q(posix), yes, MRB_ARGS_NONE());
  }
}

void
ractor_socket_service_remove(mrb_state *mrb, void (*fn)(mrb_state *mrb, void *ud), void *ud)
{
  if (ractor_main_vm_p()) picorb_scheduler_service_remove(mrb, fn, ud);
}

/* ---- moving an IO ---- */

/* The stream as mruby-io has it; what was read ahead goes along. */
struct parcel { struct mrb_io io; struct mrb_io_buf buf; };

static void *
io_pack(mrb_state *mrb, mrb_value v)
{
  struct mrb_io *io = DATA_PTR(v);
  if (io == NULL || io->fd < 0) mrb_raise(mrb, E_IO_ERROR, "closed stream");
  if (io->pid != 0 || io->fd2 >= 0 || io->fd <= 2) {
    mrb_raisef(mrb, ractor_error(mrb, "Error"), "can not move this %C object", mrb_obj_class(mrb, v));
  }
  struct parcel *p = ractor_malloc(sizeof(*p));
  if (p == NULL) RACTOR_OOM(mrb);
  p->io = *io;
  p->io.buf = NULL;
  p->buf.start = p->buf.len = 0;
  if (io->buf && io->buf->len > 0) {
    p->buf.len = io->buf->len;
    memcpy(p->buf.mem, io->buf->mem + io->buf->start, (size_t)io->buf->len);
  }
  return p;
}

static void
io_leave(mrb_state *mrb, mrb_value v)
{
  (void)mrb;
  struct mrb_io *io = DATA_PTR(v);
  io->fd = -1; /* and the free of the object closes nothing */
}

static void
io_unpack(mrb_state *mrb, mrb_value v, void *parcel)
{
  struct parcel *p = parcel;
  struct mrb_io *io = mrb_malloc_simple(mrb, sizeof(*io));
  struct mrb_io_buf *buf = p->io.readable ? mrb_malloc_simple(mrb, sizeof(*buf)) : NULL;
  if (io == NULL || (buf == NULL && p->io.readable)) {
    mrb_free(mrb, io);
    close(p->io.fd);
    ractor_free(p);
    RACTOR_OOM(mrb);
  }
  *io = p->io;
  io->buf = buf;
  if (buf) {
    buf->start = 0;
    buf->len = p->buf.len;
    memcpy(buf->mem, p->buf.mem, (size_t)p->buf.len);
  }
  mrb_data_init(v, io, &mrb_io_type);
  ractor_free(p);
}

static void
io_drop(void *parcel, bool owns)
{
  struct parcel *p = parcel;
  if (owns) close(p->io.fd);
  ractor_free(p);
}

static const ractor_movable io_movable = { &mrb_io_type, io_pack, io_leave, io_unpack, io_drop };

/* ---- connect ---- */

static mrb_noreturn void
socket_error(mrb_state *mrb, const char *what, const char *why)
{
  mrb_raisef(mrb, mrb_class_get_id(mrb, MRB_SYM(SocketError)), "%s: %s", what, why);
}

/* Ractor.__connect_begin(host, port) -> fd. The look for the name still waits in C, for a host that is no address. */
static mrb_value
connect_begin(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  const char *host;
  mrb_int port;
  mrb_get_args(mrb, "zi", &host, &port);
  if (port < 1 || port > 65535) mrb_raisef(mrb, E_ARGUMENT_ERROR, "invalid port number: %i", port);
  struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM }, *found = NULL;
  int e = getaddrinfo(host, NULL, &hints, &found);
  if (e != 0) socket_error(mrb, host, gai_strerror(e));
  struct sockaddr_in to = *(struct sockaddr_in *)found->ai_addr;
  freeaddrinfo(found);
  to.sin_port = htons((uint16_t)port);
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) mrb_sys_fail(mrb, "socket(2)");
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
  if (connect(fd, (struct sockaddr *)&to, sizeof(to)) != 0 && errno != EINPROGRESS) {
    e = errno;
    close(fd);
    socket_error(mrb, "connect(2)", strerror(e));
  }
  return mrb_int_value(mrb, fd);
}

/* Ractor.__connect_end(fd): once it is writable */
static mrb_value
connect_end(mrb_state *mrb, mrb_value klass)
{
  (void)klass;
  mrb_int fd;
  mrb_get_args(mrb, "i", &fd);
  int e = 0;
  socklen_t n = sizeof(e);
  if (getsockopt((int)fd, SOL_SOCKET, SO_ERROR, &e, &n) != 0) e = errno;
  if (e != 0) {
    close((int)fd);
    socket_error(mrb, "connect(2)", strerror(e));
  }
  fcntl((int)fd, F_SETFL, fcntl((int)fd, F_GETFL) & ~O_NONBLOCK);
  return mrb_nil_value();
}

void
mrb_picoruby_ractor_socket_gem_init(mrb_state *mrb)
{
  if (ractor_main_vm_p()) ractor_movable_add(&io_movable);
  else if (stand_in) mrb_const_remove(mrb, mrb_obj_value(mrb->object_class), MRB_SYM(Machine));
  struct RClass *r = mrb_class_get_id(mrb, MRB_SYM(Ractor));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__connect_begin), connect_begin, MRB_ARGS_REQ(2));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__connect_end), connect_end, MRB_ARGS_REQ(1));
}

void
mrb_picoruby_ractor_socket_gem_final(mrb_state *mrb)
{
  (void)mrb;
}

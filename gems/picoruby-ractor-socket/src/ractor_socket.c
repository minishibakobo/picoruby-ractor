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
#include <mruby/proc.h>
#include <mruby/string.h>
#include <mruby/variable.h>
#include <ractor.h>

extern struct mrb_data_type mrb_io_type;

/* ---- the classes of picoruby-socket ---- */

/* Their methods in C that keep nothing in static variables. __wait_add, __wait_delete and __wait_parkable? are not
 * here: they belong to the table of the main VM's tasks that wait, and a Ractor waits by Ractor.__wait_fd. */
static const ractor_c_class classes[] = {
  { "BasicSocket", "__rbuf_size __rbuf_index __rbuf_fill",
    "__peername __sockname __ready? __shutdown __setsockopt __getsockopt __int_bytes __address_family __bytes_int "
    "__unix_sockname __unix_peername", "Ractor::Sockets", NULL },
  { "Socket", NULL, "gethostname", NULL, NULL },
  { "TCPSocket", NULL, "__connect", NULL, "Ractor::Connects" },
  { "TCPServer", NULL, "__listen __accept", NULL, NULL },
  { "UDPSocket", NULL, "__socket __bind __connect __send __recvfrom", NULL, NULL },
  { "UNIXSocket", NULL, "__connect __socketpair", NULL, NULL },
  { "UNIXServer", NULL, "__listen __accept", NULL, NULL },
  { "SSLContext", "initialize ca_file= set_ca set_ca_pem cert_file= set_cert set_cert_pem key_file= set_key set_key_pem "
    "verify_mode= verify_mode", NULL, NULL, NULL },
  { "SSLSocket", "initialize connect readpartial send read_nonblock close closed? ready? remote_host remote_port",
    "open", NULL, NULL }
};

/* IO has these from picoruby-socket too. Written once, by the main VM's init, before there is a Ractor. */
static mrb_method_t io_methods[2];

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
  const mrb_sym names[] = { MRB_SYM_Q(nonblock), MRB_SYM_E(nonblock) };
  if (ractor_main_vm_p()) {
    ractor_movable_add(&io_movable);
    ractor_c_classes_add(classes, (int)(sizeof(classes) / sizeof(classes[0])));
    for (int i = 0; i < 2; i++) {
      struct RClass *io = mrb_class_get_id(mrb, MRB_SYM(IO));
      io_methods[i] = mrb_method_search_vm(mrb, &io, names[i]);
    }
  }
  else {
    for (int i = 0; i < 2; i++) {
      if (!MRB_METHOD_UNDEF_P(io_methods[i]) && MRB_METHOD_FUNC_P(io_methods[i])) {
        mrb_define_method_raw(mrb, mrb_class_get_id(mrb, MRB_SYM(IO)), names[i], io_methods[i]);
      }
    }
  }
  struct RClass *r = mrb_class_get_id(mrb, MRB_SYM(Ractor));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__connect_begin), connect_begin, MRB_ARGS_REQ(2));
  mrb_define_class_method_id(mrb, r, MRB_SYM(__connect_end), connect_end, MRB_ARGS_REQ(1));
}

void
mrb_picoruby_ractor_socket_gem_final(mrb_state *mrb)
{
  (void)mrb;
}

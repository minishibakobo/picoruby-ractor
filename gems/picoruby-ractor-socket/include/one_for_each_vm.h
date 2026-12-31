/* Included before each C file of picoruby-socket (build.rb).
 *
 * socket_io.c has three static variables and a service of the main VM's scheduler: who waits for which
 * descriptor. The Ractors wait another way (mrblib/ractor_socket.rb), so what the init of their VMs stores there
 * only has to be kept away from the main VM's. `static T waiters_;` becomes the declaration of a function that
 * returns a pointer, and each use of the name a call. */
#ifndef PICORUBY_RACTOR_SOCKET_ONE_FOR_EACH_VM_H_
#define PICORUBY_RACTOR_SOCKET_ONE_FOR_EACH_VM_H_

#include <poll.h>
#include <mruby.h>

struct ractor_socket_statics { mrb_value waiters; struct pollfd *pollfds; nfds_t capa; };
struct ractor_socket_statics *ractor_socket_statics(void);

static inline mrb_value *ractor_socket_waiters() { return &ractor_socket_statics()->waiters; }
static inline struct pollfd **ractor_socket_pollfds() { return &ractor_socket_statics()->pollfds; }
static inline nfds_t *ractor_socket_capa() { return &ractor_socket_statics()->capa; }
#define waiters_ (*ractor_socket_waiters())
#define pollfds_ (*ractor_socket_pollfds())
#define pollfds_capa_ (*ractor_socket_capa())

/* these leave the scheduler of the main VM alone when another VM calls */
#define picorb_scheduler_service_add ractor_socket_service_add
#define picorb_scheduler_service_remove ractor_socket_service_remove

#endif

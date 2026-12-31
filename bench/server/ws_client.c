/* ws_client PORT line|ws|room CONNECTIONS SECONDS EVERY SIZE [MEMBERS]: speaks to ws.rb and says how fast it was.
 * line, ws: each connection sends SIZE bytes, waits for them to come back, and sends again EVERY ms later (0: at once).
 * room: in each room one speaks, all MEMBERS get it, and the next one speaks EVERY ms after the last had it.
 * It never sleeps: give it a core of its own. Every message that comes is compared with what it has to be. */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

struct conn { int fd, group; size_t have; char in[4200]; };
struct group { int first, size, left, speaker; uint32_t turn; double sent, due; char text[4100]; };
static int is_room, framed;
static size_t size;
static double *each, *whole;
static size_t each_n, whole_n, cap = 40000000;

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void die(const char *m) { fprintf(stderr, "ws_client: %s (%s)\n", m, strerror(errno)); exit(1); }
static int up(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return (x > y) - (x < y); }
static double at(double *a, size_t n, double p) { return n ? a[(size_t)(n * p)] * 1000 : 0; }

static void speak(struct conn *c, struct group *g)
{
  char out[4200], head[40];
  size_t n = 0;
  int h = snprintf(head, sizeof head, "%05d %09u ", g->first, ++g->turn);
  memset(g->text, 'x', size);
  memcpy(g->text, head, h);
  if (framed) {
    static const unsigned char mask[4] = { 0x37, 0xfa, 0x21, 0x3d };
    out[n++] = (char)0x81;
    if (size < 126) out[n++] = (char)(0x80 | size);
    else { out[n++] = (char)(0x80 | 126); out[n++] = (char)(size >> 8); out[n++] = (char)size; }
    memcpy(out + n, mask, 4); n += 4;
    for (size_t i = 0; i < size; i++) out[n++] = g->text[i] ^ mask[i & 3];
  } else { g->text[size - 1] = '\n'; memcpy(out, g->text, size); n = size; }
  g->left = g->size;
  g->due = 1e18;
  g->sent = now();
  if (write(c[g->first + g->speaker].fd, out, n) != (ssize_t)n) die("write");
  g->speaker = (g->speaker + 1) % g->size;
}

int main(int argc, char **argv)
{
  if (argc < 7) die("arguments");
  int port = atoi(argv[1]), count = atoi(argv[3]);
  double seconds = atof(argv[4]), every = atof(argv[5]) / 1000;
  is_room = !strcmp(argv[2], "room"); framed = strcmp(argv[2], "line");
  size = atoi(argv[6]);
  int members = is_room ? atoi(argv[7]) : 1, groups = count / members;
  size_t head = !framed ? 0 : size < 126 ? 2 : 4, frame = head + size;
  struct conn *c = calloc(count, sizeof *c);
  struct group *g = calloc(groups, sizeof *g);
  each = malloc(cap * sizeof *each); whole = malloc(cap * sizeof *whole);
  int ep = epoll_create1(0), one = 1;
  struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
  for (int i = 0; i < count; i++) {
    c[i].fd = socket(AF_INET, SOCK_STREAM, 0);
    if (connect(c[i].fd, (void *)&a, sizeof a)) die("connect");
    setsockopt(c[i].fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    c[i].group = i / members;
  }
  static const char hello[] = "GET /chat HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
  if (framed) {
    for (int i = 0; i < count; i++) if (write(c[i].fd, hello, sizeof hello - 1) < 0) die("hello");
    for (int i = 0; i < count; i++) {
      char b[1000]; size_t n = 0;
      while (n < 4 || memcmp(b + n - 4, "\r\n\r\n", 4)) { if (n == sizeof b - 1 || read(c[i].fd, b + n, 1) != 1) die("no answer to the handshake"); n++; }
      b[n] = 0;
      if (!strstr(b, " 101 ") || !strstr(b, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")) die("a wrong answer to the handshake"); /* RFC 6455, 1.3 */
    }
  }
  for (int i = 0; i < count; i++) {
    struct epoll_event e = { .events = EPOLLIN, .data.u32 = i };
    fcntl(c[i].fd, F_SETFL, O_NONBLOCK);
    epoll_ctl(ep, EPOLL_CTL_ADD, c[i].fd, &e);
  }
  usleep(300000);
  /* one round for all first, then the clock starts */
  double begin = 0, end = 1e18;
  int first = groups;
  for (int i = 0; i < groups; i++) { g[i].first = i * members; g[i].size = members; speak(c, &g[i]); }
  while (1) {
    double t = now();
    if (t >= end) break;
    if (begin) for (int i = 0; i < groups; i++) if (g[i].due <= t) speak(c, &g[i]);
    struct epoll_event ev[256];
    int n = epoll_wait(ep, ev, 256, 0);
    for (int k = 0; k < n; k++) {
      struct conn *x = &c[ev[k].data.u32];
      struct group *r = &g[x->group];
      ssize_t got = read(x->fd, x->in + x->have, sizeof x->in - x->have);
      if (got <= 0) { if (got < 0 && errno == EAGAIN) continue; die("closed"); }
      x->have += got;
      t = now();
      while (x->have >= frame) {
        if (framed && (unsigned char)x->in[0] != 0x81) die("a wrong frame");
        if (r->left == 0 || memcmp(x->in + head, r->text, size)) die("a wrong message");
        memmove(x->in, x->in + frame, x->have -= frame);
        if (begin && each_n < cap) each[each_n++] = t - r->sent;
        if (--r->left) continue;
        if (begin) { whole[whole_n++] = t - r->sent; r->due = t + every; }
        else if (--first == 0) {
          begin = now(); end = begin + seconds;
          for (int i = 0; i < groups; i++) g[i].due = begin + every * i / groups;
        }
      }
    }
  }
  qsort(each, each_n, sizeof *each, up); qsort(whole, whole_n, sizeof *whole, up);
  printf("rps %.1f\nsaid %.1f\np50 %.4f\np99 %.4f\nlast50 %.4f\nlast99 %.4f\n", each_n / seconds, whole_n / seconds,
         at(each, each_n, .5), at(each, each_n, .99), at(whole, whole_n, .5), at(whole, whole_n, .99));
}

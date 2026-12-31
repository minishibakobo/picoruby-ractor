/* A small heap of its own for each Ractor's VM (RACTOR_HEAP_BYTES).
 *
 * PicoRuby's VMs share one estalloc heap, which has one lock: Ractors that make many objects wait for each
 * other there. With this, a VM takes its small pieces from a block that only its own thread touches, without
 * a lock. What is big, and what the block has no room for, still comes from the shared heap. The block goes
 * back in one piece when the Ractor ends, so it leaves no holes behind. */
#include "internal.h"

#if RACTOR_HEAP_BYTES > 0

#include "picorb_heap.h"

/* A bigger piece comes from the shared heap: the buffer of a long string can then change its VM by a move. */
#ifndef RACTOR_HEAP_PIECE_MAX
#define RACTOR_HEAP_PIECE_MAX 1024
#endif

struct ractor_heap { ESTALLOC *est; };

ractor_heap *
ractor_heap_open(void)
{
  size_t head = (sizeof(ractor_heap) + 7) & ~(size_t)7;
  ractor_heap *h = ractor_malloc(head + RACTOR_HEAP_BYTES);
  if (h) h->est = est_init((uint8_t *)h + head, RACTOR_HEAP_BYTES);
  return h;
}

void
ractor_heap_close(ractor_heap *h)
{
  ractor_free(h);
}

bool
ractor_heap_has(const ractor_heap *h, const void *p)
{
  return h != NULL && (const uint8_t *)p >= (const uint8_t *)h && (const uint8_t *)p < (const uint8_t *)h->est + RACTOR_HEAP_BYTES;
}

void *__real_mrb_basic_alloc_func(void *p, size_t n);

/* In place of mrb_basic_alloc_func, by the linker's --wrap. */
void *
__wrap_mrb_basic_alloc_func(void *p, size_t n)
{
  ractor_heap *h = ractor_vm_now ? ractor_vm_now->heap : NULL;
  if (h == NULL) return __real_mrb_basic_alloc_func(p, n);
  if (p == NULL) {
    void *q = n > 0 && n <= RACTOR_HEAP_PIECE_MAX ? est_malloc(h->est, (unsigned int)n) : NULL;
    return q ? q : __real_mrb_basic_alloc_func(NULL, n);
  }
  if (!ractor_heap_has(h, p)) return __real_mrb_basic_alloc_func(p, n);
  if (n == 0) {
    est_free(h->est, p);
    return NULL;
  }
  if (n <= RACTOR_HEAP_PIECE_MAX) {
    void *q = est_realloc(h->est, p, (unsigned int)n);
    if (q) return q;
  }
  void *q = __real_mrb_basic_alloc_func(NULL, n);
  if (q == NULL) return NULL;
  size_t had = est_usable_size(h->est, p);
  memcpy(q, p, had < n ? had : n);
  est_free(h->est, p);
  return q;
}

#endif

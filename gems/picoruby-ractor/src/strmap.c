/* A set of strings, optionally with a pointer for each: a table with open addressing. */
#include "internal.h"

static size_t
hash_of(const char *s)
{
  size_t h = 5381;
  while (*s) h = h * 33 ^ (uint8_t)*s++;
  return h;
}

struct strmap_entry *
strmap_find(strmap *m, const char *key)
{
  if (m->cap == 0) return NULL;
  for (size_t i = hash_of(key) & (m->cap - 1); m->tab[i].key; i = (i + 1) & (m->cap - 1)) {
    if (strcmp(m->tab[i].key, key) == 0) return &m->tab[i];
  }
  return NULL;
}

struct strmap_entry *
strmap_put(strmap *m, const char *key)
{
  struct strmap_entry *e = strmap_find(m, key);
  if (e) return e;
  if (m->n * 2 >= m->cap) {
    strmap to = { NULL, 0, m->cap ? m->cap * 2 : 32 };
    to.tab = ractor_malloc(to.cap * sizeof(*to.tab));
    if (to.tab == NULL) return NULL;
    memset(to.tab, 0, to.cap * sizeof(*to.tab));
    for (size_t i = 0; i < m->cap; i++) {
      if (m->tab[i].key == NULL) continue;
      size_t j = hash_of(m->tab[i].key) & (to.cap - 1);
      while (to.tab[j].key) j = (j + 1) & (to.cap - 1);
      to.tab[j] = m->tab[i];
    }
    ractor_free(m->tab);
    m->tab = to.tab;
    m->cap = to.cap;
  }
  size_t i = hash_of(key) & (m->cap - 1);
  while (m->tab[i].key) i = (i + 1) & (m->cap - 1);
  size_t len = strlen(key) + 1;
  if ((m->tab[i].key = ractor_malloc(len)) == NULL) return NULL;
  memcpy(m->tab[i].key, key, len);
  m->tab[i].val = NULL;
  m->n++;
  return &m->tab[i];
}

void
strmap_clear(strmap *m, void (*free_val)(void *))
{
  for (size_t i = 0; i < m->cap; i++) {
    if (m->tab[i].key == NULL) continue;
    if (free_val) free_val(m->tab[i].val);
    ractor_free(m->tab[i].key);
  }
  ractor_free(m->tab);
  *m = (strmap){ NULL, 0, 0 };
}

/*
 * glowcap's build configuration for mldsa-native: ML-DSA-87 only, the three
 * deterministic entry points, portable C, and working memory taken from a
 * caller-owned block. `src/foundation/mldsa.zig` is the only caller and
 * declares the matching `Scratch` layout.
 */
#ifndef GLOWCAP_MLDSA_CONFIG_H
#define GLOWCAP_MLDSA_CONFIG_H

#define MLD_CONFIG_PARAMETER_SET 87
/* Outside the `glowcap_` prefix, which names the C interface the headers
 * under `include/` declare. These symbols are hidden and belong to no
 * interface. */
#define MLD_CONFIG_NAMESPACE_PREFIX glowcapmldsa
/* Callers pass every seed and nonce, so the library needs no random source. */
#define MLD_CONFIG_NO_RANDOMIZED_API
#define MLD_CONFIG_CORE_API_ONLY
#define MLD_CONFIG_NO_ASM
/* One translation unit: nothing but the three entry points leaves it. */
#define MLD_CONFIG_INTERNAL_API_QUALIFIER static

#define MLD_CONFIG_CONTEXT_PARAMETER
#define MLD_CONFIG_CONTEXT_PARAMETER_TYPE struct glowcap_mldsa_scratch *
#define MLD_CONFIG_CUSTOM_ALLOC_FREE
#define MLD_CONFIG_CUSTOM_ZEROIZE
#define MLD_CONFIG_CUSTOM_MEMCPY
#define MLD_CONFIG_CUSTOM_MEMSET

#if !defined(__ASSEMBLER__)
#include <stddef.h>
#include <stdint.h>
#include "src/sys.h"

/* A caller-owned block the library takes its large buffers from. It frees
 * them in the reverse of the order it took them, so `used` returns to zero
 * when a call ends. `peak` records the most any call has held. */
struct glowcap_mldsa_scratch
{
  uint8_t *base;
  size_t len;
  size_t used;
  size_t peak;
};

static MLD_INLINE void *glowcap_mldsa_take(struct glowcap_mldsa_scratch *s,
                                           size_t n)
{
  size_t start = MLD_ALIGN_UP(s->used);
  void *p;
  if (start > s->len || n > s->len - start)
  {
    return NULL;
  }
  p = s->base + start;
  s->used = start + n;
  if (s->used > s->peak)
  {
    s->peak = s->used;
  }
  return p;
}

static MLD_INLINE void glowcap_mldsa_give(struct glowcap_mldsa_scratch *s,
                                          void *p)
{
  if (p != NULL)
  {
    s->used = (size_t)((uint8_t *)p - s->base);
  }
}

#define MLD_CUSTOM_ALLOC(v, T, N, context) \
  T *(v) = (T *)glowcap_mldsa_take((context), sizeof(T) * (N))
#define MLD_CUSTOM_FREE(v, T, N, context) glowcap_mldsa_give((context), (v))

static MLD_INLINE void mld_zeroize(void *ptr, size_t len)
{
  volatile uint8_t *p = (volatile uint8_t *)ptr;
  while (len--)
  {
    *p++ = 0;
  }
}

static MLD_INLINE void *mld_memcpy(void *dest, const void *src, size_t n)
{
  return __builtin_memcpy(dest, src, n);
}

static MLD_INLINE void *mld_memset(void *s, int c, size_t n)
{
  return __builtin_memset(s, c, n);
}
#endif /* !__ASSEMBLER__ */

#endif /* !GLOWCAP_MLDSA_CONFIG_H */

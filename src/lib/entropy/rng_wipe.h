#ifndef CHRYSOPOLIS_RNG_WIPE_H
#define CHRYSOPOLIS_RNG_WIPE_H 1

#include <stddef.h>
#include <string.h>

/* Zero secret bytes, as musl's explicit_bzero does. The empty asm keeps the
 * store from being optimised away. */
static inline void rng_wipe(void *data, size_t len) {
  if (len == 0) {
    return;
  }
  memset(data, 0, len);
  __asm__ volatile("" : : "r"(data) : "memory");
}

#endif

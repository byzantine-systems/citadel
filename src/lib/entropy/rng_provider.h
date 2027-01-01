#ifndef CHRYSOPOLIS_RNG_PROVIDER_H
#define CHRYSOPOLIS_RNG_PROVIDER_H 1

#include "rng_health.h"

#include <stddef.h>
#include <stdint.h>

/* An entropy source, real (rng.c) or injected by tests. */

typedef enum : uint8_t {
  rng_source_none,
  rng_source_jitter,
  rng_source_fallback,
} rng_source;

typedef struct {
  size_t len;
  rng_health_verdict health;
} rng_sample;

/* collect writes at most capacity raw bytes. It must not yield, log or keep
 * them. */
typedef struct {
  rng_source source;
  rng_sample (*collect)(void *ctx, uint8_t *buf, size_t capacity);
  void *ctx;
} rng_provider;

#endif

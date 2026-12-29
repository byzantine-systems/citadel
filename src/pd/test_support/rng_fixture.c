/*
 * Test-image-only entropy providers, off unless modules/images.nix patches a
 * magic into .rng_fixture_config.
 *   recover    the first jitter report is a lockstep counter's
 *   empty      no provider gives any bytes
 *   unchecked  as recover, but claiming to be healthy (the negative control)
 */
#include "rng_provider.h"

#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* The magics as little-endian text. */
static constexpr uint64_t mode_recover =
    UINT64_C(0x564f434552474e52); /* "RNGRECOV" */
static constexpr uint64_t mode_empty =
    UINT64_C(0x5954504d45474e52); /* "RNGEMPTY" */
static constexpr uint64_t mode_unchecked =
    UINT64_C(0x4b48434f4e474e52); /* "RNGNOCHK" */

__attribute__((__section__(".rng_fixture_config"),
               used)) volatile uint64_t rng_fixture_config = 0;

const rng_provider *rng_fixture_provider(const rng_provider *real);

/* The lockstep counter's step, and the byte the unchecked report repeats. */
static constexpr uint8_t lockstep_delta = 40;

/* .bss, so each BEAM incarnation sees the first report again. */
static bool first_done;
/* The jitter provider the recover and unchecked modes stand in for. */
static const rng_provider *wrapped;

static rng_sample lockstep(uint8_t *buf, size_t capacity) {
  rng_health_state state = {};
  rng_health_init(&state, 0);
  for (size_t i = 0; i < rng_health_samples; i++) {
    rng_health_absorb(&state, lockstep_delta);
  }
  rng_sample sample = {};
  sample.health = rng_health_finish(&state, buf, capacity, &sample.len);
  return sample;
}

static rng_sample recover_collect(void *ctx, uint8_t *buf, size_t capacity) {
  (void)ctx;
  if (first_done) {
    return wrapped->collect(wrapped->ctx, buf, capacity);
  }
  first_done = true;
  return lockstep(buf, capacity);
}

static rng_sample unchecked_collect(void *ctx, uint8_t *buf, size_t capacity) {
  (void)ctx;
  if (first_done) {
    return wrapped->collect(wrapped->ctx, buf, capacity);
  }
  first_done = true;
  memset(buf, lockstep_delta, capacity);
  return (rng_sample){.len = capacity, .health = rng_health_ok};
}

static rng_sample empty_collect(void *ctx, uint8_t *buf, size_t capacity) {
  (void)ctx;
  (void)buf;
  (void)capacity;
  return (rng_sample){.health = rng_health_ok};
}

const rng_provider *rng_fixture_provider(const rng_provider *real) {
  static rng_provider injected;
  const uint64_t mode = rng_fixture_config;
  if (mode == mode_empty) {
    injected = (rng_provider){.source = real->source, .collect = empty_collect};
    return &injected;
  }
  if (real->source != rng_source_jitter ||
      (mode != mode_recover && mode != mode_unchecked)) {
    return real;
  }
  wrapped = real;
  injected = (rng_provider){
      .source = real->source,
      .collect = mode == mode_recover ? recover_collect : unchecked_collect};
  return &injected;
}

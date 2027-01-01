/*
 * The RNG's entropy sources and its one DRBG (rng.h). CNTPCT_EL0 deltas vary
 * with cache and scheduling on silicon and on QEMU without -icount. A lockstep
 * counter fails the health tests and boots degraded.
 *
 * crypto:strong_rand_bytes is not backed by this. The crypto NIF is unlinked.
 */
#include "rng.h"
#include "rng_status.h"
#include "rng_wipe.h"
#include "runtime_config.h"

#include <sddf/timer/client.h>
#include <sddf/timer/config.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Up to 15 minutes, enough to separate boots without a visibly wrong clock. */
static constexpr uint32_t realtime_offset_span_sec = 900;

/* .bss, which a BEAM restart zeroes, so every incarnation starts unseeded. */
static rng_drbg generator;
static uint32_t realtime_offset_sec;

/* Test image only. Returns the provider to use in place of real. */
extern const rng_provider *rng_fixture_provider(const rng_provider *real)
    __attribute__((weak));

/* Without the isb the read may be early, and a delta miss the work. */
static inline uint64_t read_cntpct(void) {
  uint64_t v = 0;
  __asm__ volatile("isb; mrs %0, cntpct_el0" : "=r"(v)::"memory");
  return v;
}

/* Churned between counter reads so each delta spans a load and a store.
 * volatile keeps the accesses, which nothing else reads. */
static volatile uint8_t jitter_scratch[64];

static rng_sample jitter_collect(void *ctx, uint8_t *buf, size_t capacity) {
  (void)ctx;
  rng_health_state state = {};
  rng_health_init(&state, read_cntpct());

  uint64_t prev = read_cntpct();
  for (size_t i = 0; i < rng_health_samples; i++) {
    jitter_scratch[i % sizeof jitter_scratch] ^=
        rng_health_scratch_byte(&state);
    const uint64_t now = read_cntpct();
    rng_health_absorb(&state, now - prev);
    prev = now;
  }

  rng_sample sample = {};
  sample.health = rng_health_finish(&state, buf, capacity, &sample.len);
  return sample;
}

/* The counter and the clock. They differ between boots, but an observer could
 * guess them, so the quality is degraded. */
static rng_sample fallback_collect(void *ctx, uint8_t *buf, size_t capacity) {
  (void)ctx;
  static constexpr uint64_t golden = UINT64_C(0x9e3779b97f4a7c15);
  static constexpr uint64_t fnv_prime = UINT64_C(0x100000001b3);
  const uint64_t counter = read_cntpct();
  const uint64_t clock = sddf_timer_time_now(timer_config.driver_id);
  uint64_t mix[] = {
      golden ^ counter,
      golden ^ clock,
      counter ^ (clock << 1) ^ (clock >> 1),
      (counter * fnv_prime) ^ clock ^ golden,
  };
  static_assert(sizeof mix == rng_min_seed);
  if (capacity < sizeof mix) {
    rng_wipe(mix, sizeof mix);
    return (rng_sample){.health = rng_health_incomplete};
  }
  memcpy(buf, mix, sizeof mix);
  rng_wipe(mix, sizeof mix);
  return (rng_sample){.len = sizeof mix, .health = rng_health_ok};
}

static const rng_provider jitter_provider = {
    .source = rng_source_jitter,
    .collect = jitter_collect,
};

static const rng_provider fallback_provider = {
    .source = rng_source_fallback,
    .collect = fallback_collect,
};

static const rng_provider *provider_for(const rng_provider *real) {
  return rng_fixture_provider != nullptr ? rng_fixture_provider(real) : real;
}

rng_grant rng_fill(void *buf, size_t len) {
  return rng_drbg_fill(&generator, provider_for(&jitter_provider), buf, len);
}

/* True when all of a request no longer than one grant was written. */
static bool fill_all(void *buf, size_t len) {
  const rng_grant grant = rng_fill(buf, len);
  return grant.result == rng_ok && grant.granted == len;
}

bool rng_init(void) {
  const rng_verdict jitter =
      rng_drbg_reseed(&generator, provider_for(&jitter_provider));
  /* Kept for the boot line, since the fallback's report replaces it. */
  const rng_health_verdict health = generator.health;
  if (jitter != rng_verdict_accepted) {
    /* A refusal here leaves the generator unseeded, which the fills below
     * report. */
    (void)rng_drbg_reseed(&generator, provider_for(&fallback_provider));
  }

  uint32_t draws[2] = {};
  const bool seeded = fill_all(draws, sizeof draws);
  if (seeded) {
    /* For any remaining rand() caller in libc or vendored code. */
    srand(draws[0]);
    realtime_offset_sec = draws[1] % realtime_offset_span_sec;
  }
  rng_wipe(draws, sizeof draws);

  printf("RNG|quality=%s|source=%s|health=%s\n",
         rng_quality_name(generator.state.quality),
         rng_source_name(generator.state.source), rng_health_name(health));
  return seeded;
}

void rng_observe(uint64_t incarnation, chryso_rng_status *out) {
  rng_status_encode(&generator.state, generator.health, incarnation, out);
}

uint64_t rng_realtime_base_sec(void) {
  return rng_realtime_epoch_sec + realtime_offset_sec;
}

/* The RNG's status record (rng_status.h). */
#include "rng_status.h"

#include <chrysopolis/orchestrator_abi.h>

#include <stddef.h>
#include <string.h>

/* The internal enums use the wire values, so a cast is the encoding. */
static_assert((int)rng_quality_unseeded == (int)chryso_rng_quality_unseeded);
static_assert((int)rng_quality_degraded == (int)chryso_rng_quality_degraded);
static_assert((int)rng_quality_healthy == (int)chryso_rng_quality_healthy);
static_assert((int)rng_source_none == (int)chryso_rng_source_none);
static_assert((int)rng_source_jitter == (int)chryso_rng_source_jitter);
static_assert((int)rng_source_fallback == (int)chryso_rng_source_fallback);
static_assert((int)rng_health_ok == (int)chryso_rng_health_ok);
static_assert((int)rng_health_incomplete == (int)chryso_rng_health_incomplete);
static_assert((int)rng_health_stuck == (int)chryso_rng_health_stuck);
static_assert((int)rng_health_skewed == (int)chryso_rng_health_skewed);
static_assert((int)rng_health_periodic == (int)chryso_rng_health_periodic);
/* reports is indexed by verdict, in the order the record documents. */
static_assert(rng_verdict_accepted == 0);
static_assert(rng_verdict_overrun == 1);
static_assert(rng_verdict_unhealthy == 2);
static_assert(rng_verdict_empty == 3);
static_assert(rng_verdict_short == 4);
static_assert(sizeof((chryso_rng_status){}.reports) ==
              rng_verdict_count * sizeof(uint64_t));

void rng_status_encode(const rng_state *state, rng_health_verdict health,
                       uint64_t incarnation, chryso_rng_status *out) {
  memset(out, 0, sizeof *out);
  out->magic = chryso_magic_rng;
  out->version = chryso_abi_version;
  out->quality = (uint16_t)state->quality;
  out->source = (uint16_t)state->source;
  out->health = (uint16_t)health;
  out->incarnation = incarnation;
  for (size_t i = 0; i < rng_verdict_count; i++) {
    out->reports[i] = state->reports[i];
  }
  out->requests = state->requests;
  out->bytes = state->bytes;
  out->until_reseed = state->until;
}
